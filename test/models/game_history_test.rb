require 'test_helper'

# #921: Änderungshistorie für Spieltage und die Stammdaten von Spielen.
class GameHistoryTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
    @league = create(:league, league_modus: 'playoff')
  end

  test 'eine Änderung an Ausrichter, Halle oder Datum steht mit Bearbeiter in der Historie' do
    game_day = create(:game_day, league: @league)
    alter_verein = game_day.club_id

    PaperTrail.request(whodunnit: '42') do
      game_day.update!(club: create(:club), date: '2026-02-01')
    end

    version = game_day.versions.last
    assert_equal 'update', version.event
    assert_equal '42', version.whodunnit
    assert_equal alter_verein, version.reify.club_id
    assert_equal '2026-01-15', version.reify.date
  end

  test 'Erinnerungsstempel am Spieltag erzeugen keine Version' do
    game_day = create(:game_day, league: @league)

    assert_no_difference -> { game_day.versions.count } do
      game_day.update!(host_notified_at: Time.current, scan_reminder_attempts: 1)
    end
  end

  test 'die Angleichung der Phase steht bei jedem Geschwister in der Historie' do
    halle_a = create(:game_day, league: @league, number: 4)
    halle_b = create(:game_day, league: @league, number: 4)

    PaperTrail.request(whodunnit: '7') do
      halle_a.update!(stage: 'quarterfinal')
    end

    assert_equal 'quarterfinal', halle_b.reload.stage
    version = halle_b.versions.last
    assert_equal '7', version.whodunnit
    assert_nil version.reify.stage
    assert_equal 1, halle_b.versions.where(event: 'update').count
  end

  # Altbestand: `date` ist eine Textspalte und nicht überall im Format
  # JJJJ-MM-TT, das die Validierung heute verlangt.
  test 'die Angleichung scheitert nicht an einem Geschwister mit Altlasten' do
    halle_a = create(:game_day, league: @league, number: 4)
    halle_b = create(:game_day, league: @league, number: 4)
    halle_b.update_column(:date, '15.01.2026')

    halle_a.update!(stage: 'final')

    assert_equal 'final', halle_b.reload.stage
  end

  test 'Stammdaten eines Spiels stehen in der Historie, ohne Spielbericht' do
    game = create(:game, game_day: create(:game_day, league: @league), start_time: '18:00',
                         events: [{ 'type' => 'Ereignis-Merkmal' }], record_comment: 'Bemerkung')

    PaperTrail.request(whodunnit: '5') do
      game.update!(start_time: '19:30')
    end

    version = game.versions.last
    assert_equal '5', version.whodunnit
    assert_equal '18:00', version.reify.start_time
    assert_not_includes version.object, 'Bemerkung'
    assert_not_includes version.object, 'Ereignis-Merkmal'
  end

  test 'Eintragungen im Spielbericht erzeugen keine Version' do
    game = create(:game, game_day: create(:game_day, league: @league))

    assert_no_difference -> { game.versions.count } do
      game.update!(events: [{ 'type' => 'goal' }], referee1_string: '123 Muster, Max', started: true)
    end
  end
end
