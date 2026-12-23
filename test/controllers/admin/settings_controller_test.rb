require 'test_helper'

module Admin
  class SettingsControllerTest < ActionDispatch::IntegrationTest
    setup do
      @setting = create(:setting, current_season_id: '17')
      @admin = create_user(user_group_id: 1, game_operation_id: 0)
      @vm    = create_user(user_group_id: 4, game_operation_id: 0)
    end

    test 'Admin erstellt Saison mit gültigem Namen → 201 mit min_league_id und min_team_id' do
      login(@admin)
      post '/api/v2/admin/settings/seasons', params: { name: 'Saison 2026/27' }
      assert_response :created
      body = JSON.parse(response.body)
      assert_equal 'Saison 2026/27', body['name']
      assert body.key?('id')
      assert body.key?('min_league_id')
      assert body.key?('min_team_id')
      assert_equal false, body['current']
    end

    test 'Leerer Name → 422' do
      login(@admin)
      post '/api/v2/admin/settings/seasons', params: { name: '' }
      assert_response :unprocessable_entity
    end

    test 'VM versucht Saison anzulegen → 403' do
      login(@vm)
      post '/api/v2/admin/settings/seasons', params: { name: 'Saison 2026/27' }
      assert_response :forbidden
    end

    test 'Admin aktiviert existierende Saison → 200 mit neuer current_season_id' do
      login(@admin)
      patch '/api/v2/admin/settings/current_season', params: { season_id: 18 }
      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal 18, body['current_season_id']
    end

    # Freigaben gelten bis zum Saisonwechsel (api#1062): Der Wechsel nach vorn
    # beendet die der verlassenen Saison, die Vorschau nennt ihre Zahl.
    test 'Saisonwechsel beendet Freigaben der alten Saison, Vorschau zählt sie' do
      go = create(:game_operation, state_association_id: create(:state_association).id)
      ende = Setting.berlin_zone.local(2025, 7, 31).end_of_day
      player = create(:player, clubs: [
        { 'club_id' => create(:club, game_operation: go).id, 'home_club' => true },
        { 'club_id' => create(:club, game_operation: go).id, 'home_club' => false,
          'valid_until' => ende, Player::RELEASE_SEASON_KEY => 17, Player::RELEASE_FORMAL_END_KEY => ende }
      ])
      login(@admin)

      get '/api/v2/admin/settings/season_switch_preview', params: { season_id: 18 }
      assert_response :ok
      assert_equal({ 'forward' => true, 'closing_releases' => 1, 'expiring_release_requests' => 0,
                     'closing_gf_requests' => 0, 'withdrawing_release_licenses' => 0 }, JSON.parse(response.body))

      get '/api/v2/admin/settings/season_switch_preview', params: { season_id: 17 }
      assert_equal({ 'forward' => false, 'closing_releases' => 0, 'expiring_release_requests' => 0,
                     'closing_gf_requests' => 0, 'withdrawing_release_licenses' => 0 }, JSON.parse(response.body))

      patch '/api/v2/admin/settings/current_season', params: { season_id: 18 }
      assert_response :ok
      assert_equal 1, JSON.parse(response.body)['closed_releases']
      entry = player.reload.clubs.last
      assert_in_delta Time.current.to_i, Time.zone.parse(entry['valid_until'].to_s).to_i, 5
      assert_not Player.membership_running?(entry)
    end

    # Festlegung 23.12.2026: Was beim Wechsel offen ist, gehört zur alten Saison
    # und endet. Maßgeblich ist die beim Antrag laufende Saison, nicht der
    # Kalendertag: Der Wechsel kommt von Hand mal vor, mal nach dem 31.07.
    test 'Saisonwechsel schließt offene Freigabeanträge der alten Saison' do
      go = create(:game_operation, state_association_id: create(:state_association).id)
      home = create(:club, game_operation: go)
      target = create(:club, game_operation: go)
      antrag = lambda do |am, season_id, request_type = 'release'|
        player = create(:player, clubs: [{ 'club_id' => home.id, 'home_club' => true }])
        TransferRequest.create!(player_id: player.id, requesting_club_id: target.id, former_club_id: home.id,
                                status: 'pending_lv', request_type:, created_by: @admin.id,
                                created_at: am, season_id:)
      end
      # Im August vor dem (späten) Wechsel beantragt: alte Saison.
      alt = antrag.call(Setting.berlin_zone.local(2025, 8, 5, 12), 17)
      # Nach einem frühen Wechsel im Juli beantragt: neue Saison.
      neu = antrag.call(Setting.berlin_zone.local(2025, 7, 20, 12), 18)
      transfer = antrag.call(Setting.berlin_zone.local(2025, 6, 1, 12), 17, 'transfer')
      login(@admin)

      get '/api/v2/admin/settings/season_switch_preview', params: { season_id: 18 }
      assert_equal 1, JSON.parse(response.body)['expiring_release_requests']

      patch '/api/v2/admin/settings/current_season', params: { season_id: 18 }
      assert_response :ok
      assert_equal 1, JSON.parse(response.body)['expired_release_requests']
      assert_equal 'expired', alt.reload.status
      assert_equal 'pending_lv', neu.reload.status
      assert_equal 'pending_lv', transfer.reload.status, 'Transferanträge bleiben'
    end

    test 'VM bekommt keine Saisonwechsel-Vorschau → 403' do
      login(@vm)
      get '/api/v2/admin/settings/season_switch_preview', params: { season_id: 18 }
      assert_response :forbidden
    end

    test 'Admin aktiviert nicht-existierende Saison → 422' do
      login(@admin)
      patch '/api/v2/admin/settings/current_season', params: { season_id: 9999 }
      assert_response :unprocessable_entity
    end

    private

    def create_user(user_group_id:, game_operation_id:)
      User.create!(
        user_name: "settingsuser_#{SecureRandom.hex(4)}",
        password: 'password123',
        password_confirmation: 'password123',
        permissions: [{ 'user_group_id' => user_group_id, 'game_operation_id' => game_operation_id }],
        teams: []
      )
    end

    def login(user)
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
      assert_response :success
    end
  end
end
