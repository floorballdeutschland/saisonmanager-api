require 'test_helper'

# Über welchen Streamschlüssel ein Spiel läuft (#877). Die Beispiele im Issue
# stammen vom Pokalwochenende 31.10./01.11.2026.
class GameStreamKeyTest < ActiveSupport::TestCase
  setup do
    create(:setting)
    @go = create(:game_operation)
    @arena = create(:arena)
    @bonn = create(:club, name: 'SSF Bonn')
    @fbl = create(:league, :current_season, game_operation: @go, name: '1. FBL Herren')
    @fbl2 = create(:league, :current_season, game_operation: @go, name: '2. FBL Herren', league_class_id: '2fbl')
    @damen = create(:league, :current_season, game_operation: @go, name: '1. FBL Damen', female: true)
    @pokal = create(:league, :current_season, game_operation: @go, name: 'FD-Pokal Herren',
                                              league_modus: 'cup', league_class_id: nil)
    @bonn1 = create(:team, league: @fbl, club: @bonn, name: 'Dragons Bonn', stream_key: 'key-bonn-1')
    @bonn2 = create(:team, league: @fbl2, club: @bonn, name: 'Dragons Bonn II', stream_key: 'key-bonn-2')
    @gast = create(:team, league: @fbl2, club: create(:club), name: 'Gast')
    @pokaltag = spieltag(@pokal, @bonn)
  end

  def spieltag(league, club, date: '2026-10-31')
    GameDay.create!(league:, arena: @arena, club:, number: 1, date:)
  end

  def spiel(game_day, home, guest, start_time = '14:00', **attrs)
    Game.create!(game_day:, home_team: home, guest_team: guest, start_time:, forfait: 0,
                 overtime: false, legacy: false, events: [], players: { 'home' => [], 'guest' => [] }, **attrs)
  end

  # --- Ligaspieltag ------------------------------------------------------------

  test 'Ligaspieltag: der Schlüssel der ausrichtenden Mannschaft, wie bisher' do
    ligatag = spieltag(@fbl2, @bonn)
    ergebnis = GameStreamKey.for(spiel(ligatag, @bonn2, @gast))

    assert_equal 'key-bonn-2', ergebnis.key
    assert_equal 'liga', ergebnis.source
  end

  test 'Ligaspieltag ohne eigenen Schlüssel greift NICHT auf eine andere Mannschaft des Vereins zurück' do
    @bonn2.update!(stream_key: nil)
    ligatag = spieltag(@fbl2, @bonn)
    ergebnis = GameStreamKey.for(spiel(ligatag, @bonn2, @gast))

    assert_nil ergebnis.key
    assert_equal 'host_without_key', ergebnis.reason
  end

  # --- Pokal -------------------------------------------------------------------

  test 'Pokal: jedes Spiel des Ausrichters läuft über den Schlüssel seines spielenden Teams' do
    spiel38 = spiel(@pokaltag, @bonn1, @gast, '14:00')
    spiel44 = spiel(@pokaltag, @gast, @bonn2, '17:00')

    assert_equal 'key-bonn-1', GameStreamKey.for(spiel38).key
    assert_equal 'key-bonn-2', GameStreamKey.for(spiel44).key
    assert_equal 'team', GameStreamKey.for(spiel44).source
  end

  test 'Pokal: spielendes Team ohne Schlüssel, genau ein anderer im Verein → dieser' do
    @bonn1.update!(stream_key: nil)
    bonn3 = create(:team, league: @fbl2, club: @bonn, name: 'Dragons Bonn III')

    ergebnis = GameStreamKey.for(spiel(@pokaltag, bonn3, @gast))

    assert_equal 'key-bonn-2', ergebnis.key
    assert_equal 'verein', ergebnis.source
  end

  test 'Pokal: mehrere Schlüssel im Verein → Auswahl nötig, gewählter wird genutzt' do
    bonn3 = create(:team, league: @fbl2, club: @bonn, name: 'Dragons Bonn III')
    partie = spiel(@pokaltag, bonn3, @gast)

    offen = GameStreamKey.for(partie)
    assert offen.choice_required?
    assert_nil offen.key
    assert_equal [@bonn1, @bonn2].map(&:id).sort, offen.options.map(&:id).sort

    partie.update_columns(stream_key_team_id: @bonn2.id)
    gewaehlt = GameStreamKey.for(partie)
    assert_equal 'key-bonn-2', gewaehlt.key
    assert_equal 'auswahl', gewaehlt.source
  end

  test 'Pokal: Spielgemeinschaft bietet die Schlüssel aller beteiligten Vereine an' do
    grimma = create(:club, name: 'Grimma')
    leipzig = create(:club, name: 'SSC Leipzig')
    sg = create(:team, league: @fbl2, club: leipzig, name: 'MFBC Leipzig/Grimma',
                       syndicate: true, syndicate_clubs: [leipzig.id, grimma.id])
    create(:team, league: @fbl, club: leipzig, name: 'MFBC Leipzig', stream_key: 'key-leipzig')
    create(:team, league: @damen, club: grimma, name: 'Grimma Damen', stream_key: 'key-grimma')
    tag = spieltag(@pokal, leipzig)

    ergebnis = GameStreamKey.for(spiel(tag, sg, @gast))

    assert ergebnis.choice_required?
    assert_equal %w[key-grimma key-leipzig], ergebnis.options.map(&:stream_key).sort
  end

  test 'Pokal: Ausrichter ohne Schlüssel, nur der Gast hat einen → kein Stream' do
    mittelnkirchen = create(:club)
    heim = create(:team, league: @fbl2, club: mittelnkirchen)
    tag = spieltag(@pokal, mittelnkirchen)

    ergebnis = GameStreamKey.for(spiel(tag, heim, @bonn1))

    assert_nil ergebnis.key
    assert_equal 'host_without_key', ergebnis.reason
    assert_match(/keine Übertragung nötig/, ergebnis.reason_text)
  end

  test 'Schlüssel einer Vorsaison zählen nicht' do
    @bonn1.update!(stream_key: nil)
    @bonn2.update!(stream_key: nil)
    alt = create(:league, :previous_season, game_operation: @go)
    create(:team, league: alt, club: @bonn, stream_key: 'key-alt')

    ergebnis = GameStreamKey.for(spiel(@pokaltag, @bonn1, @gast))

    assert_equal 'host_without_key', ergebnis.reason
  end

  test 'Pokalliga mit eigenem Pokalteam des Ausrichters: Spiel seiner Ligamannschaft nutzt deren Schluessel' do
    bonn_pokal = create(:team, league: @pokal, club: @bonn, name: 'Bonn Pokalteam')
    pokalgast = create(:team, league: @pokal, club: create(:club))

    assert_equal 'key-bonn-1', GameStreamKey.for(spiel(@pokaltag, @bonn1, pokalgast)).key
    reines_pokalspiel = GameStreamKey.for(spiel(@pokaltag, bonn_pokal, pokalgast, '16:00'))
    assert_nil reines_pokalspiel.key, 'zwei reine Pokalteams: Ligapfad, das Pokalteam hat keinen Schluessel'
    assert_equal 'host_without_key', reines_pokalspiel.reason
  end

  test 'Ligaspieltag mit neutralem Ausrichter bleibt ohne Schluessel' do
    ligatag = spieltag(@fbl2, @bonn)
    @bonn2.update!(league: @fbl)
    heim = create(:team, league: @fbl2, club: create(:club))
    gast = create(:team, league: @fbl2, club: create(:club))

    ergebnis = GameStreamKey.for(spiel(ligatag, heim, gast))

    assert_nil ergebnis.key
    assert_equal 'host_without_key', ergebnis.reason
  end

  test 'games_using findet die Pokalspiele eines Schlüssels, nicht die des anderen' do
    spiel38 = spiel(@pokaltag, @bonn1, @gast, '14:00')
    spiel(@pokaltag, @gast, @bonn2, '17:00')

    assert_equal [spiel38.id], GameStreamKey.games_using([@bonn1], [Date.new(2026, 10, 31)]).map(&:id)
  end
end
