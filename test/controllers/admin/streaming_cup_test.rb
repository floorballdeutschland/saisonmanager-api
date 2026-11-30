require 'test_helper'

module Admin
  # Streaming für Pokalspiele und ligaübergreifende Spiele (#877). Eigene Datei, weil
  # StreamingControllerTest an Metrics/ClassLength stößt.
  class StreamingCupTest < ActionDispatch::IntegrationTest
    setup do
      create(:setting)
      @go = create(:game_operation)
      @arena = create(:arena)
      @bonn = create(:club, name: 'SSF Bonn')
      @fbl = create(:league, :current_season, game_operation: @go, name: '1. FBL Herren')
      @fbl2 = create(:league, :current_season, game_operation: @go, name: '2. FBL Herren', league_class_id: '2fbl')
      @pokal = create(:league, :current_season, game_operation: @go, name: 'FD-Pokal Herren',
                                                league_modus: 'cup', league_class_id: nil)
      @bonn1 = create(:team, league: @fbl, club: @bonn, name: 'Dragons Bonn', stream_key: 'key-bonn-1')
      @bonn2 = create(:team, league: @fbl2, club: @bonn, name: 'Dragons Bonn II', stream_key: 'key-bonn-2')
      @gast = create(:team, league: @fbl2, club: create(:club), name: 'Gast')
      @pokaltag = GameDay.create!(league: @pokal, arena: @arena, club: @bonn, number: 1, date: '2026-10-31')
      login(create(:user, :admin))
    end

    def login(user)
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
      assert_response :success
    end

    def spiel(home, guest, start_time, game_day: @pokaltag)
      Game.create!(game_day:, home_team: home, guest_team: guest, start_time:, forfait: 0,
                   overtime: false, legacy: false, events: [], players: { 'home' => [], 'guest' => [] })
    end

    def liste
      get '/api/v2/admin/streaming/games', params: { from: '2026-10-31', to: '2026-11-01' }
      assert_response :success
      response.parsed_body.index_by { |e| e['id'] }
    end

    test 'Pokalspieltage erscheinen in der Wochenendliste, je Spiel mit eigenem Schlüssel' do
      spiel38 = spiel(@bonn1, @gast, '14:00')
      spiel44 = spiel(@gast, @bonn2, '17:00')

      eintraege = liste

      assert_equal 'key-bonn-1', eintraege[spiel38.id]['stream_key']
      assert_equal 'key-bonn-2', eintraege[spiel44.id]['stream_key']
      assert eintraege[spiel44.id]['streamable']
      assert_equal @bonn2.id, eintraege[spiel44.id]['stream_key_team']['team_id']
    end

    test 'Ausrichter ohne Schlüssel: Spiel erscheint mit Hinweis, anlegen geht nicht' do
      heimverein = create(:club)
      heim = create(:team, league: @fbl2, club: heimverein)
      tag = GameDay.create!(league: @pokal, arena: @arena, club: heimverein, number: 1, date: '2026-11-01')
      partie = spiel(heim, @bonn1, '15:00', game_day: tag)

      eintrag = liste[partie.id]

      assert_not eintrag['streamable']
      assert_match(/keine Übertragung nötig/, eintrag['stream_key_missing_reason'])
    end

    test 'mehrere Schlüssel im Verein: Auswahlfeld, Auswahl wird gespeichert und genutzt' do
      bonn3 = create(:team, league: @fbl2, club: @bonn, name: 'Dragons Bonn III')
      partie = spiel(bonn3, @gast, '14:00')

      eintrag = liste[partie.id]
      assert eintrag['stream_key_choice_required']
      assert_not eintrag['streamable']
      assert_equal 2, eintrag['stream_key_options'].size

      patch "/api/v2/admin/streaming/games/#{partie.id}/stream_key_team", params: { team_id: @bonn2.id }

      assert_response :success
      assert_equal 'key-bonn-2', response.parsed_body['stream_key']
      assert_equal @bonn2.id, partie.reload.stream_key_team_id
    end

    test 'GEGENPROBE: eine Mannschaft außerhalb der Auswahl wird abgewiesen' do
      bonn3 = create(:team, league: @fbl2, club: @bonn, name: 'Dragons Bonn III')
      partie = spiel(bonn3, @gast, '14:00')
      fremd = create(:team, league: @fbl, club: create(:club), stream_key: 'key-fremd')

      patch "/api/v2/admin/streaming/games/#{partie.id}/stream_key_team", params: { team_id: fremd.id }

      assert_response :unprocessable_entity
      assert_nil partie.reload.stream_key_team_id
    end

    test 'warnt bei zeitlicher Überschneidung zweier Spiele über denselben Schlüssel' do
      bonn3 = create(:team, league: @fbl2, club: @bonn, name: 'Dragons Bonn III')
      frueh = spiel(@bonn1, @gast, '14:00')
      spaet = spiel(bonn3, @gast, '15:00')

      eintraege = liste
      option = eintraege[spaet.id]['stream_key_options'].find { |o| o['team_id'] == @bonn1.id }
      assert_equal [frueh.id], option['conflicts'], 'die Auswahl warnt vor dem belegten Schlüssel'

      patch "/api/v2/admin/streaming/games/#{spaet.id}/stream_key_team", params: { team_id: @bonn1.id }
      assert_equal [spaet.id], liste[frueh.id]['stream_key_conflicts']
      assert_equal [frueh.id], liste[spaet.id]['stream_key_conflicts']
    end

    test 'GEGENPROBE: genug Abstand ist keine Überschneidung' do
      frueh = spiel(@bonn1, @gast, '12:00')
      spaet = spiel(@bonn1, create(:team, league: @fbl, club: create(:club)), '16:00')

      eintraege = liste

      assert_empty eintraege[frueh.id]['stream_key_conflicts']
      assert_empty eintraege[spaet.id]['stream_key_conflicts']
    end

    test 'das Melden der Übertragung hält den genutzten Schlüssel am Spiel fest' do
      bonn3 = create(:team, league: @fbl2, club: @bonn)
      @bonn2.update!(stream_key: nil)
      partie = spiel(bonn3, @gast, '14:00')

      post "/api/v2/admin/streaming/games/#{partie.id}/broadcast", params: { broadcast_id: 'bc-77' }

      assert_response :created
      assert_equal @bonn1.id, partie.reload.stream_key_team_id
      assert_equal 'key-bonn-1', response.parsed_body['stream_key']
    end

    test 'GEGENPROBE: bei laufender Uebertragung laesst sich der Schluessel nicht mehr wechseln' do
      bonn3 = create(:team, league: @fbl2, club: @bonn, name: 'Dragons Bonn III')
      partie = spiel(bonn3, @gast, '14:00')
      partie.update_columns(stream_key_team_id: @bonn1.id)
      StreamBroadcast.create!(broadcast_id: 'bc-laeuft', game_id: partie.id)

      patch "/api/v2/admin/streaming/games/#{partie.id}/stream_key_team", params: { team_id: @bonn2.id }

      assert_response :conflict
      assert_equal @bonn1.id, partie.reload.stream_key_team_id
    end

    test 'festgehalten wird der Schluessel, an den der Browser gebunden hat' do
      bonn3 = create(:team, league: @fbl2, club: @bonn, name: 'Dragons Bonn III')
      partie = spiel(bonn3, @gast, '14:00')
      # Inzwischen hat jemand in einer anderen Sitzung auf Bonn II umgestellt.
      partie.update_columns(stream_key_team_id: @bonn2.id)

      post "/api/v2/admin/streaming/games/#{partie.id}/broadcast",
           params: { broadcast_id: 'bc-79', stream_key_team_id: @bonn1.id }

      assert_response :created
      assert_equal @bonn1.id, partie.reload.stream_key_team_id
    end

    test 'ein gebundenes Team ausserhalb der Auswahl wird nicht festgehalten, auch kein Ersatz' do
      bonn3 = create(:team, league: @fbl2, club: @bonn)
      @bonn2.update!(stream_key: nil)
      partie = spiel(bonn3, @gast, '14:00')
      fremd = create(:team, league: @fbl, club: create(:club), stream_key: 'key-fremd')

      post "/api/v2/admin/streaming/games/#{partie.id}/broadcast",
           params: { broadcast_id: 'bc-80', stream_key_team_id: fremd.id }

      assert_response :created
      assert_nil partie.reload.stream_key_team_id
    end

    test 'reine Ligaspiele des Ausrichters gelten untereinander nicht als Ueberschneidung' do
      ligatag = GameDay.create!(league: @fbl2, arena: @arena, club: @bonn, number: 2, date: '2026-10-31')
      a = spiel(@bonn2, @gast, '13:00', game_day: ligatag)
      b = spiel(@gast, @bonn2, '14:00', game_day: ligatag)

      eintraege = liste

      assert_empty eintraege[a.id]['stream_key_conflicts']
      assert_empty eintraege[b.id]['stream_key_conflicts']
    end

    test 'Ligaspieltage bleiben unverändert und speichern keine Auswahl' do
      ligatag = GameDay.create!(league: @fbl2, arena: @arena, club: @bonn, number: 1, date: '2026-10-31')
      partie = spiel(@bonn2, @gast, '18:00', game_day: ligatag)

      post "/api/v2/admin/streaming/games/#{partie.id}/broadcast", params: { broadcast_id: 'bc-78' }

      assert_equal 'key-bonn-2', response.parsed_body['stream_key']
      assert_equal 'liga', response.parsed_body['stream_key_source']
      assert_nil partie.reload.stream_key_team_id
    end
  end
end
