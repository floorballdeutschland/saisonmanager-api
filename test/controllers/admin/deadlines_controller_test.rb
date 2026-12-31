require 'test_helper'

# Admin-Maske „Fristen" (api#1062).
module Admin
  class DeadlinesControllerTest < ActionDispatch::IntegrationTest
    setup do
      @setting = create(:setting, deadlines: {})
      @admin = create(:user, :admin)
      @vm = create(:user, permissions: [{ 'user_group_id' => 4, 'game_operation_id' => 0, 'club_id' => 1 }])
    end

    test 'jeder Angemeldete liest die Werte' do
      login(@vm)
      get '/api/v2/admin/settings/deadlines'
      assert_response :success
      keys = response.parsed_body['deadlines'].pluck('key')
      assert_includes keys, 'transfer_period_end'
      assert_includes keys, 'gf_role_correction_days'
    end

    test 'nur der Admin ändert' do
      login(@vm)
      put '/api/v2/admin/settings/deadlines', params: { deadlines: { gf_role_swap_end: '03-01' } }, as: :json
      assert_response :forbidden
    end

    test 'Admin ändert, Vorgabewert und leer setzen zurück' do
      login(@admin)
      put '/api/v2/admin/settings/deadlines',
          params: { deadlines: { gf_role_swap_end: '03-01', transfer_lock_weeks: 6 } }, as: :json
      assert_response :success
      assert_equal({ 'gf_role_swap_end' => '03-01', 'transfer_lock_weeks' => 6 }, @setting.reload.deadlines)

      put '/api/v2/admin/settings/deadlines',
          params: { deadlines: { gf_role_swap_end: '', transfer_lock_weeks: 4 } }, as: :json
      assert_response :success
      assert_equal({}, @setting.reload.deadlines)
    end

    test 'ungültiger Wert wird abgewiesen und nichts gespeichert' do
      login(@admin)
      put '/api/v2/admin/settings/deadlines', params: { deadlines: { gf_role_swap_end: '02-29' } }, as: :json
      assert_response :unprocessable_entity
      assert_match(/29\.02\./, response.parsed_body['error'])
      assert_equal({}, @setting.reload.deadlines)
    end

    private

    def login(user)
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
      assert_response :success
    end
  end
end
