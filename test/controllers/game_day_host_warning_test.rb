require 'test_helper'

# #921: Hinweis, wenn der Ausrichter eines Spieltags nicht (mehr) zu den
# Mannschaften passt. Anlass war ein Spieltausch, bei dem die Teams im Spiel
# getauscht wurden, der Ausrichter im Spieltag aber nicht.
class GameDayHostWarningTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting)
    @go = create(:game_operation, state_association_id: create(:state_association).id)
    @league = create(:league, game_operation: @go)
    @club_a = create(:club, name: 'Verein A')
    @club_b = create(:club, name: 'Verein B')
    @club_c = create(:club, name: 'Verein C')
    @team_a = create(:team, league: @league, club: @club_a)
    @team_b = create(:team, league: @league, club: @club_b)
    @team_c = create(:team, league: @league, club: @club_c)
    @game_day = GameDay.create!(league: @league, club: @club_a, number: 1, date: '2026-11-01')
    @game = new_game(@game_day, @team_a, @team_b)
  end

  # --- Regel im Modell ---------------------------------------------------

  test 'ein Spiel: Ausrichter stellt die Heimmannschaft' do
    assert_equal true, @game_day.host_matches_teams?
  end

  test 'ein Spiel: Ausrichter ist nur Gast' do
    @game.update!(home_team: @team_b, guest_team: @team_a)

    assert_equal false, @game_day.host_matches_teams?
    assert_match(/Verein A stellt an Spieltag 1 nicht die Heimmannschaft/, @game_day.host_mismatch_warning)
  end

  test 'Spielgemeinschaft zählt über jeden beteiligten Verein' do
    sg = create(:team, league: @league, club: @club_c, syndicate: true, syndicate_clubs: [@club_a.id])
    @game.update!(home_team: sg, guest_team: @team_b)

    assert_equal true, @game_day.host_matches_teams?
  end

  test 'mehrere Spiele: Teilnahme als Gast genügt' do
    @game.update!(home_team: @team_b, guest_team: @team_c)
    new_game(@game_day, @team_c, @team_a)

    assert_equal true, @game_day.host_matches_teams?
  end

  test 'mehrere Spiele: Ausrichter spielt nicht mit' do
    @game.update!(home_team: @team_b, guest_team: @team_c)
    new_game(@game_day, @team_c, @team_b)

    assert_equal false, @game_day.host_matches_teams?
    assert_match(/spielt an Spieltag 1 in keinem Spiel mit/, @game_day.host_mismatch_warning)
  end

  test 'keine Aussage: Meisterschaft, ohne Ausrichter, ohne Heimmannschaft' do
    @game.update!(home_team: @team_b, guest_team: @team_c)

    @league.update_columns(league_modus: 'champ')
    assert_nil @game_day.reload.host_matches_teams?

    @league.update_columns(league_modus: 'league')
    @game_day.update_columns(club_id: nil)
    assert_nil @game_day.reload.host_matches_teams?

    @game_day.update_columns(club_id: @club_a.id)
    @game.update_columns(home_team_id: nil)
    assert_nil @game_day.reload.host_matches_teams?
  end

  # --- Spiel speichern -----------------------------------------------------

  test 'Heimrechttausch im Spiel meldet den Ausrichter' do
    login_admin

    patch "/api/v2/games/#{@game.id}", params: { game: { home_team_id: @team_b.id, guest_team_id: @team_a.id } }

    assert_response :success
    body = JSON.parse(response.body)
    assert body['success']
    assert_equal 1, body['warnings'].size
    assert_match(/Verein A/, body['warnings'].first)
    # Gespeichert wird trotzdem.
    assert_equal @team_b.id, @game.reload.home_team_id
  end

  test 'gewollter externer Ausrichter meldet sich nicht bei jedem Speichern' do
    @game_day.update_columns(club_id: @club_c.id)
    login_admin

    patch "/api/v2/games/#{@game.id}", params: { game: { start_time: '15:00' } }
    assert_equal [], JSON.parse(response.body)['warnings']

    patch "/api/v2/games/#{@game.id}", params: { game: { home_team_id: @team_b.id, guest_team_id: @team_a.id } }
    assert_equal [], JSON.parse(response.body)['warnings']
  end

  test 'Tausch zurück zum Ausrichter meldet nichts' do
    @game.update!(home_team: @team_b, guest_team: @team_a)
    login_admin

    patch "/api/v2/games/#{@game.id}", params: { game: { home_team_id: @team_a.id, guest_team_id: @team_b.id } }

    assert_equal [], JSON.parse(response.body)['warnings']
  end

  test 'Meisterschaft meldet auch beim Tausch nichts' do
    @league.update_columns(league_modus: 'champ')
    login_admin

    patch "/api/v2/games/#{@game.id}", params: { game: { home_team_id: @team_b.id, guest_team_id: @team_a.id } }

    assert_equal [], JSON.parse(response.body)['warnings']
  end

  test 'neues Spiel an einem leeren Spieltag meldet nichts' do
    leer = GameDay.create!(league: @league, club: @club_c, number: 2, date: '2026-11-08')
    login_admin

    post '/api/v2/games', params: { game: { game_day_id: leer.id, home_team_id: @team_a.id,
                                            guest_team_id: @team_b.id, forfait: 0 } }

    assert_response :created
    assert_equal [], JSON.parse(response.body)['warnings']
  end

  # --- Spieltag speichern --------------------------------------------------

  test 'neuer Ausrichter ohne Heimmannschaft wird gemeldet, aber gespeichert' do
    login_admin

    patch "/api/v2/game_days/#{@game_day.id}", params: { game_day: { club_id: @club_c.id } }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal 1, body['warnings'].size
    assert_match(/Verein C/, body['warnings'].first)
    assert_equal @club_c.id, @game_day.reload.club_id
  end

  test 'passender neuer Ausrichter und unveränderter Ausrichter melden nichts' do
    @game.update!(home_team: @team_b, guest_team: @team_a)
    login_admin

    patch "/api/v2/game_days/#{@game_day.id}", params: { game_day: { number: 3 } }
    assert_equal [], JSON.parse(response.body)['warnings']

    patch "/api/v2/game_days/#{@game_day.id}", params: { game_day: { club_id: @club_b.id } }
    assert_equal [], JSON.parse(response.body)['warnings']
  end

  # --- Mannschaft gegen sich selbst ---------------------------------------

  test 'ein Spiel einer Mannschaft gegen sich selbst wird abgelehnt' do
    login_admin

    patch "/api/v2/games/#{@game.id}", params: { game: { guest_team_id: @team_a.id } }

    assert_response :bad_request
    assert_equal @team_b.id, @game.reload.guest_team_id
  end

  test 'ein bestehender Altfall bleibt für andere Felder speicherbar' do
    @game.update_columns(guest_team_id: @team_a.id)

    @game.reload.start_time = '16:00'
    assert @game.save, @game.errors.full_messages.join(', ')
  end

  private

  def new_game(game_day, home, guest)
    Game.create!(game_day:, home_team: home, guest_team: guest, forfait: 0, overtime: false,
                 legacy: false, events: [], players: { 'home' => [], 'guest' => [] })
  end

  def login_admin
    user = create(:user, :admin)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
    assert_response :success
  end
end
