require 'test_helper'

# „Lizenzen kostenfrei“ (#1005) sehen und setzen nur bundesweite Admins.
# Andere bekommen das Feld nicht zu sehen, und ein mitgeschickter Wert wird
# verworfen, ohne dass das Speichern scheitert.
class LeaguesLicenseFeeExemptTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting) # current_season_id 18
    @go = create(:game_operation)
    @league = create(:league, :current_season, game_operation: @go, name: 'U17 Trophy', league_class_id: nil)
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
    assert_response :success
  end

  def speichern(league_attrs)
    post '/api/v2/admin/leagues',
         params: { id: @league.id, game_operation_id: @go.id,
                   league: { id: @league.id, game_operation_id: @go.id, name: @league.name }.merge(league_attrs) },
         as: :json
  end

  def admin_ligen
    get '/api/v2/admin/leagues'
    assert_response :success
    JSON.parse(response.body).flat_map { |go| go['leagues'] }.find { |l| l['id'] == @league.id }
  end

  test 'der bundesweite Admin setzt das Feld und sieht es in der Ligaliste' do
    login_as create(:user, :admin)

    speichern(license_fee_exempt: true)

    assert_response :success
    assert @league.reload.license_fee_exempt
    assert_not JSON.parse(response.body).key?('license_fee_exempt'), 'auch die Antwort nach dem Speichern verschweigt es'
    assert_equal true, admin_ligen['license_fee_exempt']
  end

  test 'der SBK speichert die Liga, das Feld aber bleibt, und er sieht es nicht' do
    @league.update!(license_fee_exempt: true)
    login_as create(:user, :sbk_global)

    speichern(license_fee_exempt: false, name: 'U17 Trophy 2027')

    assert_response :success
    @league.reload
    assert_equal 'U17 Trophy 2027', @league.name
    assert @league.license_fee_exempt
    assert_not admin_ligen.key?('license_fee_exempt')
  end

  test 'ein Admin eines einzelnen Spielbetriebs darf es nicht setzen' do
    login_as create(:user, permissions: [{ 'user_group_id' => 1, 'game_operation_id' => @go.id }])

    speichern(license_fee_exempt: true)

    assert_response :success
    assert_not @league.reload.license_fee_exempt
    assert_not admin_ligen.key?('license_fee_exempt')
  end

  test 'der SBK legt keine kostenfreie Liga an' do
    login_as create(:user, :sbk_global)

    post '/api/v2/admin/leagues',
         params: { id: 0, game_operation_id: @go.id,
                   league: { game_operation_id: @go.id, name: 'Neue Trophy', table_modus: 'classic',
                             license_fee_exempt: true } },
         as: :json

    assert_response :created
    assert_not League.find_by(name: 'Neue Trophy').license_fee_exempt
  end

  test 'die öffentliche Liga-Antwort enthält das Feld nicht' do
    @league.update!(license_fee_exempt: true)

    get "/api/v2/leagues/#{@league.id}.json", headers: { 'X-Api-Key' => 'test-key-for-smoke-tests' }

    assert_response :success
    assert_not JSON.parse(response.body).key?('license_fee_exempt')
  end

  test 'beim Kopieren wird die Einstellung übernommen' do
    source = create(:league, :previous_season, game_operation: @go, name: 'U17 Trophy', league_class_id: nil,
                                               license_fee_exempt: true)
    login_as create(:user, :admin)

    post "/api/v2/admin/leagues/#{source.id}/copy", as: :json

    assert_response :created
    assert League.find(JSON.parse(response.body)['id']).license_fee_exempt
  end
end
