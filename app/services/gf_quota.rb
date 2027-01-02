# Doppellizenz-Kontingent je Spielbetrieb (§ 6.6 / § 6.7 LZO, #1063).
#
# Regeln: FD-Ligen aus den Einstellungen (Vorgabe LZO FD: 6, davon 2 mit
# Lizenzen in 1. und 2. FBL), LV-Ligen aus der Verbandsmaske, im Verbund vom
# Dachverband geerbt. Leere Grenze = keine Prüfung. Jedes Team wird nach den
# Regeln SEINES Spielbetriebs geprüft.
#
# Zählung am Team der Hauptrunde:
#   - jede Person mit einer gespeicherten Kombination (aktives Paar, nicht
#     „zählt nicht“), an beiden Teams, egal wo die Erstlizenz liegt;
#   - dazu erteilte Zweitlizenz-Anträge, deren neue Lizenz erteilt und deren
#     bestehende noch beantragt ist (das Paar fehlt noch, der Platz ist aber
#     vergeben);
#   - offene Anträge zählen nicht, sie erscheinen nur als Hinweis;
#   - U19-Spielberechtigte (Altersklasse U19, #1064) zählen nicht, wenn der
#     Spielbetrieb das so festlegt.
# Teilgrenze: Personen, deren beide Teams in den gewählten Ligaklassen spielen.
class GfQuota
  Rules = Struct.new(:limit, :top_limit, :top_classes, :u19_not_counted, :u19_second_allowed, :national,
                     keyword_init: true)
  CLASS_FALLBACK = { '1fbl' => '1. FBL', '2fbl' => '2. FBL', 'rl' => 'Regionalliga', 'vl' => 'Verbandsliga',
                     'll' => 'Landesliga' }.freeze
  # roles: Team-ID => Rolle (erstlizenz | zweitlizenz) der Lizenz an diesem Team.
  Entry = Struct.new(:player_id, :team_ids, :roles, keyword_init: true)

  # Regeln für das Team (Hauptrunde) oder nil ohne Spielbetrieb.
  def self.rules_for(team)
    go = main_team(team)&.league&.game_operation
    return nil unless go

    source = go.national? ? Setting.current : go.state_association&.settings_source
    return nil unless source

    Rules.new(limit: source.gf_quota_limit, top_limit: source.gf_quota_top_limit,
              top_classes: Array(source.gf_quota_top_classes).map { |c| c.to_s.downcase }.compact_blank,
              u19_not_counted: source.gf_quota_u19_not_counted ? true : false,
              u19_second_allowed: source.gf_quota_u19_second_allowed ? true : false,
              national: go.national? || false)
  end

  def self.main_team(team)
    team&.main_round_team
  end

  def self.u19_eligible?(player, season_id)
    return false if player&.birthdate.blank?

    u19 = GfPlayabilityCache.u19_age_class
    return false if u19.nil? || u19.limits_for(season_id).nil?

    u19.eligible?(player.birthdate, season_id, player.gender)
  end

  def initialize(team, season_id: nil)
    @team = self.class.main_team(team)
    @season_id = (season_id || @team&.league&.season_id).to_i
    @rules = self.class.rules_for(@team)
  end

  attr_reader :team, :rules

  def entries
    # Nur erteilte Kombinationen; offene Zweitlizenz-Anträge zählen erst mit der
    # Erteilung (geprüft wird dann erneut, siehe GfRoleAssignment).
    @entries ||= all_entries.reject { |e| not_counted?(e) }
  end

  # Personen mit Kombination, die nicht zählen (U19-Spielberechtigte, wenn der
  # Spielbetrieb das festlegt).
  def not_counted_entries
    all_entries.select { |e| not_counted?(e) }
  end

  def used
    entries.size
  end

  def top_used
    entries.count { |e| top?(e.team_ids) }
  end

  def top?(team_ids)
    return false if rules.nil? || rules.top_classes.empty?

    classes = Team.where(id: team_ids).map { |t| t.main_round_league&.league_class_id.to_s.downcase }
    classes.size == 2 && classes.all? { |c| rules.top_classes.include?(c) }
  end

  # Absagen für eine weitere Person mit den Teams `team_ids` (bzw. nur Prüfung
  # der Grenze, wenn die Person schon zählt). Leer = Platz frei.
  def blocked_reasons(player, team_ids)
    return [] if rules.nil? || @team.nil?
    return [] if rules.u19_not_counted && self.class.u19_eligible?(player, @season_id)
    return [] if entries.any? { |e| e.player_id == player.id }

    reasons = []
    if rules.limit && used + 1 > rules.limit
      reasons << "Kontingent erreicht: #{@team.name} hat bereits #{used} von höchstens #{rules.limit} " \
                 "Personen mit zwei GF-Ligalizenzen (#{paragraph})."
    end
    if rules.top_limit && top?(team_ids) && top_used + 1 > rules.top_limit
      reasons << "Teilkontingent erreicht: #{@team.name} hat bereits #{top_used} von höchstens " \
                 "#{rules.top_limit} Personen mit Lizenzen in #{top_label} (#{paragraph})."
    end
    reasons
  end

  # Warnungen für den Bestand (Stand über der Grenze), z. B. nach einer
  # Erteilung durch den Admin.
  def warnings
    return [] if rules.nil? || @team.nil?

    result = []
    # „Kontingent nach … überschritten: …“ (Fund 21, Staging-Test 28.12.2026).
    if rules.limit && used > rules.limit
      result << "Kontingent nach #{paragraph_phrase} überschritten: #{@team.name} hat #{used} Personen mit zwei " \
                "GF-Lizenzen (höchstens #{rules.limit})."
    end
    if rules.top_limit && top_used > rules.top_limit
      result << "Kontingent nach #{paragraph_phrase} überschritten: #{@team.name} hat #{top_used} Personen mit " \
                "Lizenzen in #{top_label} (höchstens #{rules.top_limit})."
    end
    result
  end

  # Offene Zweitlizenz-Anträge mit diesem Team, nur als Hinweis.
  def open_requests
    return 0 unless @team

    GfLicenseRequest.second_licenses.open.where(season_id: @season_id)
                    .where('team_id = :id OR existing_team_id = :id', id: @team.id).count
  end

  # Für die Teamseite: Stand und gezählte Personen des eigenen Teams.
  #
  # Je Person die Rolle hier und am anderen Team samt Liga und Spielbetrieb;
  # `not_counted` listet die nicht gezählten U19-Spielberechtigten (Fund 18/19,
  # Staging-Test 28.12.2026).
  def summary
    return { team_id: @team&.id, rules: nil } if rules.nil?

    skipped = not_counted_entries
    players = Player.where(id: (entries + skipped).map(&:player_id)).index_by(&:id)
    teams = summary_teams(entries + skipped)
    {
      team_id: @team.id, team_name: @team.name,
      rules: rules.to_h.except(:national).merge(source: rules.national ? 'fd' : 'lv'),
      limit: rules.limit, used:, free: rules.limit ? [rules.limit - used, 0].max : nil,
      top_limit: rules.top_limit, top_used:, top_label:, open_requests:,
      persons: entries.map do |e|
        other_id = (e.team_ids - [@team.id]).first
        person_json(e, players, teams).merge(
          role_here: e.roles&.dig(@team.id), other_role: e.roles&.dig(other_id), other_team_id: other_id,
          top: top?(e.team_ids)
        )
      end,
      not_counted: skipped.map { |e| person_json(e, players, teams).merge(reason: 'u19') }
    }
  end

  private

  def all_entries
    @all_entries ||= (pair_entries + granted_request_entries).uniq(&:player_id)
  end

  # Liga und Spielbetrieb samt gespeichertem Vorrundenteam vorgeladen: Für
  # eine Mannschaft ohne Vorrunde fragt main_round_league in person_json dann
  # nicht mehr je Person nach (Review 29.12.2026).
  def summary_teams(entries)
    Team.where(id: entries.flat_map(&:team_ids))
        .includes(league: :game_operation, preround_team: { league: :game_operation }).index_by(&:id)
  end

  def person_json(entry, players, teams)
    other = teams[(entry.team_ids - [@team.id]).first]
    league = other && (@main_round_leagues ||= {}).fetch(other.id) { @main_round_leagues[other.id] = other.main_round_league }
    go = league&.game_operation
    p = players[entry.player_id]
    { player_id: entry.player_id, name: [p&.first_name, p&.last_name].compact.join(' '),
      other_team_name: other&.name, other_league_name: league&.name,
      other_game_operation: go&.short_name.presence || go&.name }
  end

  def paragraph
    rules&.national ? '§ 6.6 LZO' : 'Ordnung des Landesverbands'
  end

  def paragraph_phrase
    rules&.national ? '§ 6.6 LZO' : 'der Ordnung des Landesverbands'
  end

  def top_label
    rules.top_classes.map { |c| Setting.league_class(c).presence || CLASS_FALLBACK.fetch(c, c) }.join(' und ')
  end

  def pair_entries
    return [] unless @team

    GfLicensePair.active.where(season_id: @season_id, not_counted: false)
                 .where('erst_team_id = :id OR zweit_team_id = :id', id: @team.id).map do |pair|
      Entry.new(player_id: pair.player_id, team_ids: [pair.erst_team_id, pair.zweit_team_id].compact,
                roles: { pair.erst_team_id => 'erstlizenz', pair.zweit_team_id => 'zweitlizenz' }.compact)
    end
  end

  # Erteilter Zweitlizenz-Antrag ohne Paar: Die neue Lizenz ist erteilt, die
  # bestehende noch beantragt. Der Platz bleibt belegt, bis die bestehende
  # erteilt ist; dann zählt das Paar (Review 23.12.2026). Endet eine der beiden
  # oder ist die bestehende abgelehnt, zählt der Antrag nicht mehr; lebt sie
  # wieder auf, prüft das Wiedereröffnen bzw. die Erteilung das Kontingent neu.
  def granted_request_entries
    return [] unless @team

    requests = GfLicenseRequest.second_licenses.where(status: 'approved', season_id: @season_id)
                               .where('team_id = :id OR existing_team_id = :id', id: @team.id).includes(:player)
    requests.select { |r| awaiting_pair?(r) }.map do |r|
      Entry.new(player_id: r.player_id, team_ids: [r.team_id, r.existing_team_id].compact,
                roles: { r.team_id => r.requested_role, r.existing_team_id => r.role_for(r.existing_license_id) })
    end
  end

  def awaiting_pair?(request)
    player = request.player
    return false unless player

    granted = player.license_by_id(request.license_id)
    existing = player.license_by_id(request.existing_license_id)
    return false unless granted && existing
    return false unless player.gf_base_status(granted) == License::APPROVED &&
                        player.gf_base_status(existing) == License::REQUESTED

    # Mit Person: Altbestände teilen sich vereinzelt Lizenz-IDs.
    ids = [request.license_id, request.existing_license_id]
    !GfLicensePair.exists?(player_id: player.id, erst_license_id: ids, zweit_license_id: ids)
  end

  def not_counted?(entry)
    return false unless rules&.u19_not_counted

    @u19_cache ||= {}
    @u19_cache.fetch(entry.player_id) do
      @u19_cache[entry.player_id] = self.class.u19_eligible?(Player.find_by(id: entry.player_id), @season_id)
    end
  end
end
