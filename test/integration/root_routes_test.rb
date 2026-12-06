require 'test_helper'

# Rails beantwortet nur noch api/v2 (und die wenigen ausdrücklich gelisteten
# Pfade wie /calendar). Die früheren Ressourcen-Routen auf Wurzelebene
# spiegelten api/v2 ohne dessen Rollenprüfungen und sind entfernt.
class RootRoutesTest < ActionDispatch::IntegrationTest
  REMOVED = [
    %w[GET /players.json], %w[GET /players/1.json], %w[GET /users], %w[GET /users/1],
    %w[GET /teams.json], %w[GET /arenas], %w[GET /license_fees], %w[GET /license_fees/1],
    %w[GET /leagues.json], %w[GET /leagues/1/schedule.json], %w[GET /games/1.json],
    %w[GET /game_day], %w[GET /game_operations.json], %w[POST /players], %w[DELETE /users/1]
  ].freeze

  REMOVED.each do |verb, path|
    test "#{verb} #{path} ist nicht mehr routbar" do
      assert_raises(ActionController::RoutingError) do
        Rails.application.routes.recognize_path(path, method: verb)
      end
    end
  end

  # Auch über den ganzen Stapel und mit Anmeldung: kein Controller nimmt an.
  test 'GET /players.json erreicht keinen Controller' do
    login(create(:user, :admin))

    assert_raises(ActionController::RoutingError) { get '/players.json' }
  end

  test 'die genutzten Adressen bleiben routbar' do
    {
      '/api/v2/leagues/1.json' => 'leagues#show',
      '/api/v2/games/1.json' => 'games#show',
      '/api/v2/teams/1.json' => 'teams#show',
      '/api/v2/players/1/stats.json' => 'players#stats',
      '/api/v2/game_operations/by_shortname/fd' => 'game_operations#by_shortname',
      '/calendar/teams/1.ics' => 'teams#calendar',
      '/api/v2/calendar/leagues/1' => 'leagues#calendar'
    }.each do |path, target|
      route = Rails.application.routes.recognize_path(path, method: :get)
      assert_equal target, "#{route[:controller]}##{route[:action]}", path
    end
  end

  private

  def login(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
  end
end
