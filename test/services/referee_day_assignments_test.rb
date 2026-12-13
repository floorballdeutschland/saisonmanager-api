require 'test_helper'

# Einstufung der anderen Ansetzungen eines Tages (#1050). Die Tabelle aus dem
# Issue: gleiche Halle ohne Überschneidung → kein Eintrag; gleiche Halle mit
# Überschneidung → Warnung; andere Halle → immer ein Eintrag.
class RefereeDayAssignmentsTest < ActiveSupport::TestCase
  DATE = '2027-01-09'.freeze

  setup do
    @go = GameOperation.create!(name: 'GO', short_name: 'GO')
    @other_go = GameOperation.create!(name: 'GO2', short_name: 'GO2')
    @league = League.create!(game_operation: @go, name: 'Trophy', season_id: '18',
                             table_modus: 'classic', periods: 3, game_duration_minutes: 60)
    @other_league = League.create!(game_operation: @other_go, name: 'Liga', season_id: '18',
                                   table_modus: 'classic', periods: 3, game_duration_minutes: 60)
    @club = Club.create!
    @arena = Arena.create!(name: 'Halle A', city: 'Stadt A')
    @other_arena = Arena.create!(name: 'Halle B', city: 'Stadt B')
    @referee = FactoryBot.create(:referee)
    @target = build_game(arena: @arena, start_time: '14:00') # 14:00–15:00
  end

  def build_game(arena:, start_time:, league: @league, date: DATE)
    gd = GameDay.create!(league: league, arena: arena, club: @club, number: 1, date: date)
    home = Team.create!(league: league, club: @club, name: 'H')
    guest = Team.create!(league: league, club: @club, name: 'G')
    Game.create!(game_day: gd, home_team: home, guest_team: guest, start_time: start_time,
                 forfait: 0, overtime: false, legacy: false, events: [],
                 players: { 'home' => [], 'guest' => [] })
  end

  def assign(game, status: 'tentative', **roles)
    RefereeAssignment.create!(game: game, status: status, **roles)
  end

  def entries(target: @target, detail_go_ids: nil, date: Date.parse(DATE))
    RefereeDayAssignments.new(date: date, referee_ids: [@referee.id], target_game: target,
                              detail_go_ids: detail_go_ids).by_referee[@referee.id] || []
  end

  test 'gleiche Halle ohne Überschneidung ergibt keinen Eintrag' do
    assign(build_game(arena: @arena, start_time: '15:45'), referee1_id: @referee.id)

    assert_empty entries
  end

  test 'direkt anschließendes Spiel in derselben Halle überschneidet sich nicht' do
    assign(build_game(arena: @arena, start_time: '15:00'), referee1_id: @referee.id)

    assert_empty entries
  end

  test 'gleiche Halle mit Überschneidung ist eine Warnung' do
    other = build_game(arena: @arena, start_time: '14:30')
    assign(other, referee2_id: @referee.id)

    entry = entries.sole
    assert_equal 'same_arena_overlap', entry[:kind]
    assert_equal 'referee2', entry[:role]
    assert_equal other.id, entry[:game_id]
    assert_equal '14:30', entry[:start_time]
    assert_equal 'Halle A', entry[:arena]
  end

  test 'andere Halle ohne Überschneidung ist ein Hinweis' do
    assign(build_game(arena: @other_arena, start_time: '18:00'), referee1_id: @referee.id)

    assert_equal 'other_arena', entries.sole[:kind]
  end

  test 'andere Halle mit Überschneidung ist eine deutliche Warnung' do
    assign(build_game(arena: @other_arena, start_time: '13:30'), referee1_id: @referee.id)

    assert_equal 'other_arena_overlap', entries.sole[:kind]
  end

  test 'Spieltag ohne Halle zählt als anderer Ort' do
    assign(build_game(arena: nil, start_time: '18:00'), referee1_id: @referee.id)

    assert_equal 'other_arena', entries.sole[:kind]
  end

  test 'gleiche Halle mit unbekanntem Anpfiff ist ein Hinweis' do
    assign(build_game(arena: @arena, start_time: nil), referee1_id: @referee.id)

    entry = entries.sole
    assert_equal 'unknown_time', entry[:kind]
    assert_nil entry[:start_time]
  end

  test 'Coach-Einsätze zählen mit' do
    assign(build_game(arena: @other_arena, start_time: '18:00'), coach_id: @referee.id)

    assert_equal 'coach', entries.sole[:role]
  end

  test 'das Zielspiel selbst und andere Tage erscheinen nicht' do
    assign(@target, referee1_id: @referee.id)
    assign(build_game(arena: @other_arena, start_time: '14:00', date: '2027-01-10'),
           referee1_id: @referee.id)

    assert_empty entries
  end

  test 'ohne Zielspiel ist jede andere Ansetzung ein Hinweis auf einen anderen Ort' do
    assign(build_game(arena: @arena, start_time: '15:45'), referee1_id: @referee.id)

    assert_equal 'other_arena', entries(target: nil).sole[:kind]
  end

  test 'vorläufige Ansetzung eines fremden Bereichs erscheint ohne Details' do
    assign(build_game(arena: @other_arena, start_time: '13:30', league: @other_league),
           referee1_id: @referee.id)

    entry = entries(detail_go_ids: [@go.id]).sole
    assert_equal({ status: 'tentative', restricted: true }, entry)
  end

  test 'veröffentlichte Ansetzung eines fremden Bereichs erscheint mit Details' do
    assign(build_game(arena: @other_arena, start_time: '13:30', league: @other_league),
           status: 'published', referee1_id: @referee.id)

    entry = entries(detail_go_ids: [@go.id]).sole
    assert_equal false, entry[:restricted]
    assert_equal 'other_arena_overlap', entry[:kind]
  end

  test 'vorläufige Ansetzung im eigenen Bereich erscheint mit Details' do
    assign(build_game(arena: @other_arena, start_time: '18:00'), referee1_id: @referee.id)

    assert_equal 'other_arena', entries(detail_go_ids: [@go.id]).sole[:kind]
  end

  test 'Einträge sind nach Anpfiff sortiert, unbekannter Anpfiff zuletzt' do
    assign(build_game(arena: @other_arena, start_time: nil), referee1_id: @referee.id)
    assign(build_game(arena: @other_arena, start_time: '19:00'), referee1_id: @referee.id)
    assign(build_game(arena: @other_arena, start_time: '10:00'), referee2_id: @referee.id)

    assert_equal(['10:00', '19:00', nil], entries.map { |e| e[:start_time] })
  end

  # Der Coach steht nicht im öffentlichen Spielplan: Sein Einsatz in einem
  # fremden Bereich bleibt auch veröffentlicht ohne Details.
  test 'veröffentlichter Coach-Einsatz eines fremden Bereichs erscheint ohne Details' do
    assign(build_game(arena: @other_arena, start_time: '13:30', league: @other_league),
           status: 'published', coach_id: @referee.id)

    assert_equal({ status: 'published', restricted: true }, entries(detail_go_ids: [@go.id]).sole)
  end

  test 'for_games stuft für mehrere Zielspiele mit einer Abfrage ein' do
    second = build_game(arena: @arena, start_time: '14:30')
    other_day = build_game(arena: @other_arena, start_time: '10:00', date: '2027-01-10')
    elsewhere = build_game(arena: @other_arena, start_time: '18:00')
    [@target, second, other_day, elsewhere].each { |g| assign(g, referee1_id: @referee.id) }
    games = Game.includes(game_day: %i[league arena]).where(id: [@target.id, second.id, other_day.id]).to_a
    people = games.to_h { |g| [g.id, [@referee.id]] }

    result = nil
    queries = count_queries { result = RefereeDayAssignments.for_games(games, people, detail_go_ids: nil) }

    assert_equal(%w[same_arena_overlap other_arena], result[@target.id][@referee.id].map { |e| e[:kind] })
    assert_equal(%w[same_arena_overlap other_arena], result[second.id][@referee.id].map { |e| e[:kind] })
    assert_nil result[other_day.id], 'anderer Tag ohne weitere Ansetzung'
    assert_operator queries, :<=, 6, 'eine Abfrage plus Preloads, nicht eine je Spiel'
  end

  private

  def count_queries(&)
    count = 0
    counter = lambda { |*, payload|
      count += 1 unless payload[:name].in?(%w[SCHEMA TRANSACTION]) || payload[:cached]
    }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record', &)
    count
  end
end
