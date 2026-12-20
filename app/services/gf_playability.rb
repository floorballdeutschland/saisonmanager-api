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

    cup_result(license, league, team) || pairing_result(license, league, team)
  end

  private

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
