require 'test_helper'

# Erst-/Zweitlizenz nur an erteilten Lizenzen im Ligenwettbewerb GF-Erwachsene
# (#891, Teil 2) und der Abgleich über den Löschweg (Teil 1).
class PlayersGfRoleRulesTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    create(:setting, current_season_id: '18')
    @go = create(:game_operation)
    @club = create(:club, contact_email: 'verein@example.org')
    @team_a = gf_team(league_class_id: '1fbl')
    @team_b = gf_team(league_class_id: 'rl')
    login_as(create(:user, :admin))
  end

  def gf_team(**league_attrs)
    create(:team, club: @club,
                  league: create(:league, :current_season, game_operation: @go, field_size: 'GF', **league_attrs))
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end

  def license_for(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def set_role(player, team, role)
    post "/api/v2/admin/players/#{player.id}/set_gf_license_role",
         params: { license_id: license_for(player, team)['id'], gf_role: role }, as: :json
  end

  test 'set_gf_license_role: an einem offenen Antrag nicht möglich' do
    player = create(:player, with_licenses: [{ team: @team_a, status: License::REQUESTED }])

    set_role(player, @team_a, 'erstlizenz')

    assert_response :unprocessable_entity
    assert_match(/Nur erteilte Lizenzen/, response.parsed_body['message'])
  end

  test 'set_gf_license_role: an einer gesperrten erteilten Lizenz möglich' do
    player = create(:player, with_licenses: [{ team: @team_a }, { team: @team_b }])
    lic = player.licenses.find { |l| l['team_id'] == @team_a.id }
    lic['history'] << { 'license_status_id' => License::SUSPENDED, 'created_at' => Time.current.iso8601 }
    player.save!

    set_role(player, @team_a, 'erstlizenz')

    assert_response :ok
    assert_equal 'zweitlizenz', license_for(player, @team_b)['gf_role']
  end

  test 'set_gf_license_role: im Pokal nicht möglich' do
    cup = gf_team(league_modus: 'cup', league_class_id: nil)
    player = create(:player, with_licenses: [{ team: cup }])

    set_role(player, cup, 'erstlizenz')

    assert_response :unprocessable_entity
    assert_match(/nicht im Pokal/, response.parsed_body['message'])
  end

  test 'Erteilen mit Rolle im Pokal ergibt 422' do
    cup = gf_team(league_modus: 'cup', league_class_id: nil)
    player = create(:player, with_licenses: [{ team: cup, status: License::REQUESTED, id: 'antrag' }])

    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: 'antrag', license_status_id: License::APPROVED, gf_role: 'erstlizenz' }, as: :json

    assert_response :unprocessable_entity
  end

  test 'Erteilen als Erstlizenz bucht keinen offenen Antrag gegen' do
    team_c = gf_team(league_class_id: 'vl')
    player = create(:player, with_licenses: [
      { team: @team_a, status: License::REQUESTED, id: 'antrag' },
      { team: team_c, status: License::REQUESTED }
    ])

    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: 'antrag', license_status_id: License::APPROVED, gf_role: 'erstlizenz' }, as: :json

    assert_response :ok
    assert_equal 'erstlizenz', license_for(player, @team_a)['gf_role']
    assert_nil license_for(player, team_c)['gf_role']
  end

  test 'Löschen der Erstlizenz macht die Zweitlizenz zur Erstlizenz und benachrichtigt' do
    player = create(:player, with_licenses: [
      { team: @team_a, gf_role: 'erstlizenz' },
      { team: @team_b, gf_role: 'zweitlizenz' }
    ])

    assert_enqueued_email_with GfRoleMailer, :promoted,
                               args: [player, license_for(player, @team_b)['id']] do
      post "/api/v2/admin/players/#{player.id}/handle_license_request",
           params: { license_id: license_for(player, @team_a)['id'], license_status_id: License::DELETED,
                     reason: 'Doppelt angelegt' }, as: :json
    end

    assert_response :ok
    assert_equal 'license_deleted', license_for(player, @team_a)['gf_role_history'].last['source']
    lic_b = license_for(player, @team_b)
    assert_equal 'erstlizenz', lic_b['gf_role']
    assert_equal 'promoted', lic_b['gf_role_history'].last['source']
  end
end
