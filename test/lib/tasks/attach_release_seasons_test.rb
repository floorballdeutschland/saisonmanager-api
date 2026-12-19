require 'test_helper'
require 'rake'

# Tests für lib/tasks/attach_release_seasons.rake (api#1062): Laufende Freigaben
# mit dem alten regulären Ende (15.07., 00:00) bekommen das neue formale Ende
# und ihre Saison. Alles andere bleibt unverändert.
class AttachReleaseSeasonsTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    @task = Rake::Task['transfers:attach_release_seasons']

    create(:setting, current_season_id: '18') # 2025/26 → altes Ende 15.07.2026
    Setting.flush_current_cache
    go = create(:game_operation, state_association_id: create(:state_association).id)
    @home = create(:club, game_operation: go)
    @target = create(:club, game_operation: go)
  end

  def run_task(dry_run:)
    saved = ENV.fetch('DRY_RUN', nil)
    ENV['DRY_RUN'] = dry_run ? 'true' : 'false'
    @task.reenable
    capture_io { @task.invoke }
  ensure
    ENV['DRY_RUN'] = saved
  end

  def player_with(valid_until)
    create(:player, clubs: [
      { 'club_id' => @home.id, 'home_club' => true },
      { 'club_id' => @target.id, 'home_club' => false, 'valid_until' => valid_until }
    ])
  end

  def neues_ende
    Setting.berlin_zone.local(2026, 7, 31).end_of_day
  end

  test 'Probelauf ändert nichts, Ausführung stellt das reguläre Ende um' do
    travel_to Time.zone.local(2026, 3, 1, 12) do
      player = player_with(Date.new(2026, 7, 15).to_time.iso8601(3))
      before = player.reload.clubs.deep_dup

      out, = run_task(dry_run: true)
      assert_match(/Würde umstellen: 1 Freigaben in 1 Profilen/, out)
      assert_equal before, player.reload.clubs

      out, = run_task(dry_run: false)
      assert_match(/Umgestellt: 1 Freigaben in 1 Profilen/, out)
      entry = player.reload.clubs.last
      assert_equal neues_ende.to_i, Time.zone.parse(entry['valid_until'].to_s).to_i
      assert_equal 18, entry[Player::RELEASE_SEASON_KEY]
      assert_equal entry['valid_until'], entry[Player::RELEASE_FORMAL_END_KEY]

      # Zweiter Lauf: nichts mehr zu tun.
      out, = run_task(dry_run: false)
      assert_match(/Umgestellt: 0 Freigaben/, out)
      assert_match(/Schon mit Saisonbezug: 1/, out)
    end
  end

  test 'von Hand befristete, beendete und alte Freigaben bleiben' do
    travel_to Time.zone.local(2026, 3, 1, 12) do
      hand = player_with(Time.zone.local(2026, 6, 30, 12).iso8601(3))
      beendet = player_with(Time.zone.local(2026, 2, 1, 9).iso8601(3))
      alt = player_with(Date.new(2025, 7, 15).to_time.iso8601(3))
      before = [hand, beendet, alt].map { |p| p.reload.clubs.deep_dup }

      out, = run_task(dry_run: false)
      assert_match(/Umgestellt: 0 Freigaben/, out)
      assert_match(/nicht auf dem regulären Ende.*: 1/, out)
      assert_equal(before, [hand, beendet, alt].map { |p| p.reload.clubs })
    end
  end
end
