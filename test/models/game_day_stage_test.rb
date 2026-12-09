require 'test_helper'

# Phase je Spieltag (#1007): beschriftet die Reiter statt „N. Spieltag“ und
# gilt je Spieltagsnummer einer Liga.
class GameDayStageTest < ActiveSupport::TestCase
  setup do
    create(:setting)
    @league = create(:league, league_modus: 'playoff')
  end

  def spieltag(number, stage: nil)
    create(:game_day, league: @league, number:, stage:)
  end

  def titel(league = @league)
    league.reload.game_day_titles.to_h { |t| [t[:game_day_number], t[:title]] }
  end

  test 'die Phase beschriftet den Reiter, Runde hängt die Nummer an' do
    spieltag(1, stage: 'round')
    spieltag(2, stage: 'quarterfinal')
    spieltag(3, stage: 'semifinal')
    spieltag(4, stage: 'final')
    spieltag(5)

    assert_equal({ 1 => 'Runde 1', 2 => 'Viertelfinale', 3 => 'Halbfinale', 4 => 'Finale', 5 => '5. Spieltag' }, titel)
  end

  # Damen-Pokal: steigt später ein, sein erster Spieltag ist das Achtelfinale.
  test 'der erste Spieltag kann das Achtelfinale sein' do
    spieltag(1, stage: 'round_of_16')

    assert_equal({ 1 => 'Achtelfinale' }, titel)
  end

  test 'unbekannte Phase wird abgewiesen, leere wird zu nil' do
    assert_not build(:game_day, league: @league, stage: 'viertelfinale').valid?
    assert_nil spieltag(1, stage: '').stage
  end

  # Viertelfinale in zwei Hallen: zwei Spieltage mit derselben Nummer.
  test 'die Phase gilt für alle Spieltage derselben Nummer' do
    halle_a = spieltag(2)
    halle_b = spieltag(2)
    andere_liga = create(:game_day, number: 2)

    halle_a.update!(stage: 'quarterfinal')
    assert_equal 'quarterfinal', halle_b.reload.stage
    assert_nil andere_liga.reload.stage

    halle_b.update!(stage: nil)
    assert_nil halle_a.reload.stage
  end

  test 'ein neuer Spieltag übernimmt die Phase seiner Nummer' do
    spieltag(3, stage: 'semifinal')

    assert_equal 'semifinal', spieltag(3).stage
  end

  test 'wer die Nummer wechselt, übernimmt die Phase der neuen Nummer' do
    spieltag(4, stage: 'final')
    wechsler = spieltag(3)

    wechsler.update!(number: 4)

    assert_equal 'final', wechsler.reload.stage
  end

  # Nachtrag zu #1007: Die Zielnummer gibt die Phase vor, der umgezogene
  # Spieltag überschreibt sie nicht.
  test 'wer die Nummer wechselt, überschreibt die Phase der neuen Nummer nicht' do
    achtelfinale = spieltag(4, stage: 'round_of_16')
    wechsler = spieltag(5, stage: 'quarterfinal')

    wechsler.update!(number: 4)

    assert_equal 'round_of_16', wechsler.reload.stage
    assert_equal 'round_of_16', achtelfinale.reload.stage
  end

  test 'ändert jemand Nummer und Phase zugleich, gilt die neue Phase für alle' do
    achtelfinale = spieltag(4, stage: 'round_of_16')
    wechsler = spieltag(5, stage: 'quarterfinal')

    wechsler.update!(number: 4, stage: 'semifinal')

    assert_equal 'semifinal', wechsler.reload.stage
    assert_equal 'semifinal', achtelfinale.reload.stage
  end

  test 'hat die neue Nummer keine Phase, bringt der Spieltag seine mit' do
    ohne = spieltag(6)
    wechsler = spieltag(5, stage: 'quarterfinal')

    wechsler.update!(number: 6)

    assert_equal 'quarterfinal', wechsler.reload.stage
    assert_equal 'quarterfinal', ohne.reload.stage
  end

  test 'ein neuer Spieltag mit eigener Phase setzt sie für seine Nummer' do
    halle_a = spieltag(7, stage: 'semifinal')
    spieltag(7, stage: 'final')

    assert_equal 'final', halle_a.reload.stage
  end

  test 'die Spielseite und der Kalendertitel nennen die Phase' do
    gd = spieltag(4, stage: 'final')

    assert_equal 'Finale', @league.game_day_title(4)
    assert_equal({ game_day_number: 4, title: 'Finale' }, @league.game_day_title_hash(4, stage: gd.stage))
  end

  # Die alte feste Zuordnung bleibt Rückfall für Pokale ohne Phase.
  test 'ein Pokal ohne Phase nutzt die feste Zuordnung, jetzt mit Achtelfinale' do
    pokal = create(:league, league_category_id: '4', league_modus: 'cup')
    create(:game_day, league: pokal, number: 4)
    create(:game_day, league: pokal, number: 7)
    create(:game_day, league: pokal, number: 8, stage: 'final')

    assert_equal({ 4 => 'Achtelfinale', 7 => 'Finale', 8 => 'Finale' }, titel(pokal))
  end

  # Kategorie 3 heißt heute „Halbfeld“. Eine neue Liga dort ist kein Pokal und
  # hätte bis #1007 trotzdem „Runde 1“ und ab dem vierten Spieltag
  # „Achtelfinale“ geheißen.
  test 'eine Halbfeld-Liga heißt wieder N. Spieltag' do
    halbfeld = create(:league, league_category_id: '3', league_modus: 'league')
    create(:game_day, league: halbfeld, number: 1)
    create(:game_day, league: halbfeld, number: 4)

    assert_equal({ 1 => '1. Spieltag', 4 => '4. Spieltag' }, titel(halbfeld))
  end

  test 'eine Altliga der Kategorie 3 bleibt Pokal' do
    alt = create(:league, league_category_id: '3', legacy_league: true, league_modus: nil)
    create(:game_day, league: alt, number: 5)

    assert_equal({ 5 => 'Viertelfinale' }, titel(alt))
  end
end
