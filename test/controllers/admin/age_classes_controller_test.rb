require 'test_helper'

# Admin-Maske Altersklassen (#1064): lesen Admin/SBK, ändern nur Admin;
# Startsaison überträgt die Grenzen in die Ligen; Prüflauf zeigt Abweichungen.
class AdminAgeClassesControllerTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting, current_season_id: '18')
    AgeClass.seed_defaults!
    @go = create(:game_operation)
    @admin = create(:user, :admin)
    @sbk = create(:user, :sbk_scoped, game_operation_id: @go.id)
  end

  def login(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end

  test 'SBK liest, ändert aber nicht' do
    login(@sbk)
    get '/api/v2/admin/age_classes'
    assert_response :success
    u19 = response.parsed_body['age_classes'].find { |a| a['key'] == 'U19' }
    assert_equal 'geboren ab 01.01.2007', u19['seasons'].first['text']

    put '/api/v2/admin/age_classes', params: { age_classes: [{ key: 'U19', years: 17 }] }, as: :json
    assert_response :forbidden
  end

  test 'Admin ändert, Startsaison überträgt in die Ligen, Ausnahmen bleiben' do
    league = create(:league, game_operation: @go, season_id: '18', age_group: 'U19 Junioren',
                             deadline: Date.new(2006, 9, 1), before_deadline: false)
    special = create(:league, game_operation: @go, season_id: '18', age_group: 'U19 Junioren',
                              deadline: Date.new(2006, 7, 1), age_limit_override: true,
                              age_limit_override_reason: 'Sonderregel')
    login(@admin)

    get '/api/v2/admin/age_classes/check', params: { season_id: '18' }
    assert_response :success
    ids = response.parsed_body['leagues'].map { |l| l['league_id'] }
    assert_equal [league.id, special.id].sort, ids.sort
    assert_equal Date.new(2006, 9, 1), league.reload.deadline, 'Prüflauf ändert nichts'

    put '/api/v2/admin/age_classes', params: { age_classes: [{ key: 'U19', kind: 'born_from', years: 18,
                                                               reference_day: '01-01' }],
                                               from_season: '18' }, as: :json
    assert_response :success
    assert_equal 1, response.parsed_body['updated_leagues']
    assert_equal Date.new(2007, 1, 1), league.reload.deadline
    assert_equal Date.new(2006, 7, 1), special.reload.deadline
    assert_equal '18', Setting.age_classes_from_season

    put '/api/v2/admin/age_classes', params: { age_classes: [{ key: 'U19', reference_day: '31.12.' }] }, as: :json
    assert_response :unprocessable_entity
  end
end
