require 'test_helper'

# Kontingent für FD-Ligen und Schalter des Zweitlizenz-Antrags in der Maske des
# Verbands Floorball Deutschland (#1063).
module Admin
  class NationalGfSettingsTest < ActionDispatch::IntegrationTest
    setup do
      create(:setting, current_season_id: '18')
      Setting.flush_current_cache
      @fd = create(:state_association, gf_quota_limit: 2)
      @go_fd = create(:game_operation, national: true, state_association: @fd)
      @lv = create(:state_association)
      @go_lv = create(:game_operation, state_association: @lv)
      @admin = create(:user, :admin)
      @sbk_fd = create(:user, :sbk_scoped, game_operation_id: 0)
      @sbk_lv = create(:user, :sbk_scoped, game_operation_id: @go_lv.id)
    end

    def login_as(user)
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
      assert_response :success
    end

    def save(association, **attrs)
      put "/api/v2/admin/state_associations/#{association.id}", params: { state_association: { gf_national: true }.merge(attrs) }, as: :json
    end

    test 'die Maske zeigt die wirksamen FD-Werte, nicht die ungenutzten Spalten' do
      login_as(@sbk_fd)
      get "/api/v2/admin/state_associations/#{@fd.id}"
      assert_response :success
      assert_equal [true, false, 6, 6, 2, %w[1fbl 2fbl]],
                   response.parsed_body.values_at('gf_national', 'gf_license_requests_enabled', 'gf_quota_limit',
                                                  'effective_gf_quota_limit', 'gf_quota_top_limit', 'gf_quota_top_classes')
      get "/api/v2/admin/state_associations/#{@lv.id}"
      assert_equal false, response.parsed_body['gf_national']
      assert_not response.parsed_body.key?('gf_license_requests_enabled')
    end

    test 'die SBK FD ändert das Kontingent, es wirkt auf FD-Ligen; den Schalter ändert sie nicht' do
      login_as(@sbk_fd)
      save(@fd, name: 'FD neu', gf_quota_limit: 5, gf_quota_top_classes: %w[1FBL], gf_quota_u19_not_counted: false,
                second_license_deadline: '01-15', gf_license_requests_enabled: true)
      assert_response :success
      assert_equal 5, response.parsed_body['gf_quota_limit']
      league = create(:league, game_operation: @go_fd, league_modus: 'league', league_class_id: '1fbl')
      rules = GfQuota.rules_for(create(:team, league:))
      assert_equal [5, %w[1fbl], false], [rules.limit, rules.top_classes, rules.u19_not_counted]
      assert_not GfLicenseRequest.enabled?
      assert_equal(['FD neu', 2, nil], @fd.reload.then { |a| [a.name, a.gf_quota_limit, a.second_license_deadline] })

      save(@fd, gf_quota_limit: nil)
      assert_nil Setting.current.gf_quota_limit
    end

    test 'den Schalter ändert nur der bundesweite Admin, und nur an diesem Verband' do
      login_as(@admin)
      save(@lv, gf_license_requests_enabled: true)
      assert_not GfLicenseRequest.enabled?
      save(@fd, gf_license_requests_enabled: true)
      assert_response :success
      assert GfLicenseRequest.enabled?
      save(@fd, name: 'ohne Schalter')
      assert GfLicenseRequest.enabled?, 'fehlt der Wert, bleibt es dabei'
      save(@fd, gf_license_requests_enabled: false)
      assert_not GfLicenseRequest.enabled?
    end

    test 'andere ändern weder Schalter noch FD-Kontingent' do
      login_as(@sbk_lv)
      save(@fd, gf_quota_limit: 1)
      assert_response :forbidden
      lv_admin = create(:user, permissions: [{ 'user_group_id' => 1, 'game_operation_id' => @go_lv.id }])
      login_as(lv_admin)
      save(@fd, gf_quota_limit: 1, gf_license_requests_enabled: true)
      assert_equal 6, Setting.current.gf_quota_limit
      assert_not GfLicenseRequest.enabled?
    end

    test 'ungültige Grenze: nichts wird gespeichert' do
      login_as(@admin)
      name = @fd.name
      save(@fd, name: 'X', gf_quota_limit: -1)
      assert_response :unprocessable_entity
      save(@fd, name: '', gf_quota_limit: 4)
      assert_response :unprocessable_entity
      assert_equal [name, 6], [@fd.reload.name, Setting.current.gf_quota_limit]
    end

    test 'der Landesverband behält seine eigenen Werte' do
      login_as(@sbk_lv)
      save(@lv, gf_quota_limit: 6, second_license_deadline: '01-15')
      assert_response :success
      assert_equal([6, '01-15'], @lv.reload.then { |a| [a.gf_quota_limit, a.second_license_deadline] })
      assert_equal 6, GfQuota.rules_for(create(:team, league: create(:league, game_operation: @go_lv))).limit
    end

    test 'eine alte Maske ohne Kennzeichen löscht das FD-Kontingent nicht' do
      login_as(@admin)
      save(@fd, gf_national: nil, name: 'Alt', gf_quota_limit: nil, gf_quota_top_classes: [], gf_license_requests_enabled: true)
      assert_response :success
      assert_equal ['Alt', 6], [@fd.reload.name, Setting.current.gf_quota_limit]
      assert_not GfLicenseRequest.enabled?
    end

    test 'die Maske erfährt, was das Konto ändern darf' do
      regional = create(:user, permissions: [{ 'user_group_id' => 1, 'game_operation_id' => @go_lv.id }])
      { @admin => [true, true], @sbk_fd => [true, false], regional => [false, false] }.each do |user, rights|
        login_as(user)
        get "/api/v2/admin/state_associations/#{@fd.id}"
        assert_equal rights, response.parsed_body.values_at('gf_quota_writable', 'gf_switch_writable')
      end
      get "/api/v2/admin/state_associations/#{@lv.id}"
      assert_not response.parsed_body.key?('gf_quota_writable')
    end

    test 'leerer Haken führt nicht zu einem Serverfehler' do
      login_as(@admin)
      save(@fd, gf_quota_u19_not_counted: '')
      assert_response :success
    end
  end
end
