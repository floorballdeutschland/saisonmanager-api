require 'test_helper'

# Zentraler Abgleich der Erst-/Zweitlizenz (api#891 Abschnitt 1) und das feste
# Paar (Abschnitt 3), ohne Controller.
class PlayerGfRolesTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
    @go = create(:game_operation)
    @club_a = create(:club)
    @club_b = create(:club)
    @rl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'rl')
    @vl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'vl')
    @team_a = create(:team, league: @rl, club: @club_a)
    @team_b = create(:team, league: @vl, club: @club_b)
  end

  def player_with(*specs)
    create(:player, with_licenses: specs)
  end

  def lic(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def set_status(player, team, status)
    l = player.licenses.find { |x| x['team_id'].to_i == team.id }
    l['history'] << { 'license_status_id' => status, 'created_at' => Time.current.iso8601 }
    player.save!
  end

  def pair_for(player, erst_team, zweit_team)
    GfLicensePair.create!(player_id: player.id, season_id: 18, female: false,
                          erst_license_id: lic(player, erst_team)['id'], erst_team_id: erst_team.id,
                          erst_club_ids: erst_team.all_club_ids,
                          zweit_license_id: lic(player, zweit_team)['id'], zweit_team_id: zweit_team.id,
                          zweit_club_ids: zweit_team.all_club_ids)
  end

  test 'Rolle an nicht erteilter Lizenz fällt weg (invalidated)' do
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' },
                         { team: @team_b, gf_role: 'zweitlizenz' })
    pair_for(player, @team_a, @team_b)
    set_status(player.reload, @team_b, License::DELETED)

    assert_nil lic(player, @team_b)['gf_role']
    assert_equal 'invalidated', lic(player, @team_b)['gf_role_history'].last['source']
    assert_equal 'erstlizenz', lic(player, @team_a)['gf_role']
    assert_equal 'license_deleted', GfLicensePair.last.dissolved_reason
  end

  test 'Zweitlizenz ohne Erstlizenz wird Erstlizenz (promoted), kein Tausch' do
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' },
                         { team: @team_b, gf_role: 'zweitlizenz' })
    pair_for(player, @team_a, @team_b)
    set_status(player.reload, @team_a, License::TRANSFER)

    assert_equal 'erstlizenz', lic(player, @team_b)['gf_role']
    assert_equal 'promoted', lic(player, @team_b)['gf_role_history'].last['source']
    assert_equal 'transfer', GfLicensePair.last.dissolved_reason
    assert_equal 0, GfLicensePair.swap_count(player.id, 18, false)
  end

  test 'Zurücksetzen auf beantragt: Rolle weg, Paar bleibt, keine Umwandlung' do
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' },
                         { team: @team_b, gf_role: 'zweitlizenz' })
    pair = pair_for(player, @team_a, @team_b)
    set_status(player.reload, @team_a, License::REQUESTED)

    assert_nil lic(player, @team_a)['gf_role']
    assert_equal 'reset', lic(player, @team_a)['gf_role_history'].last['source']
    assert_equal 'zweitlizenz', lic(player, @team_b)['gf_role']
    assert pair.reload.active?
  end

  test 'Sperre ändert nichts an der Rolle' do
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' },
                         { team: @team_b, gf_role: 'zweitlizenz' })
    pair_for(player, @team_a, @team_b)
    set_status(player.reload, @team_a, License::SUSPENDED)

    assert_equal 'erstlizenz', lic(player, @team_a)['gf_role']
  end

  test 'Ü30, Jugend und Pokal verlieren eine vorhandene Rolle' do
    u30 = create(:league, game_operation: @go, league_modus: 'league', age_group: 'Ü30', league_class_id: 'rl')
    cup = create(:league, game_operation: @go, league_modus: 'cup', league_class_id: nil)
    t_u30 = create(:team, league: u30, club: @club_a)
    t_cup = create(:team, league: cup, club: @club_a)
    player = GfRoleReconciliation.without_reconciliation do
      player_with({ team: t_u30, gf_role: 'erstlizenz' }, { team: t_cup, gf_role: 'zweitlizenz' })
    end
    assert_equal 'erstlizenz', lic(player, t_u30)['gf_role']

    player.licenses.first['note'] = 'x'
    player.save!

    assert_nil lic(player, t_u30)['gf_role']
    assert_equal 'not_adult', lic(player, t_u30)['gf_role_history'].last['source']
    assert_nil lic(player, t_cup)['gf_role']
    assert_equal 'not_league', lic(player, t_cup)['gf_role_history'].last['source']
  end

  test 'abgeschlossene Saison bleibt unverändert' do
    old = create(:league, :previous_season, game_operation: @go, league_modus: 'league', league_class_id: 'rl')
    t_old = create(:team, league: old, club: @club_a)
    player = player_with({ team: t_old, gf_role: 'zweitlizenz', season_id: '17' })
    player.licenses.first['history'] << { 'license_status_id' => License::DELETED,
                                          'created_at' => Time.current.iso8601 }
    player.save!

    assert_equal 'zweitlizenz', lic(player, t_old)['gf_role']
  end

  test 'Widerspruch wird gemeldet, nur wenn er neu entsteht' do
    captured = []
    GfRoleNotifier.stub(:deliver, ->(_player, notes) { captured.concat(notes) }) do
      player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b })
      assert_equal([:anomaly], captured.map { |n| n[:kind] })
      assert_equal 'erst_beside_unassigned', captured.first[:anomaly]

      captured.clear
      player = Player.find(player.id)
      player.licenses.first['note'] = 'x'
      player.save!
      assert_empty captured
    end
  end

  test 'Merge-Modus und Skip schalten den Abgleich ab' do
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    pair_for(player, @team_a, @team_b)
    GfRoleReconciliation.without_reconciliation do
      set_status(player.reload, @team_b, License::DELETED)
    end
    assert_equal 'zweitlizenz', lic(player, @team_b)['gf_role']
  end

  test 'Tauschzähler zählt über aufgelöste Paare und lässt sich nicht zurücksetzen' do
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    pair = pair_for(player, @team_a, @team_b)
    pair.swap!(created_by: nil)
    pair.dissolve!('transfer')
    assert_equal 1, GfLicensePair.swap_count(player.id, 18, false)
  end

  test 'Paar endet am Saisonwechsel mit season_end' do
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    pair = pair_for(player, @team_a, @team_b)
    GfLicensePair.dissolve_season_end!(before_season_id: 19)
    assert_equal 'season_end', pair.reload.dissolved_reason
  end

  test 'Zuständigkeit: höhere Ligaklasse, gleiche Klasse in zwei Spielbetrieben FD, gleicher Spielbetrieb' do
    fd = create(:game_operation, :national)
    other_go = create(:game_operation)
    fbl = create(:league, game_operation: fd, league_modus: 'league', league_class_id: '1fbl')
    rl2 = create(:league, game_operation: other_go, league_modus: 'league', league_class_id: 'rl')
    t_fbl = create(:team, league: fbl)
    t_rl2 = create(:team, league: rl2)

    assert_equal fd.id, GfRoleAuthority.for_teams(t_fbl, @team_a).game_operation_id
    assert_equal :higher_class, GfRoleAuthority.for_teams(@team_b, t_fbl).reason
    assert_equal fd.id, GfRoleAuthority.for_teams(@team_a, t_rl2).game_operation_id
    assert_equal :same_class_different_operations, GfRoleAuthority.for_teams(@team_a, t_rl2).reason
    assert_equal @go.id, GfRoleAuthority.for_teams(@team_a, @team_b).game_operation_id
  end

  test 'Umstufung einer Liga gleicht die Rollen ab, ohne Mails' do
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    pair = pair_for(player, @team_a, @team_b)
    @vl.update!(age_group: 'U19 Junioren')

    assert_nil lic(player, @team_b)['gf_role']
    assert_equal 'not_adult', lic(player, @team_b)['gf_role_history'].last['source']
    assert_equal 'not_adult', pair.reload.dissolved_reason
    assert pair.not_counted
  end

  test 'Mannschaft wechselt in eine Pokalliga: Rolle fällt weg' do
    cup = create(:league, game_operation: @go, league_modus: 'cup', league_class_id: nil)
    player = player_with({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    pair_for(player, @team_a, @team_b)
    @team_b.update!(league: cup)

    assert_nil lic(player, @team_b)['gf_role']
    assert_equal 'not_league', lic(player, @team_b)['gf_role_history'].last['source']
  end
end
