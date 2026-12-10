require 'test_helper'

# Playoff-Serien, beim Lesen abgeleitet (#1010): Stand, Entscheidung und
# „entfällt“ für die übrigen Spiele einer entschiedenen Serie.
class GameSeriesTest < ActiveSupport::TestCase
  setup do
    @go = create(:game_operation)
    @league = create(:league, game_operation: @go, league_modus: 'playoff')
    @a = create(:team, league: @league, name: 'A')
    @b = create(:team, league: @league, name: 'B')
  end

  # Ein Spiel der Serie A gegen B. `winner`: :home, :guest oder nil (offen).
  def series_game(date, winner = nil, home: @a, guest: @b, title: 'Halbfinale', number: '1', game_day: nil, **attrs)
    game_day ||= create(:game_day, league: @league, number: 1, date:)
    goals = { home: [3, 1], guest: [1, 3] }[winner]
    events = goals ? [{ 'row' => 1, 'period' => 1, 'home_goals' => goals[0], 'guest_goals' => goals[1] }] : []
    create(:game, game_day:, home_team: home, guest_team: guest, start_time: '19:00',
                  series_title: title, series_number: number,
                  started: goals.present?, ended: goals.present?, events:, **attrs)
  end

  def attrs(games, complete: true)
    GameSeries.attributes_by_game_id(games, complete:)
  end

  test 'Best-of-3 mit 2:0 ist entschieden, das dritte Spiel entfällt' do
    g1 = series_game('2027-03-01', :home)
    g2 = series_game('2027-03-03', :guest, home: @b, guest: @a) # Heimrecht wechselt, A gewinnt
    g3 = series_game('2027-03-05')

    result = attrs([g1, g2, g3])

    assert_equal [g1.id, g2.id, g3.id].sort, result.keys.sort
    third = result[g3.id]
    assert_equal 3, third[:series_length]
    assert_equal 3, third[:series_game_index]
    assert_equal [@a.id, @b.id], third[:series_team_ids], 'Teams in der Reihenfolge des ersten Spiels'
    assert_equal [2, 0], third[:series_wins]
    assert third[:series_decided]
    assert_equal @a.id, third[:series_winner_team_id]
    assert third[:series_game_obsolete]
    assert_not result[g1.id][:series_game_obsolete], 'ein gespieltes Spiel entfällt nicht'
  end

  test 'bei 1:1 ist nichts entschieden und nichts entfällt' do
    g1 = series_game('2027-03-01', :home)
    g2 = series_game('2027-03-03', :home, home: @b, guest: @a)
    g3 = series_game('2027-03-05')

    third = attrs([g1, g2, g3])[g3.id]

    assert_equal [1, 1], third[:series_wins]
    assert_not third[:series_decided]
    assert_nil third[:series_winner_team_id]
    assert_not third[:series_game_obsolete]
  end

  test 'Best-of-7: nach 4:0 entfallen drei Spiele' do
    games = Array.new(4) { |i| series_game("2027-03-0#{i + 1}", :home) } +
            Array.new(3) { |i| series_game("2027-03-1#{i + 1}") }

    result = attrs(games)

    assert_equal [4, 0], result[games.last.id][:series_wins]
    assert_equal(3, result.values.count { |a| a[:series_game_obsolete] })
  end

  test 'ein laufendes Spiel zählt nicht mit' do
    g1 = series_game('2027-03-01', :home)
    g2 = series_game('2027-03-03', :home)
    g2.update!(ended: false) # läuft noch, Live-Stand darf nicht durchsickern
    g3 = series_game('2027-03-05')

    third = attrs([g1, g2, g3])[g3.id]

    assert_equal [1, 0], third[:series_wins]
    assert_not third[:series_game_obsolete]
  end

  test 'ein Spiel ohne Sieger zählt nicht' do
    g1 = series_game('2027-03-01', :home)
    g2 = series_game('2027-03-03')
    g2.update!(started: true, ended: true, events: [{ 'row' => 1, 'period' => 1, 'home_goals' => 2, 'guest_goals' => 2 }])
    g3 = series_game('2027-03-05')

    assert_equal [1, 0], attrs([g1, g2, g3])[g3.id][:series_wins]
  end

  test 'ohne Serien-Titel gibt es keine Serie' do
    games = [series_game('2027-03-01', :home, title: nil), series_game('2027-03-03', :home, title: ''),
             series_game('2027-03-05', title: nil)]

    assert_empty attrs(games)
  end

  test 'außerhalb einer Playoff-Liga gibt es keine Serie' do
    @league.update!(league_modus: 'cup')
    games = [series_game('2027-03-01', :home), series_game('2027-03-03', :home), series_game('2027-03-05')]

    assert_empty attrs(games)
  end

  test 'eine gerade Zahl von Spielen ist keine Serie' do
    games = [series_game('2027-03-01', :home), series_game('2027-03-03')]

    assert_empty attrs(games)
  end

  test 'Serien-Nummer trennt parallele Serien' do
    c = create(:team, league: @league, name: 'C')
    d = create(:team, league: @league, name: 'D')
    first = [series_game('2027-03-01', :home), series_game('2027-03-03', :home), series_game('2027-03-05')]
    second = [series_game('2027-03-01', :home, home: c, guest: d, number: '2'),
              series_game('2027-03-03', :guest, home: c, guest: d, number: '2'),
              series_game('2027-03-05', home: c, guest: d, number: '2')]

    result = attrs(first + second)

    assert result[first.last.id][:series_game_obsolete]
    assert_not result[second.last.id][:series_game_obsolete]
    assert_equal [c.id, d.id], result[second.last.id][:series_team_ids]
  end

  test 'ohne complete werden die übrigen Serienspiele nachgeladen' do
    series_game('2027-03-01', :home)
    series_game('2027-03-03', :home)
    g3 = series_game('2027-03-05')

    result = attrs([g3.reload], complete: false)

    assert result[g3.id][:series_game_obsolete]
    assert_equal [2, 0], result[g3.id][:series_wins]
  end

  test 'obsolete_game_ids nennt nur die entfallenden Spiele' do
    g1 = series_game('2027-03-01', :home)
    g2 = series_game('2027-03-03', :home)
    g3 = series_game('2027-03-05')

    assert_equal Set[g3.id], GameSeries.obsolete_game_ids([g1, g2, g3])
  end

  # ── Anbindung ─────────────────────────────────────────────────────────────

  test 'der Spielplan trägt Serienangaben, auch für einen einzelnen Spieltag' do
    day1 = create(:game_day, league: @league, number: 1, date: '2027-03-01')
    day2 = create(:game_day, league: @league, number: 2, date: '2027-03-08')
    series_game(nil, :home, game_day: day1)
    series_game(nil, :home, game_day: day1)
    g3 = series_game(nil, game_day: day2)
    other = create(:game, game_day: day2, home_team: create(:team, league: @league),
                          guest_team: create(:team, league: @league))

    full = @league.schedule.find { |item| item[:game_id] == g3.id }
    assert full[:series_game_obsolete]
    assert_equal [2, 0], full[:series_wins]

    day_items = @league.game_day_schedule(2)
    single = day_items.find { |item| item[:game_id] == g3.id }
    assert single[:series_game_obsolete], 'die Spiele des anderen Spieltags zählen mit'
    assert_not day_items.find { |item| item[:game_id] == other.id }.key?(:series_wins),
               'ein Spiel ohne Serie bekommt keine Serienangaben'
  end

  test 'die Spielseite nennt Serien-Titel, Nummer und Stand' do
    series_game('2027-03-01', :home)
    series_game('2027-03-03', :home)
    g3 = series_game('2027-03-05')

    hash = g3.reload.full_hash

    assert_equal 'Halbfinale', hash[:series_title]
    assert_equal '1', hash[:series_number]
    assert hash[:series_game_obsolete]
    assert_equal [2, 0], hash[:series_wins]
  end

  test 'der Kalendertermin eines entfallenden Spiels ist abgesagt' do
    game = series_game('2027-03-05')

    event = game.ical(series_obsolete: true)

    assert_equal 'CANCELLED', event.status.to_s
    assert event.summary.to_s.start_with?(Game::ICAL_SERIES_OBSOLETE_PREFIX)
    assert_nil game.ical.status, 'ohne Serie bleibt der Termin, wie er war'
  end

  test 'ein Ergebnis leert die Spieltag-Schedules der übrigen Serienspiele' do
    day1 = create(:game_day, league: @league, number: 1, date: '2027-03-01')
    day2 = create(:game_day, league: @league, number: 2, date: '2027-03-08')
    g1 = series_game(nil, game_day: day1)
    series_game(nil, game_day: day1)
    series_game(nil, game_day: day2)

    with_real_cache do
      key = "leagues/#{@league.id}/game_day_schedule/2"
      Rails.cache.write(key, ['alt'])

      g1.update!(started: true, ended: true,
                 events: [{ 'row' => 1, 'period' => 1, 'home_goals' => 1, 'guest_goals' => 0 }])

      assert_nil Rails.cache.read(key)
    end
  end
end
