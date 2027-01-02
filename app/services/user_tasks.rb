# Offene Aufgaben eines Kontos für die Seite „Meine Aufgaben“.
#
# Nur Zählung, keine Entscheidung und keine Personendaten: Jede Kachel führt auf
# die Liste, in der entschieden wird. Die Bereiche folgen deshalb den Regeln
# dieser Listen; wer dort eine Regel ändert, muss sie hier nachziehen. Bei den
# Rechten am Zweitlizenz-Antrag teilen sich Liste und Zählung denselben Code
# (GfRequestClubFlags), beim Schiri-Bestand ebenso (RefereeScoping).
#
# Aufgeführt wird jede Aufgabe, für die das Konto zuständig ist, auch mit
# `count: 0`. So lässt sich „nichts offen“ von „nicht zuständig“ unterscheiden.
#
# Spieltagsberichte und Schiri-Feedback der Mannschaften stehen nicht hier: Die
# Oberfläche zählt sie aus `user/team_game_days` und `user/referee_feedbacks`.
class UserTasks
  include GfRequestClubFlags
  include RefereeScoping

  # Status eines abgeschlossenen Spielberichts, wie der Filter „Noch nicht
  # abgeschlossen“ der Spielberichtsübersicht.
  CLOSED_REPORT_STATUSES = %w[match_record_closed finalized].freeze

  # Ein offener Vorgang: zuständiger Spielbetrieb (nil = keiner) und seit wann.
  Entry = Struct.new(:game_operation_id, :since)

  attr_reader :current_user

  def initialize(user)
    @current_user = user
  end

  def self.responsible?(perm_hash)
    %i[admin sbk rsk vm tm].any? { |role| perm_hash[role].present? }
  end

  def call
    keys.map { |key| task(key) }
  end

  private

  def ph
    permission_hash
  end

  def admin?
    ph[:admin].present?
  end

  def association?
    admin? || ph[:sbk].present?
  end

  def global_association?
    admin? || Array(ph[:sbk]).include?(0)
  end

  def national_rsk?
    admin? || Array(ph[:rsk]).include?(0)
  end

  def club_ids
    @club_ids ||= Array(ph[:vm]).map(&:to_i)
  end

  def club_role?
    club_ids.any? || ph[:tm].present?
  end

  def keys
    club_keys + association_keys + referee_keys
  end

  # Bewusst ohne die Administration: Sie darf Vereinszustimmungen zwar
  # ersetzen, es ist aber nicht ihre Aufgabe.
  def club_keys
    list = []
    list << :transfer_club if club_ids.any?
    list += %i[gf_club_consent gf_person_consent gf_correction] if club_role? && gf_in_use?
    list << :course_club_confirmation if club_ids.any? && Setting.referee_courses_enabled?
    list
  end

  def association_keys
    return [] unless association?

    list = %i[license_requests transfer_association]
    list << :gf_association_consent if gf_in_use?
    list << :player_change_requests
    list << :proceeding_proposals if admin? || current_user.manual_proceeding_active_for_sbk?(ph)
    list << :match_reports_open
    list << :api_key_applications if admin?
    list
  end

  def referee_keys
    list = []
    list << :referee_change_requests if admin? || ph[:rsk].present?
    list << :referee_exclusion_requests if national_rsk?
    list << :course_results_review if national_rsk? || current_user.lv_rsk_review_enabled?(ph)
    list << :course_licensing if national_rsk? && Setting.referee_courses_enabled?
    list
  end

  # Wie der Menüpunkt „Zweitlizenz-Anträge“: Bei ausgeschaltetem Verfahren
  # laufen offene Anträge weiter.
  def gf_in_use?
    return @gf_in_use if defined?(@gf_in_use)

    @gf_in_use = GfLicenseRequest.enabled? || GfLicenseRequest.pending_any?
  end

  # Ein Fehler in einer Quelle darf nicht die ganze Übersicht kosten. Die Kachel
  # sagt dann, dass die Zahl fehlt, statt eine Null zu behaupten.
  def task(key)
    entries, extra = send(key)
    summary(entries).merge(key:, **(extra || {}))
  rescue StandardError => e
    Sentry.capture_exception(e, extra: { task: key, endpoint: 'user/tasks' })
    Rails.logger.error("[UserTasks] #{key}: #{e.class}: #{e.message}")
    { key:, count: nil, oldest: nil, game_operations: [] }
  end

  def summary(entries)
    { count: entries.size, oldest: entries.filter_map(&:since).min&.iso8601,
      game_operations: by_game_operation(entries) }
  end

  # Aufteilung nach Spielbetrieb nur für verbandsübergreifende Konten; ein
  # Landesverband sieht ohnehin nur die eigenen Vorgänge.
  def by_game_operation(entries)
    return [] unless global_association?

    counts = entries.filter_map(&:game_operation_id).tally
    return [] if counts.empty?

    names = GameOperation.where(id: counts.keys).to_h { |go| [go.id, go.short_name.presence || go.name] }
    counts.map { |id, count| { id:, name: names[id], count: } }.sort_by { |row| [-row[:count], row[:name].to_s] }
  end

  # ── Zustimmungen ────────────────────────────────────────────────────────────

  def transfer_club
    [TransferRequest.pending_for_club(club_ids).pluck(:created_at).map { |at| Entry.new(nil, at) }]
  end

  def transfer_association
    scope = admin? ? TransferRequest.where(status: 'pending_lv') : TransferRequest.pending_for_lv(ph[:sbk])
    [club_entries(scope.pluck(:former_club_id, :club_approved_at, :created_at)
                       .map { |club_id, approved_at, created_at| [club_id, approved_at || created_at] })]
  end

  def gf_club_consent
    consents = open_gf_consents.select do |consent|
      GfLicenseConsent::CLUB_PARTIES.include?(consent.party) && own_club?(consent.club_id) &&
        club_consent_allowed?(consent)
    end
    [consents.map { |c| Entry.new(nil, c.created_at) }]
  end

  # Zustimmung der Person fehlt, und eine Adresse für den Link gibt es nicht:
  # Der antragstellende Verein muss das unterschriebene Formular hochladen. Liegt
  # es der SBK zur Bestätigung vor, ist es deren Aufgabe (#1087).
  def gf_person_consent
    consents = open_gf_consents.select do |consent|
      request = consent.gf_license_request
      consent.email.blank? && own_club?(request.requesting_club_id) && may_upload?(consent, request)
    end
    [consents.map { |c| Entry.new(nil, c.created_at) }]
  end

  # Abgelehnte Zweitlizenz-Anträge, deren Lizenz noch beantragt ist: korrigieren
  # oder zurückziehen kann nur der antragstellende Verein.
  def gf_correction
    requests = gf_requests_scope.select do |request|
      request.awaiting_correction? && own_club?(request.requesting_club_id) && requester?(request)
    end
    [requests.map { |r| Entry.new(nil, r.decided_at || r.created_at) }]
  end

  # Erst wenn Person und Vereine zugestimmt haben, wie der Knopf in der Liste.
  def gf_association_consent
    consents = open_gf_consents.select do |consent|
      consent.party == 'game_operation' && consent.gf_license_request.club_consents_complete? &&
        (global_association? || ph[:sbk].include?(consent.game_operation_id))
    end
    [consents.map { |c| Entry.new(c.game_operation_id, c.created_at) } + gf_forms_to_review]
  end

  # Hochgeladene Formulare, die diese SBK bestätigen muss (GfConsentForm).
  def gf_forms_to_review
    open_gf_consents.select { |c| may_review_form?(c, c.gf_license_request) }.map do |c|
      Entry.new(GfConsentForm.authority(c.gf_license_request)&.id, c.document_uploaded_at || c.created_at)
    end
  end

  # Die Administration darf jede Vereinszustimmung abgeben. Hat ein solches
  # Konto zusätzlich eine Vereinsrolle, zählt nur der eigene Verein.
  def own_club?(club_id)
    !admin? || club_ids.include?(club_id) || current_user.tm_club_ids.include?(club_id)
  end

  def course_club_confirmation
    dates = RefereeCourseRegistration.where(status: 'pending_club', billing_club_id: club_ids).pluck(:created_at)
    [dates.map { |at| Entry.new(nil, at) }]
  end

  def open_gf_consents
    @open_gf_consents ||= gf_requests_scope.select(&:open?).flat_map(&:pending_consents)
  end

  # GfRequestClubFlags#gf_requests_scope liest Saison und „alle“ aus der
  # Anfrage. Hier zählen immer die offenen Anträge der laufenden Saison an.
  def params
    {}
  end

  # ── Entscheidungen ──────────────────────────────────────────────────────────

  # Offene Lizenzanträge, je Lizenz einmal und beim Spielbetrieb der Liga, der
  # die Mannschaft gehört (LicenseAccessScope#sbk_can_access_team?). Die Lizenzen
  # liegen als JSON an der Person; gelesen werden nur die der betroffenen
  # Mannschaften und nicht die ganzen Personen.
  def license_requests
    go_by_team = decidable_teams
    licenses = requested_licenses(go_by_team.keys)
    waiting = waiting_license_ids
    entries = licenses.map { |l| Entry.new(go_by_team[l['team_id'].to_i], requested_at(l)) }

    [entries, { express: licenses.count { |l| l['express'].present? },
                waiting: licenses.count { |l| waiting.include?(l['id'].to_s) } }]
  end

  def decidable_teams
    leagues = League.current_season
    leagues = leagues.where(game_operation_id: ph[:sbk]) unless global_association?
    Team.joins(:league).merge(leagues).pluck('teams.id', 'leagues.game_operation_id').to_h
  end

  def requested_licenses(team_ids)
    return [] if team_ids.empty?

    rows = Player.joins('CROSS JOIN LATERAL jsonb_array_elements(players.licenses) AS l')
                 .where("jsonb_typeof(players.licenses) = 'array'")
                 .where("(l->>'team_id')::int = ANY (ARRAY[?]::int[])", team_ids)
                 .pluck(Arel.sql('l'))
    rows.map { |row| row.is_a?(String) ? JSON.parse(row) : row }
        .select { |license| LicenseEffectiveStatus.base_status_id(license) == License::REQUESTED }
  end

  def requested_at(license)
    entry = LicenseEffectiveStatus.base_entry(license)
    entry && LicenseEffectiveStatus.parse_time(entry['created_at'])
  end

  # Zweitlizenz-Anträge, denen noch Zustimmungen fehlen oder die abgelehnt und
  # noch nicht ersetzt sind: Über die Lizenz kann der Verband noch nicht
  # entscheiden.
  def waiting_license_ids
    (GfLicenseRequest.second_licenses.where(status: 'pending_consents').pluck(:license_id) +
      GfLicenseRequest.awaiting_correction_now.map(&:license_id)).to_set(&:to_s)
  end

  def player_change_requests
    scope = PlayerChangeRequest.pending
    scope = scope.merge(PlayerChangeRequest.for_go(ph[:sbk])) unless admin?
    [club_entries(scope.pluck(:club_id, :created_at))]
  end

  def proceeding_proposals
    scope = ProceedingProposal.pending.joins(game: { game_day: :league })
    scope = scope.where(leagues: { game_operation_id: ph[:sbk] }) unless global_association?
    [scope.pluck('leagues.game_operation_id', 'proceeding_proposals.created_at').map { |row| Entry.new(*row) }]
  end

  def api_key_applications
    [ApiKeyApplication.pending.pluck(:created_at).map { |at| Entry.new(nil, at) }]
  end

  def referee_change_requests
    [referee_entries(RefereeChangeRequest)]
  end

  def referee_exclusion_requests
    [referee_entries(RefereeClubExclusionRequest)]
  end

  def referee_entries(model)
    model.pending.where(referee_id: scope_to_permitted_referees(Referee.all).select(:id))
         .pluck(:created_at).map { |at| Entry.new(nil, at) }
  end

  def course_results_review
    scope = RefereeCourseResult.pending_review.awaiting_lv_review
    unless national_rsk?
      scope = scope.for_state_associations(Club.responsible_state_association_ids(ph[:rsk].reject(&:zero?)))
    end
    [scope.pluck('referee_course_results.submitted_at').map { |at| Entry.new(nil, at) }]
  end

  def course_licensing
    [RefereeCourseResult.awaiting_fd_licensing.pluck(:created_at).map { |at| Entry.new(nil, at) }]
  end

  # ── Nacharbeit ──────────────────────────────────────────────────────────────

  # Spiele der laufenden Saison bis gestern ohne abgeschlossenen Bericht. Der
  # heutige Spieltag bleibt draußen, dort wird noch gespielt. `until` ist der
  # Bis-Filter, mit dem die Übersicht dieselben Spiele zeigt.
  def match_reports_open
    last_day = GameKickoff.today - 1
    games = Game.joins(game_day: :league).includes(game_day: :league)
                .where(leagues: { season_id: Setting.current_season_id })
                .where("TO_DATE(NULLIF(game_days.date, ''), 'YYYY-MM-DD') <= ?", last_day)
                .where("COALESCE(games.game_status, '') NOT IN (?)", CLOSED_REPORT_STATUSES)
    games = games.where(leagues: { game_operation_id: ph[:sbk] }) unless global_association?
    games = games.to_a
    obsolete = GameSeries.obsolete_game_ids(games)
    done = reviewed_report_ids(games)
    entries = games.reject { |game| obsolete.include?(game.id) || done.include?(game.id) }
                   .map { |game| Entry.new(game.game_day.league.game_operation_id, GameKickoff.at(game)) }

    [entries, { until: last_day.iso8601 }]
  end

  # Berichte, die die SBK als erledigt markiert hat. Kam danach etwas Neues
  # dazu, zählt der Vermerk nicht mehr, wie in der Übersicht „Spielberichte“.
  def reviewed_report_ids(games)
    ids = games.select(&:report_reviewed_at).map(&:id)
    return [] if ids.empty?

    Game.where(id: ids).includes(:game_scan, :game_referee_report, :proceeding_proposal, :game_protests)
        .reject { |game| GameReportLastChange.for(game)&.>(game.report_reviewed_at) }
        .map(&:id)
  end

  # Paare aus Verein und Zeitpunkt; der Spielbetrieb ist der für den Verein
  # zuständige.
  def club_entries(rows)
    clubs = global_association? ? Club.where(id: rows.map(&:first).uniq).index_by(&:id) : {}
    rows.map { |club_id, at| Entry.new(clubs[club_id]&.main_game_operation_id, at) }
  end
end
