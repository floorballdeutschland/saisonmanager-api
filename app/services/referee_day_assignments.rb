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
# die andere Ansetzung veröffentlicht ist – dann steht sie ohnehin öffentlich
# im Spielplan – oder das Spiel im Bereich des Ansetzers liegt. Eine vorläufige
# Ansetzung eines fremden Bereichs erscheint nur als `restricted`, ohne Spiel,
# Halle und Einstufung.
class RefereeDayAssignments
  ROLES = { referee1_id: 'referee1', referee2_id: 'referee2', coach_id: 'coach' }.freeze

  # date:          Datum des Spieltags (Date)
  # referee_ids:   Kandidaten, für die Einträge gebraucht werden
  # target_game:   das Spiel, das besetzt wird (nil → Halle und Zeit unbekannt)
  # detail_go_ids: Spielbetriebe mit vollen Details für vorläufige Ansetzungen;
  #                nil = alle (Admin, bundesweite Ansetzung)
  def initialize(date:, referee_ids:, target_game: nil, detail_go_ids: nil)
    @date = date
    @referee_ids = referee_ids.compact.uniq
    @target_game = target_game
    @detail_go_ids = detail_go_ids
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
    ids = @referee_ids
    scope = RefereeAssignment.where(status: %w[tentative published])
                             .where('referee1_id IN (:ids) OR referee2_id IN (:ids) OR coach_id IN (:ids)', ids:)
                             .joins(game: :game_day)
                             .where("TO_DATE(game_days.date, 'YYYY-MM-DD') = ?", @date)
                             .includes(game: [:home_team, :guest_team, { game_day: %i[league arena] }])
    scope = scope.where.not(game_id: @target_game.id) if @target_game&.id
    scope.to_a
  end

  def entry_for(assignment, role)
    game = assignment.game
    unless details_visible?(assignment)
      return { role:, status: assignment.status, restricted: true }
    end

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

  def details_visible?(assignment)
    return true if assignment.status == 'published'
    return true if @detail_go_ids.nil?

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
