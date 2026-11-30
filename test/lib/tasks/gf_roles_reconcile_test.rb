require 'test_helper'
require 'rake'

# lib/tasks/gf_roles.rake: Abgleich der Erst-/Zweitlizenz über den Bestand (#891).
class GfRolesReconcileTaskTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    @task = Rake::Task['gf_roles:reconcile']

    create(:setting, current_season_id: '18')
    go = create(:game_operation)
    club = create(:club, contact_email: 'verein@example.org')
    @team_a = create(:team, club:, league: create(:league, :current_season, game_operation: go, field_size: 'GF'))
    @team_b = create(:team, club:, league: create(:league, :current_season, game_operation: go, field_size: 'GF',
                                                                             league_class_id: 'rl'))
    # Altfall von vor #891: Erstlizenz durch Transfer ungültig, Rolle steht noch.
    @player = create(:player, with_licenses: [
      { team: @team_a, status: License::TRANSFER },
      { team: @team_b }
    ])
    @player.licenses[0]['gf_role'] = 'erstlizenz'
    @player.licenses[1]['gf_role'] = 'zweitlizenz'
    @player.update_column(:licenses, @player.licenses)
  end

  def run_task(env = {})
    saved = ENV.to_hash.slice(*env.keys)
    env.each { |k, v| ENV[k] = v }
    @task.reenable
    capture_io { @task.invoke }.first
  ensure
    env.each_key { |k| ENV[k] = saved[k] }
  end

  def roles
    @player.reload.licenses.map { |l| l['gf_role'] }
  end

  test 'Probelauf berichtet und schreibt nichts' do
    out = nil
    assert_no_enqueued_emails { out = run_task }

    assert_match 'invalidated', out
    assert_match 'promoted', out
    assert_match '1 Profile würden geändert', out
    assert_equal %w[erstlizenz zweitlizenz], roles
  end

  test 'APPLY=1 schreibt und benachrichtigt genau einmal' do
    assert_enqueued_emails 1 do
      run_task('APPLY' => '1')
    end

    assert_equal [nil, 'erstlizenz'], roles
  end
end
