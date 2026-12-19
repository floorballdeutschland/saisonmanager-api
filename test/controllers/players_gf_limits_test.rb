require 'test_helper'

# Prüfungen nach § 6.2 / § 6.3 / § 4.2 LZO (api#891 Abschnitt 6): höchstens zwei
# GF-Erwachsenenlizenzen, eine reine Pokal-Mannschaft je Pokal, Erst- und
# Zweitlizenz nicht in derselben Liga, Spielerin im Herren-Großfeld.
class PlayersGfLimitsTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting, current_season_id: '18')
    Setting.flush_current_cache
    @go = create(:game_operation)
    @club = create(:club, game_operation: @go)
    @rl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'rl')
    @vl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'vl')
    @cup = create(:league, game_operation: @go, league_modus: 'cup', league_class_id: nil)
    @team_rl = create(:team, league: @rl, club: @club)
    @team_vl = create(:team, league: @vl, club: @club)
    @team_cup = create(:team, league: @cup, club: @club)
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

  def request_license(player, team)
    post "/api/v2/user/players/#{player.id}/request_license", params: { team_id: team.id }, as: :json
  end

  def approve(player, team, gf_role: nil)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, team)['id'], license_status_id: License::APPROVED, gf_role: }.compact,
         as: :json
  end

  test 'Antrag: mit zwei erteilten GF-Lizenzen ist eine Pokal-Lizenz nicht mehr möglich' do
    player = member(with_licenses: [{ team: @team_rl, gf_role: 'erstlizenz' },
                                    { team: @team_vl, gf_role: 'zweitlizenz' }])
    login_as(@vm)
    request_license(player, @team_cup)
    assert_response :unprocessable_entity
    assert_match(/bereits zwei erteilte Großfeld-Lizenzen/, response.parsed_body['message'])
    assert_match(/§ 6.2/, response.parsed_body['message'])
  end

  test 'Antrag: DM-Lizenzen und Kopien zählen nicht' do
    dm = create(:league, game_operation: @go, league_modus: 'champ', continuation_type: 'dm',
                         league_ids_preround: [@rl.id])
    team_dm = create(:team, league: dm, club: @club)
    player = member(with_licenses: [{ team: @team_rl }, { team: team_dm }])
    player.licenses.last[License::COPIED_FROM_KEY] = player.licenses.first['id']
    player.save!

    login_as(@vm)
    request_license(player, @team_vl)
    assert_response :success
  end

  test 'Antrag: eine reine Pokal-Mannschaft je Pokal' do
    other_cup_team = create(:team, league: @cup, club: @club)
    player = member(with_licenses: [{ team: @team_cup, status: License::REQUESTED }])
    login_as(@vm)
    request_license(player, other_cup_team)
    assert_response :unprocessable_entity
    assert_match(/§ 4.2/, response.parsed_body['message'])
  end

  test 'Erteilung: zwei parallele Anträge, die dritte Erteilung scheitert, Admin darf' do
    player = member(with_licenses: [{ team: @team_rl }, { team: @team_vl, status: License::REQUESTED },
                                    { team: @team_cup, status: License::REQUESTED }])
    login_as(@sbk)
    approve(player, @team_vl, gf_role: 'zweitlizenz')
    assert_response :success
    approve(player, @team_cup)
    assert_response :unprocessable_entity
    assert_match(/bereits zwei erteilte/, response.parsed_body['message'])

    login_as(@admin)
    approve(player, @team_cup)
    assert_response :success
  end

  test 'Erst- und Zweitlizenz nicht in derselben Liga, Staffeln über die Liga-Kennung' do
    staffel_a = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'vl',
                                division_key: 'VL Nord')
    staffel_b = create(:league, game_operation: create(:game_operation), league_modus: 'league',
                                league_class_id: 'vl', division_key: 'vl nord')
    t_a = create(:team, league: staffel_a, club: @club)
    t_b = create(:team, league: staffel_b, club: @club)
    player = member(with_licenses: [{ team: t_a }, { team: t_b, status: License::REQUESTED }])

    login_as(@admin)
    # Admin übergeht die Prüfung; die SBK nicht.
    sbk_b = create(:user, :sbk_scoped, game_operation_id: staffel_b.game_operation_id)
    login_as(sbk_b)
    approve(player, t_b, gf_role: 'zweitlizenz')
    assert_response :unprocessable_entity
    assert_match(/derselben Liga/, response.parsed_body['message'])
  end

  test 'zwei Mannschaften derselben Liga ohne Kennung sind dieselbe Liga' do
    t2 = create(:team, league: @vl, club: @club)
    player = member(with_licenses: [{ team: @team_vl }, { team: t2, status: License::REQUESTED }])
    login_as(@sbk)
    approve(player, t2, gf_role: 'zweitlizenz')
    assert_response :unprocessable_entity
    assert_match(/derselben Liga/, response.parsed_body['message'])
  end

  test 'Spielerin im Herren-Großfeld: keine Zweitlizenz' do
    player = member(gender: 'W', with_licenses: [{ team: @team_rl }, { team: @team_vl, status: License::REQUESTED }])
    login_as(@sbk)
    approve(player, @team_vl, gf_role: 'zweitlizenz')
    assert_response :unprocessable_entity
    assert_match(/§ 6.3.c/, response.parsed_body['message'])
  end

  test 'Liga-Kennung pflegen nur Admin und SBK FD' do
    login_as(@sbk)
    post '/api/v2/admin/leagues', params: { id: @vl.id, league: { division_key: 'X' } }, as: :json
    assert_nil @vl.reload.division_key

    login_as(@admin)
    post '/api/v2/admin/leagues', params: { id: @vl.id, league: { division_key: 'X' } }, as: :json
    assert_equal 'X', @vl.reload.division_key
  end
end
