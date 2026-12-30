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

  test 'Korrektur nennt vorher, nachher, Person und Begründung (#1061)' do
    details = { action: 'korrigiert', competition: 'Herren', before_erst: 'A', before_zweit: 'B',
                after_erst: 'B', after_zweit: 'A', by: 'SBK Nord', at: '01.12.2025 12:00',
                reason: 'bei der Erteilung vertauscht' }
    mail = GfRoleMailer.role_corrected(@player, details, ['lizenzdokumente@example.org'])
    assert_equal 'Erst-/Zweitlizenz korrigiert: Erika Muster', mail.subject
    body = mail.body.to_s
    assert_match 'Vorher: Erstlizenz A, Zweitlizenz B', body
    assert_match 'Nachher: Erstlizenz B, Zweitlizenz A', body
    assert_match 'bei der Erteilung vertauscht', body
  end

  test 'ohne eingeschaltete Mails geht nichts heraus' do
    assert_not Setting.gf_role_mails_enabled?
    assert_no_enqueued_emails do
      GfRoleNotifier.deliver(@player, [{ kind: :promoted, team_id: @team.id, season_id: 18, female: false }])
    end
  end
end
