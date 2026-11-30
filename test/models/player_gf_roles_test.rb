require 'test_helper'

# Abgleich der Erst-/Zweitlizenz-Zuordnung beim Speichern (PlayerGfRoles, #891).
class PlayerGfRolesTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper
  include ActiveRecord::Assertions::QueryAssertions

  setup do
    create(:setting, current_season_id: '18')
    @go = create(:game_operation)
    @club_a = create(:club, contact_email: 'verein-a@example.org')
    @club_b = create(:club, contact_email: 'verein-b@example.org')
    @team_a = gf_team(@club_a, league_class_id: '1fbl')
    @team_b = gf_team(@club_b, league_class_id: 'rl')
  end

  def gf_team(club, **league_attrs)
    league = create(:league, :current_season, game_operation: @go, field_size: 'GF', **league_attrs)
    create(:team, league:, club:)
  end

  def license_for(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def append_status(player, team, status)
    lic = player.licenses.find { |l| l['team_id'].to_i == team.id }
    lic['history'] << { 'license_status_id' => status, 'created_at' => Time.current.iso8601 }
  end

  def erst_zweit_player
    create(:player, with_licenses: [
      { team: @team_a, gf_role: 'erstlizenz' },
      { team: @team_b, gf_role: 'zweitlizenz' }
    ])
  end

  # --- Regel 2: Umwandlung ---------------------------------------------------

  test 'Transfer der Erstlizenz: Rolle fällt weg, die Zweitlizenz wird Erstlizenz' do
    player = erst_zweit_player
    append_status(player, @team_a, License::TRANSFER)

    assert_enqueued_emails 1 do
      player.save!
    end

    lic_a = license_for(player, @team_a)
    lic_b = license_for(player, @team_b)
    assert_nil lic_a['gf_role']
    assert_equal 'invalidated', lic_a['gf_role_history'].last['source']
    assert_equal 'erstlizenz', lic_b['gf_role']
    assert_equal 'promoted', lic_b['gf_role_history'].last['source']
  end

  test 'Umwandlung: Mail an den Verein der neuen Erstlizenz, Kopie an die Lizenzstelle' do
    player = erst_zweit_player
    append_status(player, @team_a, License::DENIED)
    player.save!

    mail = GfRoleMailer.promoted(player, license_for(player, @team_b)['id'])
    assert_equal ['verein-b@example.org'], mail.to
    assert_equal [GfRoleMailer::NOTIFY_EMAIL], mail.cc
    assert_match 'Zweitlizenz wird Erstlizenz', mail.subject
  end

  test 'Rückzug, Ablehnung und Löschen der Erstlizenz wandeln ebenfalls um' do
    { License::WITHDRAWN => 'invalidated', License::DENIED => 'invalidated',
      License::DELETED => 'license_deleted' }.each do |status, source|
      player = erst_zweit_player
      append_status(player, @team_a, status)
      player.save!

      assert_equal source, license_for(player, @team_a)['gf_role_history'].last['source'], "Status #{status}"
      assert_equal 'erstlizenz', license_for(player, @team_b)['gf_role'], "Status #{status}"
    end
  end

  test 'werden Erst- und Zweitlizenz ungültig, fallen beide Rollen weg, der Verlauf bleibt' do
    player = erst_zweit_player
    append_status(player, @team_a, License::TRANSFER)
    append_status(player, @team_b, License::TRANSFER)

    assert_no_enqueued_emails { player.save! }

    [@team_a, @team_b].each do |team|
      lic = license_for(player, team)
      assert_nil lic['gf_role']
      assert_equal 'invalidated', lic['gf_role_history'].last['source']
    end
  end

  test 'eine Sperre der Erstlizenz wandelt nicht um' do
    player = erst_zweit_player
    append_status(player, @team_a, License::SUSPENDED)
    player.save!

    assert_equal 'erstlizenz', license_for(player, @team_a)['gf_role']
    assert_equal 'zweitlizenz', license_for(player, @team_b)['gf_role']
  end

  # --- Regel 3: Meldung statt Umwandlung ------------------------------------

  test 'zwei Zweitlizenzen ohne Erstlizenz: keine Umwandlung, eine Meldung, beim nächsten Speichern keine zweite' do
    team_c = gf_team(@club_a, league_class_id: 'vl')
    player = create(:player, with_licenses: [
      { team: @team_a, gf_role: 'erstlizenz' },
      { team: @team_b, gf_role: 'zweitlizenz' },
      { team: team_c, gf_role: 'zweitlizenz' }
    ])
    append_status(player, @team_a, License::TRANSFER)

    assert_enqueued_email_with GfRoleMailer, :anomaly,
                               args: [player, '18', false, 'mehrere_zweitlizenzen'] do
      player.save!
    end
    assert_equal 'zweitlizenz', license_for(player, @team_b)['gf_role']
    assert_equal 'zweitlizenz', license_for(player, team_c)['gf_role']

    player.update!(first_name: 'Neu')
    player.licenses_will_change!
    assert_no_enqueued_emails { player.save! }
  end

  test 'Zweitlizenz neben einer erteilten Lizenz ohne Zuordnung: keine Umwandlung, Meldung' do
    team_c = gf_team(@club_a, league_class_id: 'vl')
    player = create(:player, with_licenses: [
      { team: @team_a, gf_role: 'erstlizenz' },
      { team: @team_b, gf_role: 'zweitlizenz' },
      { team: team_c }
    ])
    append_status(player, @team_a, License::TRANSFER)

    assert_enqueued_email_with GfRoleMailer, :anomaly,
                               args: [player, '18', false, 'zweitlizenz_neben_lizenz_ohne_zuordnung'] do
      player.save!
    end
    assert_equal 'zweitlizenz', license_for(player, @team_b)['gf_role']
    assert_nil license_for(player, team_c)['gf_role']
  end

  test 'zwei Erstlizenzen: Meldung, keine Änderung' do
    player = create(:player, with_licenses: [{ team: @team_a, gf_role: 'erstlizenz' }])
    second = license_for(player, @team_a).merge('id' => 'zweite', 'team_id' => @team_b.id)
    player.licenses << second

    assert_enqueued_email_with GfRoleMailer, :anomaly, args: [player, '18', false, 'mehrere_erstlizenzen'] do
      player.save!
    end
    assert_equal 'erstlizenz', license_for(player, @team_b)['gf_role']
  end

  # --- Regel 0 und 1: wo es keine Rolle gibt --------------------------------

  test 'Rolle an einer Jugendlizenz fällt weg (not_adult)' do
    youth = gf_team(@club_a, age_group: 'U17 Junioren')
    player = create(:player, with_licenses: [{ team: youth, gf_role: 'erstlizenz' }])

    lic = license_for(player, youth)
    assert_nil lic['gf_role']
    assert_equal 'not_adult', lic['gf_role_history'].last['source']
  end

  test 'Rolle an der Lizenz einer reinen Pokal-Mannschaft fällt weg (not_league), Playoff behält sie' do
    cup = gf_team(@club_a, league_modus: 'cup', league_class_id: nil)
    playoff = gf_team(@club_b, league_modus: 'playoff')
    player = create(:player, with_licenses: [
      { team: cup, gf_role: 'erstlizenz' },
      { team: playoff, gf_role: 'erstlizenz' }
    ])

    assert_equal 'not_league', license_for(player, cup)['gf_role_history'].last['source']
    assert_nil license_for(player, cup)['gf_role']
    assert_equal 'erstlizenz', license_for(player, playoff)['gf_role']
  end

  test 'Rolle an einem offenen Antrag fällt weg (reset)' do
    player = create(:player, with_licenses: [
      { team: @team_a, gf_role: 'erstlizenz' },
      { team: @team_b, status: License::REQUESTED, gf_role: 'zweitlizenz' }
    ])

    lic_b = license_for(player, @team_b)
    assert_nil lic_b['gf_role']
    assert_equal 'reset', lic_b['gf_role_history'].last['source']
    assert_equal 'erstlizenz', license_for(player, @team_a)['gf_role']
  end

  test 'Herren- und Damen-Großfeld sind getrennte Wettbewerbe, Saisons ebenso' do
    damen = gf_team(@club_b, female: true)
    old_season = create(:team, club: @club_b,
                               league: create(:league, :previous_season, game_operation: @go, field_size: 'GF'))
    player = create(:player, with_licenses: [
      { team: @team_a, gf_role: 'erstlizenz' },
      { team: damen, gf_role: 'erstlizenz' },
      { team: old_season, gf_role: 'zweitlizenz' }
    ])
    append_status(player, @team_a, License::TRANSFER)
    player.save!

    assert_equal 'erstlizenz', license_for(player, damen)['gf_role'], 'Damen bleiben unberührt'
    assert_equal 'zweitlizenz', license_for(player, old_season)['gf_role'],
                 'die Vorsaison ist abgeschlossen und wird nicht abgeglichen'
  end

  test 'der Abgleich vermerkt den angemeldeten Benutzer, im Rake-Lauf niemanden' do
    user = create(:user, :admin)
    player = erst_zweit_player
    append_status(player, @team_a, License::TRANSFER)

    PaperTrail.request(whodunnit: user.id) { player.save! }
    assert_equal user.id, license_for(player, @team_b)['gf_role_history'].last['created_by']

    player2 = erst_zweit_player
    append_status(player2, @team_a, License::TRANSFER)
    player2.save!
    assert_nil license_for(player2, @team_b)['gf_role_history'].last['created_by']
  end

  test 'vergangene Saisons bleiben unberührt, auch ohne Erstlizenz' do
    old_a = create(:team, club: @club_a,
                          league: create(:league, :previous_season, game_operation: @go, field_size: 'GF'))
    old_b = create(:team, club: @club_b,
                          league: create(:league, :previous_season, game_operation: @go, field_size: 'GF',
                                                                    league_class_id: 'rl'))
    player = create(:player, with_licenses: [
      { team: old_a, status: License::TRANSFER, gf_role: 'erstlizenz' },
      { team: old_b, gf_role: 'zweitlizenz' }
    ])

    assert_no_enqueued_emails do
      player.licenses_will_change!
      player.save!
    end
    assert_equal 'erstlizenz', license_for(player, old_a)['gf_role']
    assert_equal 'zweitlizenz', license_for(player, old_b)['gf_role']
  end

  test 'Profile ohne Rolle laden keine Mannschaften' do
    player = create(:player, with_licenses: [{ team: @team_a }])
    player.licenses_will_change!

    assert_no_queries_match(/FROM "teams"/) { player.save! }
  end

  # --- Gegenbuchung nur auf erteilte Partner (Teil 2) -----------------------

  test 'apply_gf_role bucht keinen offenen Antrag gegen' do
    player = create(:player, with_licenses: [
      { team: @team_a },
      { team: @team_b, status: License::REQUESTED }
    ])
    lic_a = player.licenses.find { |l| l['team_id'] == @team_a.id }
    player.apply_gf_role(lic_a, 'erstlizenz', @team_a.league, nil, source: 'assign')
    player.save!

    assert_equal 'erstlizenz', license_for(player, @team_a)['gf_role']
    assert_nil license_for(player, @team_b)['gf_role']
  end

  # --- Umstufung einer Liga --------------------------------------------------

  test 'wird eine Liga zur Jugendliga, verlieren ihre Lizenzen die Rolle und die Partnerlizenz wird Erstlizenz' do
    player = erst_zweit_player

    @team_a.league.update!(age_group: 'U15 Junioren')

    assert_equal 'not_adult', license_for(player, @team_a)['gf_role_history'].last['source']
    assert_equal 'erstlizenz', license_for(player, @team_b)['gf_role']
  end
end
