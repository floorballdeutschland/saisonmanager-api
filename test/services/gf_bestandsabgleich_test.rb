require 'test_helper'

# Bestandsabgleich nach dem Deployment (api#891).
class GfBestandsabgleichTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper

  setup do
    create(:setting, current_season_id: '18')
    @fd = create(:game_operation, :national)
    @lv = create(:game_operation)
    @rl = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl')
    @vl = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'vl')
    @pokal = create(:league, game_operation: @fd, league_modus: 'cup', age_group: 'Damen', female: true)
    @damen = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl',
                             age_group: 'Damen', female: true)
    @team_a = create(:team, league: @rl, club: create(:club))
    @team_b = create(:team, league: @vl, club: create(:club))
    @user = create(:user, :admin)
  end

  def legacy_player(*specs)
    GfRoleReconciliation.without_reconciliation { create(:player, with_licenses: specs) }
  end

  def abgleich(apply:)
    out = StringIO.new
    counts = GfBestandsabgleich.new(season_id: 18, user_id: @user.id, apply:, out:).run
    [counts, out.string]
  end

  def lic(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  test 'Probelauf ändert nichts, APPLY legt das Paar mit den echten Tauschen an' do
    player = legacy_player({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    player.licenses.first['gf_role_history'] = [
      { 'gf_role' => 'zweitlizenz', 'source' => 'assign', 'created_at' => 2.days.ago.iso8601 },
      { 'gf_role' => 'erstlizenz', 'source' => 'swap', 'created_at' => 1.day.ago.iso8601 }
    ]
    GfRoleReconciliation.without_reconciliation { player.save!(validate: false) }

    counts, = abgleich(apply: false)
    assert_equal 1, counts[:paare]
    assert_equal 0, GfLicensePair.count

    counts, = abgleich(apply: true)
    assert_equal 1, counts[:tausche]
    pair = GfLicensePair.active.sole
    assert_equal lic(player, @team_a)['id'], pair.erst_license_id
    assert_equal 1, GfLicensePair.swap_count(player.id, 18, false)
  end

  test 'Tausch ohne vorherige manuelle Rolle wird zur Erstzuordnung' do
    player = legacy_player({ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' })
    player.licenses.first['gf_role_history'] = [
      { 'gf_role' => 'erstlizenz', 'source' => 'swap', 'created_at' => 1.day.ago.iso8601 }
    ]
    GfRoleReconciliation.without_reconciliation { player.save!(validate: false) }

    counts, = abgleich(apply: true)
    assert_equal 1, counts[:swap_korrigiert]
    assert_equal 'assign', lic(player, @team_a)['gf_role_history'].first['source']
    assert_equal 0, GfLicensePair.swap_count(player.id, 18, false)
  end

  test 'FD-Pokal Damen: Rolle an der reinen Pokal-Mannschaft fällt weg, Ligalizenz wird Erstlizenz' do
    cup_team = create(:team, league: @pokal, club: create(:club))
    league_team = create(:team, league: @damen, club: create(:club), cup_leagues: [@pokal.id])
    player = legacy_player({ team: cup_team, gf_role: 'erstlizenz' }, { team: league_team, gf_role: 'zweitlizenz' })

    abgleich(apply: true)
    assert_nil lic(player, cup_team)['gf_role']
    assert_equal 'not_league', lic(player, cup_team)['gf_role_history'].last['source']
    assert_equal 'erstlizenz', lic(player, league_team)['gf_role']
    assert_equal 'promoted', lic(player, league_team)['gf_role_history'].last['source']
    assert_equal 0, GfLicensePair.count
  end

  test 'zwei erteilte Ligalizenzen ohne Rolle werden gemeldet' do
    legacy_player({ team: @team_a }, { team: @team_b })
    counts, out = abgleich(apply: false)
    assert_equal 1, counts[:zwei_ohne_rolle]
    assert_match(/2 erteilte Ligalizenzen ohne Rolle/, out)
  end

  test 'Mails bleiben aus' do
    Setting.current.update!(gf_role_mails_enabled: true)
    @team_a.club.update_columns(contact_email: 'verein@example.org')
    legacy_player({ team: @team_a, gf_role: 'zweitlizenz', status: License::APPROVED })
    assert_no_enqueued_emails { abgleich(apply: true) }
    assert_equal 'erstlizenz', Player.last.licenses.first['gf_role']

    # Gegenprobe: derselbe Fall aus einer Nutzeranfrage verschickt die Mail.
    other = legacy_player({ team: @team_a, gf_role: 'zweitlizenz', status: License::APPROVED })
    User.current_user = @user
    assert_enqueued_emails(1) { other.reconcile_gf_roles! }
  ensure
    User.current_user = nil
  end
end
