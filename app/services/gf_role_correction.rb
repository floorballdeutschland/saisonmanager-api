# Korrektur einer falschen Erst-/Zweitlizenz-Zuordnung (#1061).
#
# Eine Korrektur vertauscht die Rollen des Paars wie ein Tausch, zählt aber nicht
# als Tausch nach § 6.5.a LZO. Sie braucht eine Begründung.
#
# Für die SBK gilt:
#
#   - Frist: bis zum ersten gespielten Spiel, in dem die Person mit einer der
#     beiden Lizenzen (oder einer ihrer Kopien) eingesetzt wurde, höchstens
#     `gf_role_correction_days` Tage (#1062). Bezugspunkt ist die jüngste manuelle
#     Zuordnung des Paars (Erstzuordnung, Tausch oder Korrektur). Die Tauschfrist
#     gilt nicht.
#   - Zuständig ist die SBK nach api#891 Abschnitt 8. Ist die jüngste manuelle
#     Zuordnung die Erstzuordnung, darf auch die SBK korrigieren, die sie
#     vorgenommen hat (nicht bei Paaren aus dem Bestand). Einen Tausch
#     korrigiert nur die SBK, die ihn entschieden hat.
#   - Eine Korrektur je Saison und Wettbewerb.
#
# Korrigiert die SBK einen Tausch, gilt dieser Tausch als Korrektur: Der Eintrag
# bleibt stehen und wird gekennzeichnet, der Tausch der Saison ist wieder frei.
#
# Der Admin darf immer korrigieren und einen gebuchten Tausch nachträglich als
# Korrektur kennzeichnen (`reclassify`); die Kennzeichnung zählt nicht auf die
# Grenze von einer Korrektur je Saison.
#
# `status` und `correct` prüfen mit derselben Methode, damit Anzeige und
# Endpunkt nicht auseinanderlaufen.
class GfRoleCorrection
  CORRECTION_LIMIT = 1
  # COALESCE: Ein Spiel ohne Status (NULL) wäre sonst weder gespielt noch ungespielt.
  PLAYED_SQL = "COALESCE(games.ended, FALSE) OR COALESCE(games.game_ended, FALSE) OR " \
               "COALESCE(games.game_status, '') IN ('match_record_closed', 'finalized')".freeze

  attr_reader :player, :user, :ph, :notification

  def initialize(player, user:, ph:)
    @player = player
    @user = user
    @ph = ph || {}
  end

  def admin?
    ph[:admin].present?
  end

  # Angaben für das Spielerprofil (nur SBK und Admin).
  def status(pair)
    check = evaluate(pair)
    {
      allowed: check[:allowed],
      deadline: check[:deadline]&.iso8601,
      next_game: check[:blocked_reason] ? nil : next_game(pair),
      blocked_reason: check[:blocked_reason],
      blocked_at: check[:blocked_at]&.iso8601,
      game: check[:game] && game_json(check[:game]),
      authority: check[:authority]&.label,
      message: message(check)
    }
  end

  # Gibt einen Absagetext oder nil zurück. Mutiert den Spieler nur im Speicher.
  def correct(license, role, reason)
    reason = reason.to_s.strip
    return 'Für eine Korrektur ist eine Begründung nötig.' if reason.blank?
    return 'Ungültige Erst-/Zweitlizenz-Zuordnung.' if GfLicensePair::ROLES.exclude?(role.to_s)

    pair = active_pair_for(license)
    return 'Zu dieser Lizenz besteht keine Kombination aus Erst- und Zweitlizenz.' unless pair
    return 'Die Zuordnung ist unverändert.' if pair.role_for(license_id(license)) == role.to_s

    check = evaluate(pair)
    return message(check) unless check[:allowed]

    corrected = check[:reference]
    event = pair.correct!(created_by: user&.id, reason:,
                          game_operation_id: GfRoleAuthority.for_pair(pair)&.game_operation_id)
    # Korrektur eines fehlerhaften Tauschs: Der Tausch gilt als Korrektur.
    if corrected&.kind == 'swap' && !corrected.reclassified?
      corrected.reclassify!(as: 'correction', reason:, by: user&.id, entry_id: event.entry_id)
    end
    # Die Lizenz, deren Rolle gewählt wurde, trägt `correction`, die andere die
    # Gegenbuchung mit Verweis.
    chosen_erst = role.to_s == 'erstlizenz'
    player.apply_gf_pair_roles(pair, user&.id, source: chosen_erst ? 'correction' : 'auto',
                                               partner_source: chosen_erst ? 'auto' : 'correction',
                                               extra: { 'correction' => true, 'reason' => reason,
                                                        'event_id' => event.entry_id })
    @notification = { pair:, event:, kind: :correction }
    nil
  end

  # Nachträgliche Kennzeichnung eines Tauschs als Korrektur (nur Admin).
  def reclassify(entry_id, reason)
    return 'Einen Tausch als Korrektur kennzeichnen darf nur die FD-Administration.' unless admin?

    reason = reason.to_s.strip
    return 'Für die Kennzeichnung ist eine Begründung nötig.' if reason.blank?

    event = GfLicensePairEvent.joins(:gf_license_pair)
                              .find_by(entry_id: entry_id.to_s, gf_license_pairs: { player_id: player.id })
    return 'Eintrag nicht gefunden.' unless event
    return 'Nur ein Tausch lässt sich als Korrektur kennzeichnen.' unless event.kind == 'swap'
    return 'Dieser Tausch ist bereits als Korrektur gekennzeichnet.' if event.reclassified?

    event.reclassify!(as: 'correction', reason:, by: user&.id)
    @notification = { pair: event.gf_license_pair, event:, kind: :reclassify }
    nil
  end

  # Verlauf der Kombinationen eines Wettbewerbs für das Profil, jüngster zuerst.
  def events(season_id, female)
    events = GfLicensePair.competition_events(player.id, season_id, female).includes(:gf_license_pair).to_a
    users = User.where(id: events.flat_map { |e| [e.created_by, e.reclassified_by] }.compact.uniq).index_by(&:id)
    op_ids = events.flat_map { |e| [e.game_operation_id] + request_game_operation_ids(e) }.compact.uniq
    ops = GameOperation.where(id: op_ids).index_by(&:id)
    op_name = ->(id) { ops[id]&.short_name.presence || ops[id]&.name }
    events.sort_by { |e| [e.effective_at, e.id] }.reverse.map do |e|
      {
        entry_id: e.entry_id, kind: e.kind, at: e.effective_at&.iso8601, reason: e.reason,
        by: user_label(users[e.created_by]),
        game_operation: op_name.call(e.game_operation_id),
        # Tausch per Antrag im SM (#1063) mit den SBKs der Zustimmungen (Fund 24);
        # eine Zuordnung aus einem erteilten Zweitlizenz-Antrag ist kein Tausch.
        via_request: e.kind == 'swap' && e.data.is_a?(Hash) && e.data['gf_license_request_id'].present?,
        request_game_operations: request_game_operation_ids(e).filter_map { |id| op_name.call(id) },
        erst_license_id: e.erst_license_id, zweit_license_id: e.zweit_license_id,
        reclassified_as: e.reclassified_as, reclassified_reason: e.reclassified_reason,
        reclassified_at: e.reclassified_at&.iso8601, reclassified_by: user_label(users[e.reclassified_by]),
        reclassified_entry_id: e.reclassified_entry_id
      }.compact
    end
  end

  # --- intern -------------------------------------------------------------------

  private

  def request_game_operation_ids(event)
    data = event.data
    data.is_a?(Hash) ? Array(data['game_operation_ids']).map(&:to_i) : []
  end

  def license_id(license)
    Player.license_entry_id(license)
  end

  def active_pair_for(license)
    key = player.gf_competition_key(license)
    return nil unless key

    pair = player.gf_active_pair(*key)
    pair&.includes_license?(license_id(license)) ? pair : nil
  end

  def evaluate(pair)
    reference = pair.latest_manual_event
    reference_at = reference&.effective_at || pair.created_at
    deadline = Setting.berlin_date(reference_at) + Setting.deadline_duration('gf_role_correction_days')
    authority = GfRoleAuthority.for_pair(pair)
    result = { reference:, deadline:, authority:, blocked_reason: nil, blocked_at: nil, game: nil }

    if !admin? && admin_only?(reference)
      result[:blocked_reason] = 'admin_only'
    elsif !admin? && !permitted?(reference, authority)
      result[:blocked_reason] = 'authority'
    elsif (game = first_game_after(pair, reference_at))
      result.merge!(blocked_reason: 'game', blocked_at: game_date(game), game:)
    elsif Setting.berlin_today > deadline
      result.merge!(blocked_reason: 'deadline', blocked_at: deadline)
    elsif (used = corrections_used(pair))
      result.merge!(blocked_reason: 'used', blocked_at: Setting.berlin_date(used.created_at))
    end
    result[:allowed] = admin? || result[:blocked_reason].nil?
    result
  end

  # Was alle Beteiligten im Antrag (#1063) oder die FD-Administration
  # entschieden haben, korrigiert nur der Admin: ein Tausch aus dem
  # Tauschantrag, eine Erstzuordnung aus dem Zweitlizenz-Antrag, ein Tausch oder
  # eine Zuordnung durch den Admin (Review 23.12.2026).
  def admin_only?(reference)
    data = reference&.data
    return false unless data.is_a?(Hash) && %w[swap assign].include?(reference.kind)

    data['gf_license_request_id'].present? || data['by_admin'].present?
  end

  def permitted?(reference, authority)
    # Die FD-SBK (Recht 0) handelt hier als SBK des nationalen Spielbetriebs,
    # nicht für alle (Review 23.12.2026).
    sbk = Array(ph[:sbk]).flatten.map(&:to_i).map { |id| id.zero? ? national_game_operation_id : id }.compact
    return false if sbk.empty?

    responsible = sbk.include?(authority&.game_operation_id.to_i)
    case reference&.kind
    when 'swap'
      # Einen Tausch korrigiert nur die SBK, die ihn entschieden hat.
      reference.game_operation_id.present? ? sbk.include?(reference.game_operation_id.to_i) : responsible
    when 'assign'
      # Zusätzlich die SBK der Erstzuordnung, nicht bei Paaren aus dem Bestand.
      responsible || (!reference.legacy? && sbk.include?(reference.game_operation_id.to_i))
    else
      responsible
    end
  end

  def national_game_operation_id
    return @national_game_operation_id if defined?(@national_game_operation_id)

    @national_game_operation_id = GameOperation.find_by(national: true)&.id
  end

  # Jüngste Korrektur, wenn die Grenze je Saison und Wettbewerb erreicht ist.
  def corrections_used(pair)
    corrections = GfLicensePair.corrections(player.id, pair.season_id, pair.female).order(:created_at).to_a
    corrections.size >= CORRECTION_LIMIT ? corrections.last : nil
  end

  # Mannschaften der beiden Lizenzen und ihrer Kopien (api#891 Abschnitt 7).
  def team_ids(pair)
    ids = pair.license_ids
    Array(player.licenses).filter_map do |l|
      next unless l.is_a?(Hash)
      next unless ids.include?(license_id(l).to_s) || ids.include?(l['copied_from_license_id'].to_s)

      l['team_id'].presence&.to_i
    end.uniq
  end

  # Erstes gespielte Spiel nach dem Bezugspunkt, in dem die Person für eine der
  # Mannschaften aufgestellt war. Ein heutiges, noch nicht gespieltes oder ein
  # abgesagtes Spiel zählt nicht.
  def first_game_after(pair, reference_at)
    teams = team_ids(pair)
    return nil if teams.empty?

    pid = player.id.to_i
    Game.includes(:game_day)
        .where('games.home_team_id IN (:t) OR games.guest_team_id IN (:t)', t: teams)
        .where(PLAYED_SQL)
        .where('games.players @> ? OR games.players @> ?',
               { home: [{ player_id: pid }] }.to_json, { guest: [{ player_id: pid }] }.to_json)
        .to_a
        .select { |g| played_for_team?(g, teams, pid) }
        .filter_map { |g| (start = game_start(g)) && start > reference_at ? [start, g] : nil }
        .min_by(&:first)&.last
  end

  def played_for_team?(game, teams, pid)
    players = game.players.is_a?(Hash) ? game.players : {}
    sides = []
    sides << 'home' if teams.include?(game.home_team_id.to_i)
    sides << 'guest' if teams.include?(game.guest_team_id.to_i)
    sides.any? { |side| Array(players[side]).any? { |p| p.is_a?(Hash) && p['player_id'].to_i == pid } }
  end

  # Spielbeginn in deutscher Zeit; ohne Uhrzeit Ende des Spieltags.
  def game_start(game)
    raw = game.game_day&.date
    return nil if raw.blank?

    date = Date.parse(raw.to_s)
    time = game.start_time.to_s[/\A(\d{1,2}):(\d{2})/] ? game.start_time.to_s : nil
    zone = ActiveSupport::TimeZone['Europe/Berlin']
    time ? zone.parse("#{date.iso8601} #{time}") : zone.local(date.year, date.month, date.day).end_of_day
  rescue ArgumentError, TypeError
    nil
  end

  def game_date(game)
    game_start(game)&.to_date
  end

  def game_json(game)
    {
      id: game.id, game_number: game.game_number, date: game_date(game)&.iso8601,
      home: game.home_team&.name, guest: game.guest_team&.name
    }
  end

  def next_game(pair)
    teams = team_ids(pair)
    return nil if teams.empty?

    today = Setting.berlin_today
    game = Game.joins(:game_day)
               .where('games.home_team_id IN (:t) OR games.guest_team_id IN (:t)', t: teams)
               .where("NOT (#{PLAYED_SQL})")
               .where('game_days.date >= ?', today.iso8601)
               .includes(:game_day).to_a
               .min_by { |g| game_start(g) || Time.zone.at(0) }
    return nil unless game

    team = teams.include?(game.home_team_id.to_i) ? game.home_team : game.guest_team
    { date: game_date(game)&.iso8601, team_name: team&.name }
  end

  def message(check)
    date = ->(d) { d&.strftime('%d.%m.%Y') }
    admin_note = ' Korrektur nur noch durch die FD-Administration.'
    case check[:blocked_reason]
    when 'admin_only'
      'Eine Zuordnung aus einem Antrag im Saisonmanager oder durch die FD-Administration korrigiert nur die ' \
        'FD-Administration.'
    when 'authority'
      "Zuständig ist die SBK #{check[:authority]&.label || 'des zuständigen Spielbetriebs'}."
    when 'game'
      g = check[:game]
      number = g.game_number.present? ? "Spiel #{g.game_number}, " : ''
      "Spieler am #{date.call(check[:blocked_at])} eingesetzt (#{number}" \
        "#{g.home_team&.name} – #{g.guest_team&.name}).#{admin_note}"
    when 'deadline'
      "Frist abgelaufen am #{date.call(check[:blocked_at])}.#{admin_note}"
    when 'used'
      "Korrektur der Saison bereits erfolgt am #{date.call(check[:blocked_at])}.#{admin_note}"
    else
      "Korrektur möglich bis spätestens #{date.call(check[:deadline])}, endet früher mit dem ersten Einsatz."
    end
  end

  def user_label(user)
    return nil unless user

    [user.first_name, user.last_name].compact_blank.join(' ').presence || user.user_name
  end
end
