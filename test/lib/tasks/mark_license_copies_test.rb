require 'test_helper'
require 'rake'

# licenses:mark_copies (api#891 Abschnitt 7): alte Lizenzen in Fortführungen
# werden Kopien der Hauptrundenlizenz, damit die Abrechnung sie nicht doppelt
# zählt. Probelauf schreibt nichts.
class MarkLicenseCopiesTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    create(:setting, current_season_id: '18')
    go = create(:game_operation)
    club = create(:club, game_operation: go)
    haupt = create(:league, game_operation: go, league_modus: 'league', league_class_id: 'rl')
    playoff = create(:league, game_operation: go, league_modus: 'playoff', continuation_type: 'playoff',
                              league_ids_preround: [haupt.id])
    @team_h = create(:team, league: haupt, club:, name: 'Nord')
    @team_p = create(:team, league: playoff, club:, name: 'Nord PO', preround_team: @team_h)
    @player = create(:player, clubs: [{ 'club_id' => club.id, 'home_club' => true }],
                              with_licenses: [{ team: @team_h }, { team: @team_p }])
    @other = create(:player, clubs: [{ 'club_id' => club.id, 'home_club' => true }],
                             with_licenses: [{ team: @team_p }])
  end

  def run_task(apply:)
    ENV['SEASON'] = '18'
    ENV['APPLY'] = apply ? '1' : nil
    Rake::Task['licenses:mark_copies'].reenable
    capture_io { Rake::Task['licenses:mark_copies'].invoke }.first
  ensure
    ENV.delete('SEASON')
    ENV.delete('APPLY')
  end

  def lic(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  test 'Probelauf zählt, schreibt nichts' do
    out = run_task(apply: false)
    assert_match(/PROBELAUF/, out)
    assert_match(/Kopien: 1/, out)
    assert_nil lic(@player, @team_p)[License::COPIED_FROM_KEY]
  end

  test 'mit APPLY: Fortführungslizenz wird Kopie, ohne Hauptrundenlizenz bleibt sie eigene' do
    run_task(apply: true)
    assert_equal lic(@player, @team_h)['id'].to_s, lic(@player, @team_p)[License::COPIED_FROM_KEY]
    assert_nil lic(@other, @team_p)[License::COPIED_FROM_KEY]
    assert_match(/Kopien: 0/, run_task(apply: true), 'zweiter Lauf ändert nichts')
  end

  test 'Quelle ist die erteilte Hauptrundenlizenz, nicht ein älterer abgelehnter Eintrag' do
    denied = { 'id' => SecureRandom.uuid, 'team_id' => @team_h.id, 'season_id' => '18',
               'history' => [{ 'license_status_id' => License::DENIED, 'created_at' => 1.month.ago.iso8601 }] }
    @player.update_columns(licenses: [denied] + @player.licenses)
    @other.update_columns(licenses: [denied.merge('id' => SecureRandom.uuid)] + @other.licenses)

    out = run_task(apply: true)
    approved_h = @player.reload.licenses.find { |l| l['team_id'].to_i == @team_h.id && l['id'] != denied['id'] }
    assert_equal approved_h['id'].to_s, lic(@player, @team_p)[License::COPIED_FROM_KEY]
    assert_nil lic(@other, @team_p)[License::COPIED_FROM_KEY], 'ohne erteilte Quelle bleibt sie eigene'
    assert_match(/übersprungen: 1/, out)
  end

  # Mehrstufig (#1079): Hauptrunde → Zwischenrunde → Endrunde, je eigene Mannschaften.
  def three_stages
    go = @team_h.league.game_operation
    zwischen = create(:league, game_operation: go, league_modus: 'league', continuation_type: 'placement',
                               league_ids_preround: [@team_h.league_id])
    end_lg = create(:league, game_operation: go, league_modus: 'playoff', continuation_type: 'playoff',
                             league_ids_preround: [zwischen.id])
    team_z = create(:team, league: zwischen, club: @team_h.club, name: 'Nord ZR', preround_team: @team_h)
    team_e = create(:team, league: end_lg, club: @team_h.club, name: 'Nord ER', preround_team: team_z)
    [team_z, team_e]
  end

  test 'mehrstufig: Quelle ist die Hauptrunde, auch für die Zwischenrunde' do
    team_z, team_e = three_stages
    player = create(:player, clubs: [{ 'club_id' => @team_h.club_id, 'home_club' => true }],
                             with_licenses: [{ team: @team_h }, { team: team_z }, { team: team_e }])

    run_task(apply: true)
    haupt_id = lic(player, @team_h)['id'].to_s
    assert_equal haupt_id, lic(player, team_z)[License::COPIED_FROM_KEY]
    assert_equal haupt_id, lic(player, team_e)[License::COPIED_FROM_KEY]
    assert_nil lic(player, @team_h)[License::COPIED_FROM_KEY]
  end

  test 'mehrstufig: erste erteilte Lizenz in der Zwischenrunde ist die Quelle' do
    team_z, team_e = three_stages
    player = create(:player, clubs: [{ 'club_id' => @team_h.club_id, 'home_club' => true }],
                             with_licenses: [{ team: team_z }, { team: team_e }])

    out = run_task(apply: true)
    assert_nil lic(player, team_z)[License::COPIED_FROM_KEY], 'ohne Hauptrundenlizenz bleibt sie eigene'
    assert_equal lic(player, team_z)['id'].to_s, lic(player, team_e)[License::COPIED_FROM_KEY]
    assert_no_match(/übersprungen.*Team #{team_e.id}/, out)
  end

  test 'neu ohne Vorrunde: keine Kopie, auch wenn die Heuristik ein Team fände' do
    neu = create(:team, league: @team_p.league, club: @team_h.club, name: 'Nord 2')
    neu.update!(preround_team_id: neu.id)
    player = create(:player, clubs: [{ 'club_id' => @team_h.club_id, 'home_club' => true }],
                             with_licenses: [{ team: @team_h }, { team: neu }])

    run_task(apply: true)
    assert_nil lic(player, neu)[License::COPIED_FROM_KEY]
    assert_equal neu, neu.main_round_team
  end

  test 'zwei Mannschaften eines Vereins auf demselben Vorrundenteam bleiben außen vor und werden gemeldet' do
    playoff = @team_p.league
    a = create(:team, league: playoff, club: @team_h.club, name: 'Erste')
    b = create(:team, league: playoff, club: @team_h.club, name: 'Zweite')
    player = create(:player, clubs: [{ 'club_id' => @team_h.club_id, 'home_club' => true }],
                             with_licenses: [{ team: @team_h }, { team: a }, { team: b }])

    out = run_task(apply: true)
    assert_match(/Zuordnung nötig.*: 2/, out)
    assert_nil lic(player, a)[License::COPIED_FROM_KEY]
    assert_nil lic(player, b)[License::COPIED_FROM_KEY]
    assert_equal lic(@player, @team_h)['id'].to_s, lic(@player, @team_p)[License::COPIED_FROM_KEY],
                 'gespeicherte Zuordnung bleibt unberührt'
  end

  test 'Kettenprüfung meldet Stufen, Lücken, Namen und Mehrdeutigkeit' do
    team_z, team_e = three_stages
    team_z.update_columns(preround_team_id: nil)
    playoff = @team_p.league
    create(:team, league: playoff, club: @team_h.club, name: 'Erste')
    create(:team, league: playoff, club: @team_h.club, name: 'Zweite')
    create(:league, game_operation: @team_h.league.game_operation, name: 'Meisterrunde Süd')

    ENV['SEASON'] = '18'
    Rake::Task['leagues:check_continuation_chains'].reenable
    out = capture_io { Rake::Task['leagues:check_continuation_chains'].invoke }.first
    ENV.delete('SEASON')

    assert_match(/^A  Ketten mit drei oder mehr Stufen: 1/, out)
    assert_match(/Team #{team_e.id}.*← \[gespeichert\].*← \[Heuristik\]/, out)
    assert_match(/^B  .*: 2$/, out)
    assert_match(/^  Team #{team_z.id} .*mark_copies nimmt Team #{@team_h.id}$/, out)
    assert_match(/^E  .*: 1\n  Liga \d+ Meisterrunde Süd: ohne Art, ohne Quellligen/, out)
    assert_match(/^F  .*: 2/, out)
  end
end
