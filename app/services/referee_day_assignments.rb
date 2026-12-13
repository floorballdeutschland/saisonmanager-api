# Andere Ansetzungen eines Tages je Schiedsrichter, eingestuft gegen das Spiel,
# das gerade besetzt wird (#1050). Grundlage der Hinweise in der Ansetzung:
# Seit #1050 sperrt ein zweiter Einsatz am selben Tag nicht mehr, die Ansetzung
# soll nur sehen, worauf sie achten muss.
#
# Einstufung (`kind`), immer vom Zielspiel aus gesehen:
#   same_arena_overlap  – gleiche Halle, Zeitfenster überschneiden sich
#   other_arena         – andere (oder unbekannte) Halle, keine Überschneidung
#                         bzw. nicht prüfbar
#   other_arena_overlap – andere (oder unbekannte) Halle, Überschneidung
#   unknown_time        – gleiche Halle, Anpfiff eines der Spiele unbekannt
# Gleiche Halle ohne Überschneidung ist der gewollte Normalfall bei Turnieren
# und erscheint gar nicht.
#
# Zeitfenster = Game#occupancy_window (Anpfiff + Spieldauer der Liga), wie bei
# der Hallenbelegungsprüfung (GameScheduleConflicts).
#
# Sichtbarkeit: Details (Spiel, Anpfiff, Halle, Einstufung) gibt es nur, wenn
# das Spiel im Bereich des Ansetzers liegt oder die Person dort veröffentlicht
# als Schiri 1/2 steht – dann steht sie ohnehin öffentlich im Spielplan
# (nominated_referee_string). Der Coach steht dort nicht; sein Einsatz in einem
# fremden Bereich bleibt deshalb auch veröffentlicht ohne Details. Alles
# andere erscheint nur als `restricted`, ohne Spiel, Halle, Einstufung und
# Rolle.
class RefereeDayAssignments
  ROLES = { referee1_id: 'referee1', referee2_id: 'referee2', coach_id: 'coach' }.freeze
  STATUSES = %w[tentative published].freeze

  # Für viele Zielspiele auf einmal (Spieleliste der Ansetzung): eine Abfrage
  # für alle Tage statt einer je Spiel.
  #
  # people_by_game: { game_id => [referee_id, …] } – die Personen, die im
  #                 jeweiligen Spiel angesetzt sind
  # Ergebnis:       { game_id => { referee_id => [Eintrag, …] } }, nur Spiele
  #                 mit Einträgen
  def self.for_games(games, people_by_game, detail_go_ids:)
    targets = games.select { |g| people_by_game[g.id].present? && g.game_day&.date.present? }
    return {} if targets.empty?

    ids = targets.flat_map { |g| people_by_game[g.id] }.uniq
    dates = targets.map { |g| g.game_day.date }.uniq
    by_date = base_scope(ids).where(game_days: { date: dates }).to_a.group_by { |a| a.game.game_day.date }

    targets.each_with_object({}) do |game, out|
      date = begin
        Date.parse(game.game_day.date)
      rescue Date::Error
        next
      end
      result = new(date:, referee_ids: people_by_game[game.id], target_game: game,
                   detail_go_ids:, preloaded: by_date[game.game_day.date] || []).by_referee
      out[game.id] = result if result.present?
    end
  end

  def self.base_scope(referee_ids)
    RefereeAssignment.where(status: STATUSES)
                     .where('referee1_id IN (:ids) OR referee2_id IN (:ids) OR coach_id IN (:ids)', ids: referee_ids)
                     .joins(game: :game_day)
                     .includes(game: [:home_team, :guest_team, { game_day: %i[league arena] }])
  end

  # date:          Datum des Spieltags (Date)
  # referee_ids:   Kandidaten, für die Einträge gebraucht werden
  # target_game:   das Spiel, das besetzt wird (nil → Halle und Zeit unbekannt)
  # detail_go_ids: Spielbetriebe mit vollen Details für vorläufige Ansetzungen;
  #                nil = alle (Admin, bundesweite Ansetzung)
  # preloaded:     bereits geladene Ansetzungen des Tages (siehe .for_games)
  def initialize(date:, referee_ids:, target_game: nil, detail_go_ids: nil, preloaded: nil)
    @date = date
    @referee_ids = referee_ids.compact.uniq
    @target_game = target_game
    @detail_go_ids = detail_go_ids
    @preloaded = preloaded
  end

  # { referee_id => [Eintrag, …] }, nur für Kandidaten mit anderen Ansetzungen.
  # Reihenfolge je Person: nach Anpfiff, unbekannter Anpfiff zuletzt.
  def by_referee
    return {} if @referee_ids.empty?

    result = Hash.new { |h, k| h[k] = [] }
    assignments.each do |assignment|
      ROLES.each do |column, role|
        rid = assignment.public_send(column)
        next unless rid && @referee_ids.include?(rid)

        entry = entry_for(assignment, role)
        result[rid] << entry if entry
      end
    end
    result.transform_values { |list| list.sort_by { |e| e[:start_time].presence || '99:99' } }
  end

  private

  def assignments
    target_id = @target_game&.id
    return @preloaded.reject { |a| a.game_id == target_id } if @preloaded

    scope = self.class.base_scope(@referee_ids)
                .where("TO_DATE(game_days.date, 'YYYY-MM-DD') = ?", @date)
    scope = scope.where.not(game_id: target_id) if target_id
    scope.to_a
  end

  def entry_for(assignment, role)
    game = assignment.game
    return { status: assignment.status, restricted: true } unless details_visible?(assignment, role)

    kind = classify(game)
    return nil unless kind

    {
      role:,
      status: assignment.status,
      restricted: false,
      kind:,
      game_id: game.id,
      game_number: game.game_number,
      start_time: game.start_time.presence,
      home_team: game.home_team&.name,
      guest_team: game.guest_team&.name,
      league: game.game_day.league&.name,
      arena: game.game_day.arena&.name,
      arena_city: game.game_day.arena&.city
    }
  end

  def details_visible?(assignment, role)
    return true if @detail_go_ids.nil?
    return true if assignment.status == 'published' && role != 'coach'

    @detail_go_ids.include?(assignment.game.game_day.league&.game_operation_id)
  end

  def classify(game)
    overlap = overlap_with_target(game)

    if same_arena?(game)
      return 'unknown_time' if overlap.nil?

      overlap ? 'same_arena_overlap' : nil
    else
      overlap ? 'other_arena_overlap' : 'other_arena'
    end
  end

  # Gleiche Halle nur, wenn beide Spieltage eine Halle tragen und es dieselbe
  # ist. Unbekannt zählt als „anderer Ort" – die vorsichtige Seite.
  def same_arena?(game)
    target_arena = @target_game&.game_day&.arena_id
    target_arena.present? && game.game_day.arena_id == target_arena
  end

  # true/false, oder nil, wenn eines der Zeitfenster nicht feststeht.
  def overlap_with_target(game)
    a = target_window
    b = game.occupancy_window
    return nil if a.nil? || b.nil?

    a.begin < b.end && b.begin < a.end
  end

  def target_window
    return @target_window if defined?(@target_window)

    @target_window = @target_game&.occupancy_window
  end
end
