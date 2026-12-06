require 'test_helper'

# LeaguesController: Anmeldung ist der Standard, öffentlich ist nur, was in
# PUBLIC_ACTIONS (bzw. KEYLESS_ACTIONS) steht.
#
# Bis 12/2026 galt das umgekehrt: Nur eine Ausnahmeliste verlangte eine
# Anmeldung, alle übrigen Actions passierten schon mit einer anonymen
# Website-Sitzung oder einem API-Schlüssel. Verwaltungsaktionen ohne eigene
# Anmeldeprüfung liefen dann bis in `current_user.…` und endeten mit 500.
class LeaguesLoginRequiredTest < ActionDispatch::IntegrationTest
  API_KEY = 'test-key-for-smoke-tests'.freeze # test/fixtures/api_keys.yml

  setup do
    create(:setting)
    @go = create(:game_operation)
    @league = create(:league, game_operation: @go)
    @club = create(:club)
    @team = create(:team, league: @league, club: @club)
    Rails.cache.clear
  end

  # ── Verwaltungsaktionen ohne Anmeldung ────────────────────────────────────

  def admin_requests
    {
      'import_teams' => -> { post "/api/v2/admin/leagues/#{@league.id}/import_teams", params: { team_ids: [@team.id] } },
      'add_existing_teams' => lambda {
        post "/api/v2/admin/leagues/#{@league.id}/add_existing_teams", params: { team_ids: [@team.id] }
      },
      'remove_existing_team' => -> { delete "/api/v2/admin/leagues/#{@league.id}/existing_teams/#{@team.id}" }
    }
  end

  test 'Verwaltungsaktionen antworten ohne jede Sitzung mit 401' do
    admin_requests.each do |name, request|
      request.call
      assert_response :unauthorized, name
    end
  end

  test 'Verwaltungsaktionen antworten mit anonymer Website-Sitzung mit 401 statt 500' do
    post '/api/v2/public_session'
    assert_response :success

    admin_requests.each do |name, request|
      request.call
      assert_response :unauthorized, name
    end
  end

  test 'ein API-Schlüssel allein öffnet keine Verwaltungsaktion' do
    post "/api/v2/admin/leagues/#{@league.id}/add_existing_teams",
         params: { team_ids: [@team.id] }, headers: { 'X-Api-Key' => API_KEY }

    assert_response :unauthorized
  end

  # ── Öffentliche Actions bleiben öffentlich ────────────────────────────────

  PUBLIC_PATHS = %w[schedule table grouped_table scorer meta game_days/current/schedule
                    game_days/1/schedule].freeze

  test 'öffentliche Liga-Endpunkte funktionieren mit anonymer Website-Sitzung' do
    post '/api/v2/public_session'

    PUBLIC_PATHS.each do |path|
      get "/api/v2/leagues/#{@league.id}/#{path}.json"
      assert_includes [200, 404], response.status, path
      refute_equal 401, response.status, path
    end
    get "/api/v2/leagues/#{@league.id}.json"
    assert_response :success
    get '/api/v2/user/leagues/penalties.json'
    assert_response :success
    get '/api/v2/user/leagues/penalty_codes.json'
    assert_response :success
  end

  test 'öffentliche Liga-Endpunkte funktionieren mit API-Schlüssel' do
    %w[schedule table scorer meta].each do |path|
      get "/api/v2/leagues/#{@league.id}/#{path}.json", headers: { 'X-Api-Key' => API_KEY }
      assert_response :success, path
    end
  end

  test 'öffentliche Liga-Endpunkte verlangen weiter eine Sitzung oder einen Schlüssel' do
    get "/api/v2/leagues/#{@league.id}/schedule.json"

    assert_response :unauthorized
    assert_equal 'public_session_required', JSON.parse(response.body)['code']
  end

  test 'Liga-Kalender bleibt ohne Schlüssel abrufbar' do
    get "/api/v2/calendar/leagues/#{@league.id}"

    assert_response :success
  end

  # ── Schutz gegen künftiges Vergessen ──────────────────────────────────────

  # Jede geroutete Action ist entweder ausdrücklich öffentlich oder verlangt
  # die Anmeldung. Geprüft am echten Request mit API-Schlüssel: Eine neue
  # Action, die nicht in PUBLIC_ACTIONS steht, muss an `authenticate_user`
  # scheitern, bevor sie überhaupt läuft.
  test 'jede geroutete leagues-Action ist öffentlich gelistet oder verlangt eine Anmeldung' do
    public_actions = (LeaguesController::PUBLIC_ACTIONS + LeaguesController::KEYLESS_ACTIONS).map(&:to_s)
    routes = Rails.application.routes.routes.select do |r|
      r.defaults[:controller] == 'leagues' && LeaguesController.action_methods.include?(r.defaults[:action])
    end
    assert_operator routes.map { |r| r.defaults[:action] }.uniq.size, :>, 20, 'Routen nicht gefunden'

    # Öffentliche Actions sind oben einzeln geprüft; ein Request darauf
    # liefe hier in die Action selbst (z. B. HTML-Wurzelrouten ohne Vorlage).
    (public_actions - LeaguesController.action_methods.to_a).each do |action|
      flunk "PUBLIC_ACTIONS nennt #{action}, die Action gibt es nicht"
    end

    routes.reject { |r| public_actions.include?(r.defaults[:action]) }.each do |route|
      action = route.defaults[:action]
      path = route.path.spec.to_s.sub('(.:format)', '').gsub(/:\w+/, @league.id.to_s)
      process route.verb.downcase.to_sym, path, headers: { 'X-Api-Key' => API_KEY }

      assert_equal 401, response.status, "#{action} (#{path}) ist nicht in PUBLIC_ACTIONS, verlangt aber keine Anmeldung"
      assert_equal 'Not authenticated', response.parsed_body['message'], "#{action} (#{path})"
    end
  end
end
