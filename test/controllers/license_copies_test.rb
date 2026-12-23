require 'test_helper'

# Kopien von Lizenzen in Fortführungen (api#891 Abschnitt 7).
class LicenseCopiesTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting, current_season_id: '18')
    Setting.flush_current_cache
    @go = create(:game_operation)
    @club = create(:club, game_operation: @go)
    @haupt = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'rl')
    @playoff = create(:league, game_operation: @go, league_modus: 'playoff', continuation_type: 'playoff',
                               league_ids_preround: [@haupt.id])
    @relegation = create(:league, game_operation: @go, league_modus: 'league', continuation_type: 'relegation',
                                  league_ids_preround: [@playoff.id])
    @team_h = create(:team, league: @haupt, club: @club, name: 'Nord')
    @team_p = create(:team, league: @playoff, club: @club, name: 'Nord PO', preround_team: @team_h)
    @team_r = create(:team, league: @relegation, club: @club, name: 'Nord Rel', preround_team: @team_p)
    @admin = create(:user, :admin)
    @sbk = create(:user, :sbk_scoped, game_operation_id: @go.id)
    @vm = create(:user, :vm, club_id: @club.id)
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end

  def member(**attrs)
    create(:player, clubs: [{ 'club_id' => @club.id, 'home_club' => true, 'created_at' => 1.year.ago.iso8601 }],
                    **attrs)
  end

  def lic(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def copy_button(league)
    post "/api/v2/admin/leagues/#{league.id}/copy_preround_licenses", as: :json
    assert_response :success
  end

  test 'Kopier-Knopf: gesperrte erteilte Lizenz wird kopiert, mehrstufig auf das Original' do
    player = member(with_licenses: [{ team: @team_h }])
    player.licenses.first['history'] << { 'license_status_id' => License::SUSPENDED,
                                          'created_at' => Time.current.iso8601 }
    player.save!
    original_id = lic(player, @team_h)['id']

    login_as(@admin)
    copy_button(@playoff)
    copy_button(@relegation)

    assert_equal original_id, lic(player, @team_p)[License::COPIED_FROM_KEY]
    assert_equal original_id, lic(player, @team_r)[License::COPIED_FROM_KEY], 'Verweis auf das Original'
    copy_button(@playoff)
    assert_equal(1, player.reload.licenses.count { |l| l['team_id'].to_i == @team_p.id })
  end

  test 'Kopien werden nicht abgerechnet' do
    player = member(with_licenses: [{ team: @team_h }])
    login_as(@admin)
    copy_button(@playoff)
    billable = player.reload.billable_licenses('18')
    assert_equal([@team_h.id], billable.map { |l| l['team_id'].to_i })
  end

  test 'Antrag in der Fortführung ohne Lizenz am Vorrundenteam: Antrag dort, Kopie nach Erteilung' do
    player = member
    login_as(@vm)
    post "/api/v2/user/players/#{player.id}/request_license", params: { team_id: @team_p.id }, as: :json
    assert_response :success

    source = lic(player, @team_h)
    assert_equal License::REQUESTED, License.current_status_id(source)
    assert_equal [@team_p.id], source[PlayerLicenseCopies::COPY_TO_KEY]
    assert_nil lic(player, @team_p)

    login_as(@sbk)
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: source['id'], license_status_id: License::APPROVED }, as: :json
    assert_response :success
    copy = lic(player, @team_p)
    assert_equal source['id'], copy[License::COPIED_FROM_KEY]
    assert_equal License::APPROVED, License.current_status_id(copy)
    assert_nil lic(player, @team_h)[PlayerLicenseCopies::COPY_TO_KEY]
  end

  test 'Antrag in der Fortführung mit erteilter Lizenz am Vorrundenteam: nur Kopie' do
    player = member(with_licenses: [{ team: @team_h }])
    login_as(@vm)
    post "/api/v2/user/players/#{player.id}/request_license", params: { team_id: @team_r.id }, as: :json
    assert_response :success
    assert response.parsed_body['copied']
    assert_equal lic(player, @team_h)['id'], lic(player, @team_r)[License::COPIED_FROM_KEY]
    assert_equal 1, player.reload.billable_licenses('18').size
  end

  test 'Antrag für eine Person ohne Mitgliedschaft: Absage vor Kopie und Grenzen' do
    fremd = create(:club, game_operation: @go)
    player = create(:player, clubs: [{ 'club_id' => fremd.id, 'home_club' => true,
                                       'created_at' => 1.year.ago.iso8601 }],
                             with_licenses: [{ team: @team_h }])
    login_as(@vm)
    post "/api/v2/user/players/#{player.id}/request_license", params: { team_id: @team_r.id }, as: :json
    assert_response :unprocessable_entity
    assert_match(/keine laufende Mitgliedschaft/, response.parsed_body['message'])
    assert_nil lic(player, @team_r), 'keine Kopie'
  end

  test 'Kopie folgt der Quelle: ungültig und wieder gültig' do
    player = member(with_licenses: [{ team: @team_h }])
    login_as(@admin)
    copy_button(@playoff)

    travel 1.second
    player = Player.find(player.id)
    lic_h = player.licenses.find { |l| l['team_id'].to_i == @team_h.id }
    lic_h['history'] << { 'license_status_id' => License::DENIED, 'created_at' => Time.current.iso8601 }
    player.save!
    assert_equal License::DENIED, License.current_status_id(lic(player, @team_p))

    travel 1.second
    player = Player.find(player.id)
    lic_h = player.licenses.find { |l| l['team_id'].to_i == @team_h.id }
    lic_h['history'] << { 'license_status_id' => License::APPROVED, 'created_at' => Time.current.iso8601 }
    player.save!
    assert_equal License::APPROVED, License.current_status_id(lic(player, @team_p))
  end

  test 'Sperre für die Vorrundenmannschaft gilt auch in der Fortführung' do
    player = member(with_licenses: [{ team: @team_h }])
    suspension = player.suspend!(user_id: @admin.id, team_id: @team_h.id, valid_until: Date.current + 30)
    assert suspension.covers_team?(@team_r)
    assert suspension.covers_license_in?(@relegation, @team_r)
    assert_not suspension.covers_team?(create(:team, league: @playoff, club: @club))
  end
  # Review 23.12.2026: Zurücksetzen der Quelle setzt die Kopie zurück, die
  # erneute Erteilung erteilt sie wieder.
  test 'Kopie folgt dem Zurücksetzen und der erneuten Erteilung der Quelle' do
    player = member(with_licenses: [{ team: @team_h }])
    login_as(@admin)
    copy_button(@playoff)
    source_id = lic(player, @team_h)['id']

    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: source_id, license_status_id: License::REQUESTED, reason: 'Prüfung' }, as: :json
    assert_response :success
    assert_equal License::REQUESTED, License.current_status_id(lic(player, @team_p))

    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: source_id, license_status_id: License::APPROVED }, as: :json
    assert_response :success
    assert_equal License::APPROVED, License.current_status_id(lic(player, @team_p))
  end
end
