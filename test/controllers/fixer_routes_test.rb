require 'test_helper'

# Die beiden Reparatur-Endpunkte unter admin/fixer aendern Daten. Sie waren per
# GET erreichbar, und CSRF-Schutz greift bei GET nicht. Die Lizenzreparatur
# hing ausserdem an einer festen Liste von Benutzernamen statt an einer Rolle.
class FixerRoutesTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting)
    @game_operation = create(:game_operation)
    @club = create(:club, game_operation: @game_operation)
    @league = create(:league, :current_season, game_operation: @game_operation)
    @team = create(:team, league: @league, club: @club)
    @player = create(:player,
                     clubs: [{ 'club_id' => @club.id, 'home_club' => true,
                               'created_at' => 1.day.ago.iso8601 }],
                     with_licenses: [{ team: @team }, { team: @team }])
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end

  def fix_path(player = @player)
    "/api/v2/admin/fixer/players/#{player.id}/fix_double_license"
  end

  test 'beide Reparaturpfade sind per GET nicht mehr routbar' do
    game = create(:game)
    assert_raises(ActionController::RoutingError) { get fix_path }
    assert_raises(ActionController::RoutingError) { get "/api/v2/admin/fixer/games/#{game.id}/reopen" }
  end

  test 'Admin repariert doppelte Lizenzen per POST' do
    login_as(create(:user, :admin))
    post fix_path, as: :json

    assert_response :success
    assert_equal 1, @player.reload.licenses.size
  end

  # Die Reparatur behaelt je Mannschaft den ersten Eintrag und verwirft spaetere,
  # ohne auf Status oder Historie zu schauen. Deshalb nur Admins, auch nicht die
  # zustaendige SBK.
  test 'SBK darf nicht reparieren, auch nicht die zustaendige' do
    login_as(create(:user, :sbk_scoped, game_operation_id: create(:game_operation).id))
    post fix_path, as: :json
    assert_response :forbidden

    login_as(create(:user, :sbk_scoped, game_operation_id: @game_operation.id))
    post fix_path, as: :json
    assert_response :forbidden
    assert_equal 2, @player.reload.licenses.size
  end

  # Der Benutzername allein berechtigt nicht mehr: ein Konto ohne Rolle, das so
  # heisst wie eines der frueher fest eingetragenen, wird abgewiesen.
  test 'Konto ohne Rolle wird abgewiesen, auch unter einem frueher freigeschalteten Namen' do
    login_as(create(:user, user_name: 'mguenther'))
    post fix_path, as: :json

    assert_response :forbidden
    assert_equal 2, @player.reload.licenses.size
  end

  test 'ohne Anmeldung 401' do
    post fix_path, as: :json
    assert_response :unauthorized
  end

  test 'Admin oeffnet einen abgeschlossenen Spielbericht per POST' do
    game = create(:game, game_day: create(:game_day, league: @league), game_status: 'match_record_closed')
    login_as(create(:user, :admin))
    post "/api/v2/admin/fixer/games/#{game.id}/reopen", as: :json

    assert_response :success
    assert_equal 'aftergame', game.reload.game_status
  end

  test 'Konto ohne Rolle darf keinen Spielbericht oeffnen' do
    game = create(:game, game_day: create(:game_day, league: @league), game_status: 'match_record_closed')
    login_as(create(:user))
    post "/api/v2/admin/fixer/games/#{game.id}/reopen", as: :json

    assert_response :forbidden
    assert_equal 'match_record_closed', game.reload.game_status
  end
end
