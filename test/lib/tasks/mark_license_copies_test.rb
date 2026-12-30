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
end
