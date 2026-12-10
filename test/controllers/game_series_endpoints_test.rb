require 'test_helper'

# Entfallende Spiele entschiedener Playoff-Serien (#1010) an den öffentlichen
# Endpunkten: Spielplan, Kalender und „Kommende Spiele“ der Teamseite.
class GameSeriesEndpointsTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting)
    @sa = create(:state_association)
    @go = create(:game_operation, state_association_id: @sa.id)
    @league = create(:league, game_operation: @go, league_modus: 'playoff')
    @club = create(:club)
    @a = create(:team, league: @league, club: @club, name: 'A')
    @b = create(:team, league: @league, club: @club, name: 'B')

    @g1 = series_game('2027-03-01', 1, won: true)
    @g2 = series_game('2027-03-03', 2, won: true)
    @g3 = series_game('2027-03-05', 3)
    login(create(:user, :admin))
  end

  def series_game(date, number, won: false)
    game_day = create(:game_day, league: @league, number:, date:)
    events = won ? [{ 'row' => 1, 'period' => 1, 'home_goals' => 2, 'guest_goals' => 0 }] : []
    create(:game, game_day:, home_team: @a, guest_team: @b, start_time: '19:00',
                  series_title: 'Finale', series_number: nil,
                  started: won, ended: won, events:)
  end

  test 'der Spielplan kennzeichnet das entfallende Spiel' do
    get "/api/v2/leagues/#{@league.id}/schedule"

    assert_response :success
    entries = JSON.parse(response.body).index_by { |e| e['game_id'] }
    assert entries[@g3.id]['series_game_obsolete']
    assert_equal [2, 0], entries[@g3.id]['series_wins']
    assert_equal false, entries[@g1.id]['series_game_obsolete']
  end

  test 'der Spieltag-Spielplan zählt die Spiele der anderen Spieltage mit' do
    get "/api/v2/leagues/#{@league.id}/game_days/3/schedule"

    assert_response :success
    entry = JSON.parse(response.body).find { |e| e['game_id'] == @g3.id }
    assert entry['series_game_obsolete']
  end

  test 'im Liga-Kalender ist das entfallende Spiel abgesagt' do
    get "/api/v2/calendar/leagues/#{@league.id}.ics"

    assert_response :success
    events = response.body.split('BEGIN:VEVENT').drop(1)
    obsolete = events.find { |e| e.include?("sm_game_#{@g3.id}") }
    played = events.find { |e| e.include?("sm_game_#{@g1.id}") }
    assert_includes obsolete, 'STATUS:CANCELLED'
    assert_includes obsolete, 'SUMMARY:Entfällt (Serie entschieden)'
    assert_not_includes played, 'STATUS:CANCELLED'
  end

  test 'auch im Kalender des einzelnen Spiels ist es abgesagt' do
    get "/api/v2/calendar/games/#{@g3.id}.ics"

    assert_response :success
    assert_includes response.body, 'STATUS:CANCELLED'
  end

  test 'die Teamseite nennt das entfallende Spiel nicht unter den kommenden' do
    other = create(:game, game_day: create(:game_day, league: @league, number: 4, date: '2027-03-10'),
                          home_team: @a, guest_team: create(:team, league: @league, club: @club),
                          start_time: '19:00')

    get "/api/v2/teams/#{@a.id}/stats"

    assert_response :success
    ids = JSON.parse(response.body)['upcoming_games'].map { |g| g['game_id'] }
    assert_not_includes ids, @g3.id
    assert_includes ids, other.id
  end

  private

  def login(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
    assert_response :success
  end
end
