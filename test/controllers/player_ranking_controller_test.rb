require 'test_helper'

# feedback#81: Scorer-Rangliste ueber Ligen und Saisons und Spielersuche, nur
# fuer API-Schluessel mit dem Zusatzpaket detailed_stats.
class PlayerRankingControllerTest < ActionDispatch::IntegrationTest
  API_KEY = 'test-key-for-smoke-tests'.freeze # test/fixtures/api_keys.yml, alle Pakete

  setup do
    create(:setting, current_season_id: '18')
    @go = create(:game_operation)
    @other_go = create(:game_operation)

    @anna = create(:player, first_name: 'Anna', last_name: 'Müller')
    @berta = create(:player, first_name: 'Berta', last_name: 'Schulz')
    @carl = create(:player, first_name: 'Carl', last_name: 'Jugend')

    # Vorsaison: Anna 2 Tore, Berta 1 Tor und 1 Vorlage
    old_league = create(:league, game_operation: @go, season_id: '17', enable_scorer: true,
                                 female: true, field_size: 'GF', name: 'Damen 17')
    play(old_league, goals: [[7, 9], [7, nil], [9, nil]])

    # Laufende Saison: Anna 1 Tor und 1 Vorlage, Berta 3 Tore
    league = create(:league, game_operation: @go, season_id: '18', enable_scorer: true,
                             female: true, field_size: 'GF', name: 'Damen 18')
    play(league, goals: [[9, nil], [9, nil], [9, 7], [7, nil]])

    # Jugendliga ohne Scorerliste: zaehlt nirgends mit.
    youth = create(:league, game_operation: @go, season_id: '18', enable_scorer: false, name: 'U13')
    play(youth, goals: [[11, nil], [11, nil], [11, nil], [11, nil], [11, nil]], numbers: { 11 => @carl })

    # Anderer Spielbetrieb, Kleinfeld, Herren: Anna 2 Tore.
    kf = create(:league, game_operation: @other_go, season_id: '18', enable_scorer: true,
                         female: false, field_size: 'KF', name: 'KF Herren')
    play(kf, goals: [[7, nil], [7, nil]], numbers: { 7 => @anna })
  end

  # goals: [[torschuetze, vorlage], ...] als Trikotnummern der Heimmannschaft.
  def play(league, goals:, numbers: { 7 => @anna, 9 => @berta })
    game_day = create(:game_day, league:)
    events = goals.each_with_index.map do |(scorer, assist), i|
      { 'period' => 1, 'home_goals' => i + 1, 'guest_goals' => 0, 'home_number' => scorer,
        'home_assist' => assist, 'row' => i + 1 }.compact
    end
    lineup = numbers.map do |number, player|
      { 'player_id' => player.id, 'player_firstname' => player.first_name,
        'player_name' => player.last_name, 'trikot_number' => number }
    end
    Game.create!(game_day:, home_team: create(:team, league:), guest_team: create(:team, league:),
                 started: true, ended: true, forfait: 0, overtime: false, legacy: false,
                 events:, players: { 'home' => lineup, 'guest' => [] })
  end

  def ranking(params = {})
    get '/api/v2/scorer_ranking', params:, headers: { 'X-Api-Key' => API_KEY }
    assert_response :success
    response.parsed_body
  end

  def entry_for(body, player)
    body['entries'].find { |e| e['player_id'] == player.id }
  end

  test 'ohne Schluessel gibt es nichts' do
    get '/api/v2/scorer_ranking'
    assert_response :unauthorized
  end

  test 'die anonyme Website-Sitzung kommt nicht durch, obwohl sie sonst jedes Paket hat' do
    post '/api/v2/public_session'
    get '/api/v2/scorer_ranking'
    assert_response :forbidden

    get '/api/v2/players/search', params: { q: 'Anna' }
    assert_response :forbidden
  end

  test 'ein Schluessel ohne detailed_stats wird abgewiesen' do
    raw_key, = ApiKey.generate(name: 'Ohne Paket', rate_limit: 60)
    get '/api/v2/scorer_ranking', headers: { 'X-Api-Key' => raw_key }
    assert_response :forbidden

    ApiKey.find_by(name: 'Ohne Paket').update!(features: %w[detailed_stats])
    get '/api/v2/scorer_ranking', headers: { 'X-Api-Key' => raw_key }
    assert_response :success
  end

  test 'ohne Saison zaehlt die Laufbahn ueber Ligen und Saisons' do
    body = ranking

    anna = entry_for(body, @anna)
    # 2 + 1 Tore (Damen 17/18) + 2 Tore (KF), 1 Vorlage
    assert_equal 5, anna['goals']
    assert_equal 1, anna['assists']
    assert_equal 3, anna['games']
    assert_equal 6, anna['points']
    assert_equal 18, anna['last_season_id']
    assert_nil anna['teams']
  end

  test 'eine Liga ohne Scorerliste zaehlt nicht mit' do
    body = ranking

    assert_nil entry_for(body, @carl)
    assert_equal 2, body['total']
  end

  test 'Saisonfilter liefert die Mannschaften und Ligen dieser Saison' do
    body = ranking(season_id: 18)

    berta = entry_for(body, @berta)
    assert_equal 3, berta['goals']
    assert_equal(['Damen 18'], berta['teams'].map { |t| t['league_name'] })
    assert_equal 18, body['season_id']
  end

  test 'Filter nach Spielbetrieb, Geschlecht und Feldgroesse' do
    assert_equal([@anna.id], ranking(game_operation_id: @other_go.id)['entries'].map { |e| e['player_id'] })
    assert_equal([@anna.id], ranking(field_size: 'kf')['entries'].map { |e| e['player_id'] })
    assert_equal([@anna.id], ranking(female: 'false')['entries'].map { |e| e['player_id'] })

    female = ranking(female: 'true')
    assert_equal 3, entry_for(female, @anna)['goals']
  end

  test 'Sortierung nach Toren, Vorlagen und Punkten' do
    # Saison 17: Anna 2 Tore, Berta 1 Tor und 1 Vorlage, beide 2 Punkte.
    by_goals = ranking(season_id: 17, sort: 'goals')['entries']
    assert_equal([@anna.id, @berta.id], by_goals.map { |e| e['player_id'] })
    assert_equal([1, 2], by_goals.map { |e| e['position'] })

    by_assists = ranking(season_id: 17, sort: 'assists')['entries']
    assert_equal([@berta.id, @anna.id], by_assists.map { |e| e['player_id'] })

    # Punktgleich: mehr Tore zuerst, eigener Platz.
    by_points = ranking(season_id: 17)['entries']
    assert_equal([@anna.id, @berta.id], by_points.map { |e| e['player_id'] })
    assert_equal([1, 2], by_points.map { |e| e['position'] })
  end

  test 'gleiche Werte teilen sich den Platz' do
    league = create(:league, game_operation: @go, season_id: '16', enable_scorer: true)
    play(league, goals: [[7, nil], [9, nil]])

    assert_equal([1, 1], ranking(season_id: 16)['entries'].map { |e| e['position'] })
  end

  test 'Blaettern' do
    body = ranking(per_page: 1, page: 2)

    assert_equal 2, body['total']
    assert_equal 1, body['entries'].size
    assert_equal 2, body['entries'].first['position']
  end

  test 'Suche findet ueber Teile des Namens, ohne Akzente und Grossschreibung' do
    get '/api/v2/players/search', params: { q: 'anna mull' }, headers: { 'X-Api-Key' => API_KEY }
    assert_response :success

    hit = response.parsed_body.sole
    assert_equal @anna.id, hit['player_id']
    assert_equal 'Müller', hit['last_name']
    assert_equal 18, hit['last_season_id']
    assert_equal 'Saison 2025/26', hit['last_season_name']
    assert_includes ['Damen 18', 'KF Herren'], hit['last_team']['league_name']
  end

  test 'Suche verlangt drei Zeichen' do
    get '/api/v2/players/search', params: { q: 'an' }, headers: { 'X-Api-Key' => API_KEY }
    assert_response :bad_request
  end

  test 'ein ausgeblendeter Nachname ist weder sichtbar noch suchbar' do
    @berta.update!(public_last_name_hidden_at: Time.current)
    PublicPlayerNames.flush!
    Current.reset

    get '/api/v2/players/search', params: { q: 'Schulz' }, headers: { 'X-Api-Key' => API_KEY }
    assert_empty response.parsed_body

    get '/api/v2/players/search', params: { q: 'Berta' }, headers: { 'X-Api-Key' => API_KEY }
    assert_equal '', response.parsed_body.sole['last_name']

    assert_equal '', entry_for(ranking, @berta)['last_name']
  end

  test 'Spieler nur aus Ligen ohne Scorerliste sind nicht auffindbar' do
    get '/api/v2/players/search', params: { q: 'Jugend' }, headers: { 'X-Api-Key' => API_KEY }
    assert_empty response.parsed_body
  end
end
