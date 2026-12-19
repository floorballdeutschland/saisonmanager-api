require 'test_helper'

# Mails des Erst-/Zweitlizenz-Abgleichs (api#891).
class GfRoleMailerTest < ActionMailer::TestCase
  setup do
    create(:setting, current_season_id: '18')
    go = create(:game_operation)
    @club = create(:club, game_operation: go)
    league = create(:league, game_operation: go, league_modus: 'league')
    @team = create(:team, league:, club: @club, name: 'Team Nord')
    @player = create(:player, first_name: 'Erika', last_name: 'Muster')
  end

  test 'Umwandlung nennt Person und Mannschaft im Betreff' do
    mail = GfRoleMailer.role_promoted(@player, @team, ['verein@example.org'])
    assert_equal ['verein@example.org'], mail.to
    assert_equal 'Zweitlizenz wird Erstlizenz: Erika Muster (Team Nord)', mail.subject
    assert_match 'kein', mail.html_part ? mail.html_part.body.to_s : mail.body.to_s
  end

  test 'Widerspruch nennt den Befund' do
    mail = GfRoleMailer.role_anomaly(@player, 'two_erst', [@team], ['sbk@example.org'])
    assert_equal 'Erst-/Zweitlizenz prüfen: Erika Muster', mail.subject
    assert_match 'zwei erteilte Erstlizenzen', mail.body.to_s
  end

  test 'ohne eingeschaltete Mails geht nichts heraus' do
    assert_not Setting.gf_role_mails_enabled?
    assert_no_enqueued_emails do
      GfRoleNotifier.deliver(@player, [{ kind: :promoted, team_id: @team.id, season_id: 18, female: false }])
    end
  end
end
