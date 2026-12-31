# Für welches Team ist die Person in dieser Liga spielberechtigt?
# (api#892 und api#891 Abschnitt 9)
#
# Der gespeicherte Status der Lizenz bleibt unverändert. Die Antwort ist ein
# eigenes Feld je (Lizenz, Liga bzw. Spiel): Lizenzlisten, Spielsekretariat und
# Aufstellung zeigen einen Hinweis, statt die Person auszublenden.
#
#   - FD-Pokal (§ 4.2, § 6.2.b/§ 6.3.b LZO): genau ein Team. (1) Lizenz einer
#     reinen Pokal-Mannschaft dieses Pokals, sonst (2) Erstlizenz bzw. einzige
#     Ligalizenz, (3) nie mit Zweitlizenz.
#   - Zwei Teams derselben Liga (§ 4.2 LZO, SPO § 23.10): nur das Team der
#     Erstlizenz.
#   - Relegation / Meisterschaft (§ 6.8 LZO): Mit Zweitlizenz nicht
#     spielberechtigt, wenn das Team der Erstlizenz in einer der an der Liga
#     gewählten betroffenen Ligen spielt (Staffeln über die Liga-Kennung).
#
# `at`: Zeitpunkt, zu dem Rolle und Lizenzstatus gelesen werden (Ende des
# Spieltags); nil = heute. Liegt ein Tausch nach dem Spieltag, zeigt die Liste
# zum Spiel die Rolle von damals.
class GfPlayability
  Result = Struct.new(:code, :message, :team_id, keyword_init: true) do
    def as_json(*) = to_h.compact
  end

  # Ende des Spieltags in deutscher Zeit; ohne lesbares Datum nil (= heute).
  def self.end_of_game_day(raw)
    return nil if raw.blank?

    date = raw.is_a?(Date) ? raw : Date.parse(raw.to_s)
    date.in_time_zone('Europe/Berlin').end_of_day
  rescue ArgumentError, TypeError
    nil
  end

  def self.check(player, license, league, team, at: nil, teams_by_id: {})
    new(player, at:, teams_by_id:).check(license, league, team)
  end

  def initialize(player, at: nil, teams_by_id: {})
    @player = player
    @at = at
    @teams_by_id = teams_by_id || {}
  end

  # nil, wenn spielberechtigt; sonst ein Result mit Kennung und Text.
  def check(license, league, team)
    return nil unless license.is_a?(Hash) && league && team

    second_request_result(license) || cup_result(license, league, team) ||
      pairing_result(license, league, team) || deadline_result(license, league, team)
  end

  private

  # Offener Zweitlizenz-Antrag (#1063): nicht spielberechtigt, auch wenn der
  # Verband beantragte Lizenzen zulässt.
  def second_request_result(license)
    return nil if license[GfLicenseRequest::LICENSE_KEY].blank?
    return nil unless LicenseEffectiveStatus.base_status_id(license) == License::REQUESTED

    Result.new(code: 'gf_second_license_pending', message: 'Zweitlizenz-Antrag – noch nicht spielberechtigt')
  end

  def cup_result(license, league, team)
    return nil unless fd_cup?(league)

    cup_license = approved_licenses.find { |l| team_of(l)&.league_id == league.id }
    if cup_license
      cup_team = team_of(cup_license)
      return nil if cup_team.id == team.id

      return Result.new(code: 'cup_license_elsewhere', team_id: cup_team.id,
                        message: "nicht spielberechtigt – Pokal-Lizenz bei #{cup_team.name}")
    end
    return nil unless role_at(license) == 'zweitlizenz'

    erst_team = erst_license_for(license)&.then { |l| team_of(l) }
    Result.new(code: 'cup_second_license', team_id: erst_team&.id,
               message: 'Zweitlizenz – im FD-Pokal nicht spielberechtigt')
  end

  def pairing_result(license, league, team)
    return nil unless role_at(license) == 'zweitlizenz'

    erst_team = erst_license_for(license)&.then { |l| team_of(l) }
    return nil if erst_team.nil? || erst_team.id == team.id

    if team_league_ids(erst_team).include?(league.id)
      return Result.new(code: 'same_league', team_id: erst_team.id,
                        message: "nicht spielberechtigt (§ 4.2) – Erstlizenz bei #{erst_team.name}")
    end
    return nil unless plays_in_affected_league?(erst_team, league)

    Result.new(code: 'section_6_8', team_id: erst_team.id,
               message: "nicht spielberechtigt (§ 6.8) – Erstlizenz bei #{erst_team.name}")
  end

  # --- Fristen (#1062 Teil B) ---------------------------------------------------

  def deadline_result(license, league, team)
    fd_round_result(license, league) || release_result(license, league, team) ||
      cutoff_result(license, league, team)
  end

  # FD-Runde mit LV-Lizenzen (SPO § 23.16, LZO § 4.13/4.14): Antrag nach
  # `fd_rounds_license_end`, über die Spielberechtigung entscheidet die SBK FD.
  # Eine Kopie zählt mit dem Antrag ihrer Quelllizenz.
  #
  # Ebenso eine neue Lizenz direkt in einer Fortführung des FD-Spielbetriebs
  # (neues Team ohne Vorrunde, z. B. Relegation): Die Lizenzierung endet dort
  # nicht, die SBK FD entscheidet (Festlegung 23.12.2026).
  def fd_round_result(license, league)
    return nil unless league.game_operation&.national?
    return nil unless lv_license?(license) || fd_continuation_license?(license, league)

    deadline = Setting.deadline_in_season('fd_rounds_license_end', league.season_id)
    applied = Setting.berlin_date(License.application_time(license, licenses: @player.licenses))
    return nil unless deadline && applied && applied > deadline
    return nil if RoundEligibilityGrant.exists?(league_id: league.id, player_id: @player.id)

    date = deadline.strftime('%d.%m.')
    Result.new(code: 'fd_round_late', message: "nach dem #{date} beantragt – Spielberechtigung durch SBK FD")
  end

  # Freigabe für den FD-Spielbetrieb (LZO § 7): Eine nach `fd_release_end`
  # beantragte Freigabe macht in Ligen des FD-Spielbetriebs einschließlich
  # FD-Pokal nicht spielberechtigt.
  def release_result(license, league, team)
    return nil unless league.game_operation&.national?

    season_id = original(license)['season_id'].presence || league.season_id
    deadline = Setting.deadline_in_season('fd_release_end', season_id)
    return nil unless deadline

    clubs = team.all_club_ids
    # Spielgemeinschaft mit dem Stammverein (api#891 Abschnitt 4): Die Lizenz
    # braucht keine Freigabe, eine späte Freigabe an den SG-Partner ändert an
    # ihr nichts. So nimmt es auch invalidate_release_licenses! aus (Review
    # 30.12.2026).
    home_club_id = @player.home_club_entry&.dig('club_id')&.to_i
    return nil if home_club_id && clubs.include?(home_club_id)

    late = late_releases(season_id, deadline).any? { |r| clubs.include?(r.requesting_club_id) }
    return nil unless late

    Result.new(code: 'release_late',
               message: "nicht spielberechtigt im FD-Spielbetrieb – Freigabe nach dem #{deadline.strftime('%d.%m.')} " \
                        'beantragt')
  end

  # Antragsschluss vor dem Spieltag (LZO § 4.8, LicenseRequestCutoffs): Ein
  # Antrag nach dem Antragsschluss ist für diesen Spieltag nicht rechtzeitig,
  # ein Expressantrag bis zum Express-Schluss schon. Nur mit Spieltag und nur,
  # wo ein Antragsschluss gilt (FD-Spielbetrieb; Landesverband mit Wert). Nur
  # Hinweis.
  def cutoff_result(license, league, team)
    return nil if @at.nil?

    rules = LicenseRequestCutoffs.rules(league)
    return nil unless rules&.request

    applied = License.application_time(license, licenses: @player.licenses)
    return nil if applied.nil? || applied > @at

    game_date = @at.in_time_zone(SettingDeadlines::BERLIN).to_date
    return nil if applied <= LicenseRequestCutoffs.request_cutoff(rules, game_date)
    return nil if express_requested?(original(license)) && applied <= express_cutoff_for(rules, team, game_date)

    Result.new(code: 'request_after_cutoff',
               message: "Antrag nach Antragsschluss (#{Setting.weekday_time_value_text(rules.request)}) – " \
                        'für diesen Spieltag nicht rechtzeitig')
  end

  # Als Express beantragt, auch wenn die SBK den Zuschlag bei der Erteilung
  # gestrichen hat (`express` false, Markierung im Verlauf): Rechtzeitig war der
  # Antrag trotzdem (Review 30.12.2026).
  def express_requested?(license)
    license['express'].present? ||
      Array(license['history']).any? { |h| h.is_a?(Hash) && h[License::EXPRESS_WAIVED_KEY] == true }
  end

  def express_cutoff_for(rules, team, game_date)
    start = LicenseRequestCutoffs.first_start_on(team, game_date)
    LicenseRequestCutoffs.express_cutoff(rules, game_date, start)
  end

  # Festlegung C7 (23.12.2026): Lizenz eines Teams, das selbst in einer
  # FD-Fortführung spielt (ohne Vorrunde). Auch für weitere Stufen, in die das
  # Team über cup_leagues oder eine Kopie weiterkommt.
  def fd_continuation_license?(license, league)
    return false if league.continuation_type.blank?

    own = team_of(original(license))&.league
    own.present? && own.continuation_type.present? && own.game_operation&.national?
  end

  def lv_license?(license)
    own_league = team_of(original(license))&.league
    own_league.present? && !own_league.game_operation&.national?
  end

  def late_releases(season_id, deadline)
    @late_releases ||= {}
    @late_releases[[season_id, deadline]] ||=
      GfPlayabilityCache.releases_for(@player.id, season_id)
                        .select { |r| (d = Setting.berlin_date(r.created_at)) && d > deadline }
  end

  def fd_cup?(league)
    league.gf_cup_competition? && league.game_operation&.national?
  end

  def plays_in_affected_league?(erst_team, league)
    ids = Array(league.gf_6_8_league_ids).map(&:to_i)
    return false if ids.empty?
    return true if team_league_ids(erst_team).intersect?(ids)

    identities = League.where(id: ids).map(&:division_identity)
    League.where(id: team_league_ids(erst_team)).any? { |l| identities.include?(l.division_identity) }
  end

  def team_league_ids(team)
    ([team.league_id] + Array(team.cup_leagues)).compact.map(&:to_i)
  end

  # Erstlizenz desselben Wettbewerbs zum Zeitpunkt, ohne Kopien.
  def erst_license_for(license)
    source = original(license)
    key = @player.gf_competition_key(source)
    return nil unless key

    approved_licenses.find do |l|
      l['id'] != source['id'] && role_at(l) == 'erstlizenz' && @player.gf_competition_key(l) == key
    end
  end

  def approved_licenses
    @approved_licenses ||= Array(@player.licenses).select do |l|
      l.is_a?(Hash) && l[License::COPIED_FROM_KEY].blank? && status_at(l) == License::APPROVED
    end
  end

  def original(license)
    source_id = license[License::COPIED_FROM_KEY]
    return license if source_id.blank?

    Array(@player.licenses).find { |l| l['id'].to_s == source_id.to_s } || license
  end

  # Rolle der Lizenz (bei einer Kopie die der Quelle) zum Zeitpunkt.
  def role_at(license)
    source = original(license)
    return source['gf_role'].presence if @at.nil?

    history = Array(source['gf_role_history']).select { |h| h.is_a?(Hash) }
    return source['gf_role'].presence if history.empty?

    before = history.select { |h| (t = LicenseEffectiveStatus.parse_time(h['created_at'])) && t <= @at }
    return before.max_by { |h| LicenseEffectiveStatus.sort_key(h) }['gf_role'].presence if before.any?

    # Erst nach dem Spieltag zugeordnet; ein Tausch oder eine Korrektur (#1061)
    # setzt die andere Rolle voraus.
    first = history.min_by { |h| LicenseEffectiveStatus.sort_key(h) }
    return nil unless %w[swap correction].include?(first['source'])

    first['gf_role'] == 'erstlizenz' ? 'zweitlizenz' : 'erstlizenz'
  end

  # Status ohne Sperre zum Zeitpunkt.
  def status_at(license)
    return LicenseEffectiveStatus.base_status_id(license) if @at.nil?

    entries = Array(license['history']).select do |h|
      h['license_status_id'].to_i != License::SUSPENDED &&
        (t = LicenseEffectiveStatus.parse_time(h['created_at'])) && t <= @at
    end
    entries.max_by { |h| LicenseEffectiveStatus.sort_key(h) }&.dig('license_status_id').to_i
  end

  def team_of(license)
    @teams_by_id[license['team_id'].to_i] || @player.gf_team_of(license)
  end
end
