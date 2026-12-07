require 'test_helper'

# Öffentliche Spielerstatistik: Tore und Vorlagen aus Ligen ohne Scorerliste
# (U13 und jünger) erscheinen wieder, sobald der Spieler aus U13 heraus ist
# (Jahrgang wird im laufenden Jahr 14) -- aber nur aus abgeschlossenen Saisons.
class PlayersStatsScorerAgeTest < ActionDispatch::IntegrationTest
  GOALS = [
    { 'period' => 1, 'home_goals' => 1, 'guest_goals' => 0, 'home_number' => 7, 'row' => 1 },
    { 'period' => 1, 'home_goals' => 2, 'guest_goals' => 0, 'home_number' => 7, 'row' => 2 }
  ].freeze

  setup do
    create(:setting)
    @game_operation = create(:game_operation)
    @club = create(:club)
    @player = create(:player, clubs: [{ 'club_id' => @club.id, 'home_club' => true, 'created_at' => 1.day.ago.iso8601 }])
  end

  test 'zeigt Tore aus Vorsaison-Jugendliga ab Jahrgang 14' do
    travel_to Time.utc(2026, 6, 15, 12) do
      assert_equal [2, 2], hidden_league_goals(Date.new(2012, 12, 31))
    end
  end

  test 'verbirgt Tore aus Vorsaison-Jugendliga bei Jahrgang 13' do
    travel_to Time.utc(2026, 6, 15, 12) do
      assert_equal [nil, 0], hidden_league_goals(Date.new(2013, 1, 1))
    end
  end

  test 'verbirgt Tore aus Jugendliga ohne Geburtsdatum' do
    assert_equal [nil, 0], hidden_league_goals(nil)
  end

  # Laufende Saison bleibt verborgen, auch für Ältere (etwa Overage-Spielerinnen),
  # sonst würde ein Teil der aktuellen U13-Scorerliste öffentlich.
  test 'verbirgt Tore aus Jugendliga der laufenden Saison auch bei Erwachsenen' do
    assert_equal [nil, 0], hidden_league_goals(Date.new(1990, 1, 1), season_trait: :current_season)
  end

  # Silvester 23:30 UTC ist in Deutschland schon Neujahr: Jahrgang 2013 wird 14.
  test 'bestimmt den Jahrgangswechsel in deutscher Zeit' do
    travel_to Time.utc(2026, 12, 31, 23, 30) do
      assert_equal [2, 2], hidden_league_goals(Date.new(2013, 6, 1))
    end
  end

  # Der Jahrgang wird nach dem Cache geprüft: Der Wechsel wirkt sofort und
  # nicht erst, wenn der Wochen-Cache der Vorsaison abläuft.
  test 'prüft den Jahrgang am Cache vorbei' do
    with_real_cache do
      assert_equal [nil, 0], hidden_league_goals(Date.new(Date.current.year - 10, 6, 1))
      @player.update_columns(birthdate: Date.new(1990, 1, 1))
      get "/api/v2/players/#{@player.id}/stats", headers: { 'X-Api-Key' => 'test-key-for-smoke-tests' }
      assert_equal 2, JSON.parse(response.body)['totals']['scorer_points']
    end
  end

  private

  # Ein beendetes Spiel mit zwei Toren des Spielers in einer Liga ohne
  # Scorerliste; liefert [Tore dieser Liga, Scorerpunkte gesamt].
  def hidden_league_goals(birthdate, season_trait: :previous_season)
    league = create(:league, season_trait, game_operation: @game_operation, enable_scorer: false)
    team = create(:team, league:, club: @club)
    game_day = GameDay.create!(league:, arena: create(:arena), club: @club, number: 1, date: '2025-01-01')
    Game.create!(
      game_day:, home_team: team, guest_team: create(:team, league:, club: @club),
      started: true, ended: true, forfait: 0, overtime: false, legacy: false,
      events: GOALS,
      players: { 'home' => [{ 'trikot_number' => 7, 'player_id' => @player.id }], 'guest' => [] }
    )
    @player.update_columns(birthdate:)

    get "/api/v2/players/#{@player.id}/stats", headers: { 'X-Api-Key' => 'test-key-for-smoke-tests' }
    assert_response :success
    body = JSON.parse(response.body)
    entry = body['seasons'].flat_map { |s| s['leagues'] }.find { |l| l['league_id'] == league.id }
    [entry['goals'], body['totals']['scorer_points']]
  end
end
