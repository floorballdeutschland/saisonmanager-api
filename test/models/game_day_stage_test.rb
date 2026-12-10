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

  # #1034: API-Nutzer brauchen die Phase je Spiel, ohne jeden Spieltag einzeln
  # abzufragen und ohne am Wortlaut des Titels zu hängen.
  test 'der Spielplan nennt Phase und Titel je Spiel' do
    finale = create(:game, game_day: spieltag(4, stage: 'final'))
    regulaer = create(:game, game_day: spieltag(1))

    items = @league.reload.schedule.index_by { |i| i[:game_id] }

    assert_equal 'final', items[finale.id][:stage]
    assert_equal 'Finale', items[finale.id][:game_day_title]
    assert_nil items[regulaer.id][:stage]
    assert_equal '1. Spieltag', items[regulaer.id][:game_day_title]
  end

  test 'die Spielseite nennt die Phase zusätzlich roh' do
    game = create(:game, game_day: spieltag(3, stage: 'semifinal'))

    assert_equal({ game_day_number: 3, title: 'Halbfinale', stage: 'semifinal' }, game.full_hash[:game_day])
  end

  # Der Titel liest game_day.league. Über League#games kommt die Liga per
  # Inverse der Assoziation mit; ein Umbau auf GameDay.where(...) hätte sonst
  # eine Liga-Abfrage je Spieltag zur Folge.
  #
  # Spieltage ohne Phase gehören dazu: Bekäme game_day_title dort nil statt
  # '', fragte es die Phasen der Liga je Spiel nach (League#game_day_stages).
  test 'der Spielplan fragt Liga und Phasen nicht je Spieltag nach' do
    create(:game, game_day: spieltag(1, stage: 'round'))
    3.times { |i| create(:game, game_day: spieltag(i + 2)) }
    league = League.find(@league.id)

    queries = Hash.new { |h, k| h[k] = [] }
    callback = lambda do |*, payload|
      %w[leagues game_days].each { |t| queries[t] << payload[:sql] if payload[:sql].include?(%(FROM "#{t}")) }
    end
    ActiveSupport::Notifications.subscribed(callback, 'sql.active_record') { league.schedule }

    assert_operator queries['leagues'].size, :<=, 1, queries['leagues'].join("\n")
    assert_operator queries['game_days'].size, :<=, 1, queries['game_days'].join("\n")
  end

  test 'ein Pokal ohne Phase nennt im Spielplan die feste Zuordnung' do
    pokal = create(:league, league_category_id: '4', league_modus: 'cup')
    game = create(:game, game_day: create(:game_day, league: pokal, number: 4))

    item = pokal.reload.schedule.first

    assert_equal game.id, item[:game_id]
    assert_nil item[:stage]
    assert_equal 'Achtelfinale', item[:game_day_title]
  end

  test 'eine geänderte Phase leert die Spielplan-Caches der Liga' do
    with_real_cache do
      gd = spieltag(2)
      halle_b = spieltag(2)
      fremd = "leagues/#{@league.id + 1}/schedule"
      keys = %W[leagues/#{@league.id}/schedule leagues/#{@league.id}/current_schedule
                leagues/#{@league.id}/game_day_schedule/2]
      (keys + [fremd]).each { |k| Rails.cache.write(k, :alt) }

      gd.update!(stage: 'quarterfinal')

      keys.each { |k| assert_nil Rails.cache.read(k), k }
      assert_equal :alt, Rails.cache.read(fremd)
      assert_equal 'quarterfinal', halle_b.reload.stage
    end
  end

  test 'eine Umnummerierung leert auch den Spieltag-Schedule der alten Nummer' do
    with_real_cache do
      gd = spieltag(5)
      %w[5 6].each { |n| Rails.cache.write("leagues/#{@league.id}/game_day_schedule/#{n}", :alt) }

      gd.update!(number: 6)

      %w[5 6].each { |n| assert_nil Rails.cache.read("leagues/#{@league.id}/game_day_schedule/#{n}"), n }
    end
  end
end
