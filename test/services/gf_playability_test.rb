require 'test_helper'

# Für welches Team ist die Person in dieser Liga spielberechtigt? (api#892,
# api#891 Abschnitt 9)
class GfPlayabilityTest < ActiveSupport::TestCase
  # Saison 18 = 2025/26: Lizenzen „von gestern“ sollen in dieser Saison
  # beantragt sein, sonst greift die Frist für FD-Runden (#1062 Teil B).
  setup do
    travel_to Time.zone.local(2025, 12, 1, 12)
    create(:setting, current_season_id: '18')
    @fd = create(:game_operation, :national)
    @lv = create(:game_operation)
    @club_a = create(:club)
    @club_b = create(:club)
    @bl = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '1fbl')
    @rl_a = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl')
    @rl_b = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl')
    @pokal = create(:league, game_operation: @fd, league_modus: 'cup')
    @team_a = create(:team, league: @rl_a, club: @club_a, cup_leagues: [@pokal.id])
    @team_b = create(:team, league: @rl_b, club: @club_b, cup_leagues: [@pokal.id])
  end

  teardown { travel_back }

  def player_with(*specs)
    GfRoleReconciliation.without_reconciliation { create(:player, with_licenses: specs) }
  end

  def lic(player, team)
    player.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def check(player, team, league, at: nil)
    GfPlayability.check(player, lic(player, team), league, team, at:)
  end

  test 'FD-Pokal: Zweitlizenz nicht spielberechtigt, Erstlizenz schon; in der Liga keine Einschränkung' do
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })

    result = check(player, @team_b, @pokal)
    assert_equal 'cup_second_license', result.code
    assert_equal 'Zweitlizenz – im FD-Pokal nicht spielberechtigt', result.message
    assert_nil check(player, @team_a, @pokal)
    assert_nil check(player, @team_b, @rl_b)
  end

  test 'FD-Pokal: einzige Ligalizenz ohne Rolle ist spielberechtigt' do
    player = player_with({ team: @team_a })
    assert_nil check(player, @team_a, @pokal)
  end

  test 'Landespokal: keine Einschränkung' do
    lv_pokal = create(:league, game_operation: @lv, league_modus: 'cup')
    @team_b.update_columns(cup_leagues: [lv_pokal.id])
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    assert_nil check(player, @team_b, lv_pokal)
  end

  test 'FD-Pokal: Lizenz einer reinen Pokal-Mannschaft geht vor, auch vor der Erstlizenz' do
    pokal_team = create(:team, league: @pokal, club: @club_b, name: 'Pokalteam')
    player = player_with({ team: @team_a }, { team: pokal_team })

    result = check(player, @team_a, @pokal)
    assert_equal 'cup_license_elsewhere', result.code
    assert_equal 'nicht spielberechtigt – Pokal-Lizenz bei Pokalteam', result.message
    assert_nil check(player, pokal_team, @pokal)
  end

  test 'FD-Pokal: zurückgezogene Pokal-Lizenz gibt die Ligamannschaft frei' do
    pokal_team = create(:team, league: @pokal, club: @club_b)
    player = player_with({ team: @team_a }, { team: pokal_team, status: License::WITHDRAWN })
    assert_nil check(player, @team_a, @pokal)
  end

  test 'gesperrte Pokal-Lizenz bleibt die maßgebliche' do
    pokal_team = create(:team, league: @pokal, club: @club_b)
    player = player_with({ team: @team_a }, { team: pokal_team })
    lic(player, pokal_team)['history'] << { 'license_status_id' => License::SUSPENDED,
                                            'created_at' => 1.minute.from_now.iso8601 }
    assert_equal 'cup_license_elsewhere', check(player, @team_a, @pokal).code
  end

  test 'Liste zu einem vergangenen Spiel liest die Rolle am Spieltag' do
    player = player_with({ team: @team_a, gf_role: 'zweitlizenz' }, { team: @team_b, gf_role: 'erstlizenz' })
    a = lic(player, @team_a)
    b = lic(player, @team_b)
    a['gf_role_history'] = [{ 'gf_role' => 'erstlizenz', 'source' => 'assign', 'created_at' => '2025-09-01T10:00:00Z' },
                            { 'gf_role' => 'zweitlizenz', 'source' => 'swap', 'created_at' => '2025-12-01T10:00:00Z' }]
    b['gf_role_history'] = [{ 'gf_role' => 'zweitlizenz', 'source' => 'assign', 'created_at' => '2025-09-01T10:00:00Z' },
                            { 'gf_role' => 'erstlizenz', 'source' => 'swap', 'created_at' => '2025-12-01T10:00:00Z' }]
    [a, b].each { |l| l['history'].each { |h| h['created_at'] = '2025-08-15T10:00:00Z' } }

    spieltag = GfPlayability.end_of_game_day('2025-11-02')
    assert_nil check(player, @team_a, @pokal, at: spieltag)
    assert_equal 'cup_second_license', check(player, @team_b, @pokal, at: spieltag).code
    assert_equal 'cup_second_license', check(player, @team_a, @pokal).code
  end

  test 'zwei Teams derselben Liga: nur das Team der Erstlizenz (§ 4.2)' do
    team_c = create(:team, league: @rl_a, club: @club_b, name: 'Zweites Team')
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: team_c, gf_role: 'zweitlizenz' })

    result = check(player, team_c, @rl_a)
    assert_equal 'same_league', result.code
    assert_match(/§ 4.2/, result.message)
  end

  test '§ 6.8: Erstlizenz-Team spielt in betroffener Liga → Zweitlizenz nicht spielberechtigt' do
    meisterschaft = create(:league, game_operation: @lv, league_modus: 'league', continuation_type: 'league_championship',
                                    league_ids_preround: [@rl_a.id, @rl_b.id],
                                    gf_6_8_league_ids: [@rl_a.id, @rl_b.id])
    team_b_m = create(:team, league: meisterschaft, club: @club_b, preround_team: @team_b)
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    copy = player.build_license_copy(lic(player, @team_b), team_b_m, nil)
    player.licenses << copy

    result = GfPlayability.check(player, copy, meisterschaft, team_b_m)
    assert_equal 'section_6_8', result.code
    assert_match(/Erstlizenz bei #{@team_a.name}/, result.message)
  end

  test '§ 6.8: Erstlizenz in nicht betroffener Liga → spielberechtigt; ohne Schalter keine Einschränkung' do
    team_bl = create(:team, league: @bl, club: @club_a)
    meisterschaft = create(:league, game_operation: @lv, league_modus: 'league', continuation_type: 'league_championship',
                                    league_ids_preround: [@rl_a.id, @rl_b.id],
                                    gf_6_8_league_ids: [@rl_a.id, @rl_b.id])
    ohne = create(:league, game_operation: @lv, league_modus: 'league', continuation_type: 'league_championship',
                           league_ids_preround: [@rl_a.id, @rl_b.id])
    player = player_with({ team: team_bl, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    assert_nil GfPlayability.check(player, lic(player, @team_b), meisterschaft, @team_b)

    player2 = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    assert_nil GfPlayability.check(player2, lic(player2, @team_b), ohne, @team_b)
  end

  test '§ 6.8: Staffel derselben Liga über die Liga-Kennung' do
    nord = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '2fbl', division_key: '2fbl')
    sued = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '2fbl', division_key: '2fbl')
    relegation = create(:league, game_operation: @fd, league_modus: 'league', continuation_type: 'relegation',
                                 league_ids_preround: [@bl.id], gf_6_8_league_ids: [nord.id])
    team_sued = create(:team, league: sued, club: @club_a)
    team_rel = create(:team, league: relegation, club: @club_b)
    player = player_with({ team: team_sued, gf_role: 'erstlizenz' }, { team: team_rel, gf_role: 'zweitlizenz' })
    assert_equal 'section_6_8', GfPlayability.check(player, lic(player, team_rel), relegation, team_rel).code
  end
end
