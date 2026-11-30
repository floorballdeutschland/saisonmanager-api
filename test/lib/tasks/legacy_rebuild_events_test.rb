require 'test_helper'
require 'rake'

# lib/tasks/legacy_rebuild_events.rake (#936)
class LegacyRebuildEventsTest < ActiveSupport::TestCase
  # 2:1, Heimstrafe mit 0:0 aus dem Altsystem, dann Gasttor zum 2:2.
  ROWS = [
    [1, 1, 10, 0, 1, '05:00', 1, 0, 0, 0, 0, 0],
    [2, 2, 11, 0, 1, '10:00', 2, 0, 0, 0, 0, 0],
    [3, 3, 0, 0, 2, '25:00', 2, 1, 0, 0, 7, 0],
    [4, 4, 5, 0, 2, '30:00', 0, 0, 1, 0, 0, 0],
    [5, 5, 0, 0, 3, '50:00', 2, 2, 0, 0, 9, 8],
    [6, 6, 0, 0, 3, '58:00', 0, 0, 1, 0, 4, 0]
  ].map do |cols|
    %w[id_ereignis zeile nr_team1 ass_team1 periode zeit tore_team1 tore_team2
       id_strafe id_strafcode nr_team2 ass_team2].zip(cols).to_h.merge('id_begegnung' => 4711)
  end

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    @task = Rake::Task['legacy:rebuild_events']
    create(:setting)
    league = create(:league, season_id: '5')
    game_day = GameDay.create!(league:, number: 1, date: '2014-01-11')
    # So stand es nach dem alten Import: ohne row, 0:0 an den Strafen, das 2:2
    # als Heimtor ohne Nummer.
    alt = ROWS.map do |r|
      { 'id' => r['id_ereignis'], 'period' => r['periode'], 'time' => r['zeit'],
        'home_goals' => r['tore_team1'], 'guest_goals' => r['tore_team2'],
        'event_team' => if r['id_ereignis'] == 5
                          'home'
                        else
                          (r['nr_team1'].positive? ? 'home' : 'guest')
                        end,
        'event_type' => r['id_strafe'].positive? ? 'penalty' : 'goal' }
    end
    @game = Game.create!(game_day:, legacy: true, legacy_ref: 'G:fvd:2013_2014:4711', forfait: 0,
                         overtime: false, events: alt, players: { 'home' => [], 'guest' => [] })
    @bundle = Rails.root.join("tmp/legacy_rebuild_test_#{SecureRandom.hex(4)}.json")
    File.write(@bundle, { 'verband' => 'fvd', 'season' => '2013_2014',
                          'leagues' => [{ 'begegnung' => [{ 'id_begegnung' => 4711 },
                                                          { 'id_begegnung' => 4712 }],
                                          'ereignis' => ROWS + [ROWS.first.merge('id_ereignis' => 99,
                                                                                 'id_begegnung' => 9999)] }] }.to_json)
  end

  teardown { FileUtils.rm_f(@bundle) }

  def run_task(env)
    saved = ENV.to_hash.slice(*env.keys)
    env.each { |k, v| ENV[k] = v }
    @task.reenable
    capture_io { @task.invoke }.first
  ensure
    env.each_key { |k| ENV[k] = saved[k] }
  end

  test 'Probelauf berichtet und schreibt nichts' do
    assert_equal [0, 0], @game.result.values_at(:home_goals, :guest_goals), 'Ausgangslage: 0:0 wegen der Strafe'

    out = run_task('BUNDLE' => @bundle.to_s)

    assert_match '0:0', out
    assert_match '2:2', out
    assert_match 'ohne Treffer in der DB: 1', out
    assert_match 'Tore anders zugeordnet: 1', out
    assert_equal [0, 0], @game.reload.result.values_at(:home_goals, :guest_goals)
  end

  test 'ein Spiel ohne Ereignisse in der Quelle wird nie leer ueberschrieben' do
    leer = Game.create!(game_day: @game.game_day, legacy: true, legacy_ref: 'G:fvd:2013_2014:4712', forfait: 0,
                        overtime: false, events: [{ 'id' => 1, 'home_goals' => 1, 'guest_goals' => 0 }],
                        players: { 'home' => [], 'guest' => [] })

    run_task('BUNDLE' => @bundle.to_s, 'WRITE' => '1')

    assert_equal 1, leer.reload.events.size
  end

  test 'WRITE=1 schreibt nur die Ereignisse und korrigiert Ergebnis und Torschuetzen' do
    run_task('BUNDLE' => @bundle.to_s, 'WRITE' => '1')

    @game.reload
    assert_equal [2, 2], @game.result.values_at(:home_goals, :guest_goals)
    ausgleich = @game.events.find { |e| e['id'] == 5 }
    assert_equal 'guest', ausgleich['event_team']
    assert_equal 9, ausgleich['guest_number']
    assert_equal((1..6).to_a, @game.events.map { |e| e['row'] })

    out = run_task('BUNDLE' => @bundle.to_s)
    assert_match 'unverändert: 1', out, 'ein zweiter Lauf findet nichts mehr'
  end
end
