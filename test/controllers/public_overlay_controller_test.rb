require 'test_helper'

# Datenquelle der Livestream-Overlays. Der Zugang läuft allein über das
# Spieltags-Token und hebt dabei die Zehn-Minuten-Verzögerung auf, die für
# API-Schlüssel gilt. Beides gehört festgenagelt: dass frische Ereignisse
# durchkommen, und dass es ohne gültiges Token nichts gibt.
class PublicOverlayControllerTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting)
    @user = create(:user, :admin)
    @sa = create(:state_association)
    @go = create(:game_operation, state_association_id: @sa.id)
    @league = create(:league, game_operation: @go)
    @game_day = create(:game_day, league: @league)
    @home = create(:team, league: @league, name: 'Heimverein')
    @guest = create(:team, league: @league, name: 'Gastverein')

    @game = create(:game,
                   game_day: @game_day,
                   home_team: @home,
                   guest_team: @guest,
                   start_time: '18:00',
                   started: true,
                   ended: false,
                   ingame_status: 'period2',
                   record_created_at: 1.hour.ago,
                   players: {
                     'home' => [
                       { 'trikot_number' => 17, 'player_id' => 1, 'player_firstname' => 'Max',
                         'player_name' => 'Mustermann', 'goalkeeper' => false },
                       { 'trikot_number' => 9, 'player_id' => 2, 'player_firstname' => 'Erik',
                         'player_name' => 'Beispiel', 'goalkeeper' => false }
                     ],
                     'guest' => []
                   },
                   events: [
                     { 'id' => 1, 'row' => 1, 'period' => 1, 'time' => '05:00',
                       'event_type' => 'goal', 'event_team' => 'home',
                       'home_number' => 17, 'home_assist' => 9,
                       'home_goals' => 1, 'guest_goals' => 0,
                       'added_at' => 30.minutes.ago.to_i },
                     # Gerade eben eingetragen: Genau dieses Ereignis bleibt
                     # einem API-Schlüssel ohne Echtzeit-Freigabe verborgen und
                     # muss dem Overlay-Token trotzdem geliefert werden.
                     { 'id' => 2, 'row' => 2, 'period' => 2, 'time' => '12:34',
                       'event_type' => 'goal', 'event_team' => 'home',
                       'home_number' => 9,
                       'home_goals' => 2, 'guest_goals' => 0,
                       'added_at' => 30.seconds.ago.to_i }
                   ])

    _link, @token = GameDayOverlayLink.generate!(game_day: @game_day, created_by: @user)
  end

  # ── Formkurve ─────────────────────────────────────────────────────────────

  test 'die Formkurve liefert die letzten beendeten Partien beider Mannschaften' do
    # Drei beendete Partien der Heimmannschaft, absteigend im Datum, dazu eine
    # unbeendete, die nicht mitkommen darf.
    fruehe = beendetes_spiel(@home, '2026-09-05', 5, 2)
    spaetere = beendetes_spiel(@home, '2026-09-12', 1, 4, heim: false)
    unbeendet = create(:game, game_day: create(:game_day, league: @league, date: '2026-09-19'),
                              home_team: @home, guest_team: create(:team, league: @league),
                              started: true, ended: false)

    get '/api/v2/public/overlay/form', params: { token: @token }

    assert_response :success
    form = JSON.parse(response.body)['form']

    heim = form['home']
    assert_equal @home.id, heim['id']
    assert_equal 'Heimverein', heim['name']

    ids = heim['games'].map { |g| g['game_id'] }
    assert_not_includes ids, unbeendet.id, 'ein laufendes Spiel gehoert nicht in die Formkurve'
    assert_equal [spaetere.id, fruehe.id], ids, 'neueste Partie zuerst'

    # Auswaertsniederlage 1:4 aus Sicht der Heimmannschaft dieses Spiels.
    assert_equal 'loss', heim['games'].first['outcome']
    assert_equal false, heim['games'].first['home']
    assert_equal 1, heim['games'].first['goals']
    assert_equal 4, heim['games'].first['opponent_goals']

    assert_equal 'win', heim['games'].last['outcome']
    assert form.key?(%(guest)), %(die Gastmannschaft muss im Ergebnis stehen)
    assert_equal [], form['guest']['games'], 'die Gastmannschaft hat noch nichts gespielt'
  end

  test 'ein Unentschieden und ein fehlender Stand werden nicht zur Niederlage' do
    beendetes_spiel(@home, '2026-09-05', 3, 3)
    ohne_stand = create(:game, game_day: create(:game_day, league: @league, date: '2026-09-06'),
                               home_team: @home, guest_team: create(:team, league: @league),
                               started: false, ended: true, events: [])

    get '/api/v2/public/overlay/form', params: { token: @token }

    assert_response :success
    spiele = JSON.parse(response.body)['form']['home']['games']

    assert_equal 'draw', spiele.find { |g| g['goals'] == 3 }['outcome']
    eintrag = spiele.find { |g| g['game_id'] == ohne_stand.id }
    assert_nil eintrag['outcome'], 'ohne Stand keine Aussage'
    assert_nil eintrag['goals']
  end

  test 'die Formkurve nennt hoechstens fuenf Partien' do
    7.times { |i| beendetes_spiel(@home, format('2026-09-%02d', i + 1), 2, 1) }

    get '/api/v2/public/overlay/form', params: { token: @token }

    assert_response :success
    assert_equal 5, JSON.parse(response.body)['form']['home']['games'].size
  end

  test 'das uebertragene Spiel steht nicht in seiner eigenen Formkurve' do
    beendetes_spiel(@home, '2026-09-05', 3, 1)
    @game.update!(ended: true)

    get '/api/v2/public/overlay/form', params: { token: @token }

    assert_response :success
    ids = JSON.parse(response.body)['form']['home']['games'].map { |g| g['game_id'] }
    assert_not_includes ids, @game.id, 'die uebertragene Partie gehoert nicht in ihre eigene Kurve'
    assert_equal 1, ids.size
  end

  test 'die Formkurve zeigt nur Partien derselben Liga' do
    eigene = beendetes_spiel(@home, '2026-09-05', 3, 1)

    # Dieselbe Mannschaft in einer anderen Liga: Ueber cup_leagues behaelt ein
    # Team seine id, `Game.by_team_id` allein wuerde solche Partien mitnehmen.
    fremde_liga = create(:league, game_operation: @go, name: 'Pokal')
    fremder_tag = create(:game_day, league: fremde_liga, date: '2026-09-14')
    fremdes = create(:game, game_day: fremder_tag,
                            home_team: @home,
                            guest_team: create(:team, league: fremde_liga),
                            started: true, ended: true,
                            events: [{ 'row' => 1, 'period' => 1, 'time' => '05:00',
                                       'home_goals' => 9, 'guest_goals' => 0 }])

    get '/api/v2/public/overlay/form', params: { token: @token }

    assert_response :success
    ids = JSON.parse(response.body)['form']['home']['games'].map { |g| g['game_id'] }
    assert_includes ids, eigene.id
    assert_not_includes ids, fremdes.id, 'eine Partie einer anderen Liga gehoert nicht dazu'
  end

  test 'ein beendetes Spiel an einem ligalosen Spieltag laesst die Formkurve nicht abstuerzen' do
    # `game_days.league_id` ist nullable, und `Game#result` greift bei kampflos
    # gewerteten Spielen auf die Liga zu. Nimmt man Ligafilter UND Liga-Join aus
    # `recent_games` heraus, endet dieser Test in
    # `NoMethodError: undefined method forfait_goals for nil` -- nachgestellt.
    ligaloser_tag = create(:game_day, league: @league, date: '2026-09-05')
    create(:game, game_day: ligaloser_tag,
                  home_team: @home,
                  guest_team: create(:team, league: @league),
                  started: true, ended: true, forfait: 1)
    # `belongs_to :league` verlangt die Liga, ein solcher Spieltag entsteht also
    # nur als Altbestand -- deshalb an der Validierung vorbei.
    ligaloser_tag.update_column(:league_id, nil)

    get '/api/v2/public/overlay/form', params: { token: @token }

    assert_response :success
    assert_equal [], JSON.parse(response.body)['form']['home']['games']
  end

  test 'eine einseitige Wertung am gruenen Tisch ist als solche gekennzeichnet' do
    tag = create(:game_day, league: @league, date: '2026-09-05')
    # forfait 2: Heimsieg am gruenen Tisch.
    create(:game, game_day: tag, home_team: @home,
                  guest_team: create(:team, league: @league),
                  started: true, ended: true, forfait: 2)

    get '/api/v2/public/overlay/form', params: { token: @token }

    assert_response :success
    eintrag = JSON.parse(response.body)['form']['home']['games'].first

    assert_equal 'win', eintrag['outcome']
    assert eintrag['forfait'], 'die Wertung am gruenen Tisch muss erkennbar sein'
    assert_equal @league.forfait_goals, eintrag['goals']
  end

  test 'eine beidseitige Wertung ergibt weder Wertung noch Tore' do
    tag = create(:game_day, league: @league, date: '2026-09-05')
    # forfait 3 setzt BEIDE Seiten negativ. Das sind zwei Niederlagen, kein
    # Unentschieden -- und ein "-3:-3" im Bild waere die passende Falschaussage.
    create(:game, game_day: tag, home_team: @home,
                  guest_team: create(:team, league: @league),
                  started: true, ended: true, forfait: 3)

    get '/api/v2/public/overlay/form', params: { token: @token }

    assert_response :success
    eintrag = JSON.parse(response.body)['form']['home']['games'].first

    assert_nil eintrag['outcome'], 'zwei Niederlagen sind kein Unentschieden'
    assert_nil eintrag['goals'], 'ohne Wertung auch keine negativen Tore'
    assert_nil eintrag['opponent_goals']
  end

  test 'ein Sieg nach Verlaengerung ist von einem regulaeren zu unterscheiden' do
    tag = create(:game_day, league: @league, date: '2026-09-05')
    create(:game, game_day: tag, home_team: @home,
                  guest_team: create(:team, league: @league),
                  started: true, ended: true, overtime: true,
                  events: [{ 'row' => 1, 'period' => 1, 'time' => '05:00',
                             'home_goals' => 1, 'guest_goals' => 0 },
                           # Die Liga der Factory spielt HAELFTEN (`periods`
                           # ist nicht 3), dort ist Abschnitt 3 die
                           # Verlaengerung und 4 das Penaltyschiessen.
                           # `result_postfix` entscheidet am LETZTEN Ereignis,
                           # welchen Zusatz es liefert.
                           { 'row' => 2, 'period' => 3, 'time' => '02:00',
                             'home_goals' => 2, 'guest_goals' => 1 }])

    get '/api/v2/public/overlay/form', params: { token: @token }

    assert_response :success
    eintrag = JSON.parse(response.body)['form']['home']['games'].first

    assert_equal 'win', eintrag['outcome']
    assert eintrag['overtime']
    assert_equal 'n.V.', eintrag['postfix']
  end

  # Wie beim Spielplan: Der Test-Store ist :null_store, ein Cache-Fehler waere
  # in der CI also unsichtbar. Der Schluessel der Formkurve haengt an Mannschaft,
  # Liga UND Spiel -- letzteres, weil das uebertragene Spiel aus seiner eigenen
  # Kurve fallen muss. Ohne das Spiel im Schluessel bekaeme ein zweites Spiel
  # desselben Spieltags die Ausnahme des ersten.
  test 'zwei Spiele desselben Spieltags bekommen jeweils ihre eigene Formkurve' do
    zweites_heim = create(:team, league: @league, name: 'Drittverein')
    zweites = create(:game, game_day: @game_day, home_team: zweites_heim,
                            guest_team: @home, start_time: '20:00',
                            started: true, ended: true,
                            events: [{ 'row' => 1, 'period' => 1, 'time' => '05:00',
                                       'home_goals' => 1, 'guest_goals' => 0 }])
    @game.update!(ended: true)

    vorher = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    begin
      get '/api/v2/public/overlay/form', params: { token: @token, game_id: @game.id }
      assert_response :success
      erste = JSON.parse(response.body)['form']['home']['games'].map { |g| g['game_id'] }

      get '/api/v2/public/overlay/form', params: { token: @token, game_id: zweites.id }
      assert_response :success
      # Aus Sicht des zweiten Spiels ist @home die GASTmannschaft.
      zweite = JSON.parse(response.body)['form']['guest']['games'].map { |g| g['game_id'] }

      assert_includes erste, zweites.id, 'das zweite Spiel gehoert in die Kurve des ersten'
      assert_not_includes erste, @game.id
      assert_includes zweite, @game.id, 'und umgekehrt'
      assert_not_includes zweite, zweites.id
    ensure
      Rails.cache = vorher
    end
  end

  test 'die Formkurve braucht ein gueltiges Token' do
    get '/api/v2/public/overlay/form', params: { token: 'gibtesnicht' }

    assert_response :gone
  end

  # ── Nächste Spiele ────────────────────────────────────────────────────────

  test 'die naechsten Spiele kommen nach dem uebertragenen, frueheste zuerst' do
    spaeter = anstehendes_spiel(@home, '2026-02-01', '15:00')
    frueher = anstehendes_spiel(@home, '2026-01-22', '19:00', heim: false)
    selber_tag_danach = anstehendes_spiel(@home, '2026-01-15', '20:00')
    selber_tag_davor = anstehendes_spiel(@home, '2026-01-15', '12:00')
    vorher = anstehendes_spiel(@home, '2026-01-08', '18:00')
    beendet = anstehendes_spiel(@home, '2026-01-29', '18:00')
    beendet.update!(started: true, ended: true)

    get '/api/v2/public/overlay/upcoming', params: { token: @token }

    assert_response :success
    upcoming = JSON.parse(response.body)['upcoming']
    heim = upcoming['home']

    assert_equal @home.id, heim['id']
    ids = heim['games'].map { |g| g['game_id'] }
    assert_equal [selber_tag_danach.id, frueher.id, spaeter.id], ids
    assert_not_includes ids, selber_tag_davor.id, 'am selben Tag zaehlt nur, was danach angepfiffen wird'
    assert_not_includes ids, vorher.id, 'ein frueheres Spiel ist kein naechstes, auch unbeendet nicht'
    assert_not_includes ids, beendet.id
    assert_not_includes ids, @game.id, 'das uebertragene Spiel ist nicht sein eigenes naechstes'

    auswaerts = heim['games'].find { |g| g['game_id'] == frueher.id }
    assert_equal false, auswaerts['home']
    assert_equal '2026-01-22', auswaerts['date']
    assert_equal '19:00', auswaerts['time']
    assert auswaerts['opponent'].present?

    assert_equal [], upcoming['guest']['games'], 'die Gastmannschaft hat nichts angesetzt'
  end

  test 'die naechsten Spiele nennen hoechstens drei Partien' do
    5.times { |i| anstehendes_spiel(@home, format('2026-02-%02d', i + 1), '18:00') }

    get '/api/v2/public/overlay/upcoming', params: { token: @token }

    assert_response :success
    assert_equal 3, JSON.parse(response.body)['upcoming']['home']['games'].size
  end

  test 'die naechsten Spiele zeigen nur Partien derselben Liga' do
    eigene = anstehendes_spiel(@home, '2026-02-01', '18:00')
    fremde_liga = create(:league, game_operation: @go, name: 'Pokal')
    fremdes = create(:game, game_day: create(:game_day, league: fremde_liga, date: '2026-01-20'),
                            home_team: @home, guest_team: create(:team, league: fremde_liga),
                            start_time: '18:00', started: false, ended: false)

    get '/api/v2/public/overlay/upcoming', params: { token: @token }

    assert_response :success
    ids = JSON.parse(response.body)['upcoming']['home']['games'].map { |g| g['game_id'] }
    assert_includes ids, eigene.id
    assert_not_includes ids, fremdes.id, 'eine Partie einer anderen Liga gehoert nicht dazu'
  end

  test 'die naechsten Spiele nehmen ein Spiel mit ended NULL mit' do
    # Die Spalte ist nullable. `where.not(ended: true)` waere `ended != TRUE`
    # und liesse genau diese Zeile still weg.
    offen = anstehendes_spiel(@home, '2026-02-01', '18:00')
    offen.update_column(:ended, nil)

    get '/api/v2/public/overlay/upcoming', params: { token: @token }

    assert_response :success
    ids = JSON.parse(response.body)['upcoming']['home']['games'].map { |g| g['game_id'] }
    assert_includes ids, offen.id
  end

  test 'ohne Anstoss des uebertragenen Spiels zaehlt der selbe Tag nicht' do
    # Mit leerem Anstoss waere `start_time > ''` fuer jede Partie des Tages
    # wahr, also auch fuer die vom Vormittag, die laengst gespielt ist.
    @game.update_column(:start_time, '')
    vormittag = anstehendes_spiel(@home, @game_day.date, '10:00')
    naechste_woche = anstehendes_spiel(@home, '2099-01-01', '18:00')

    get '/api/v2/public/overlay/upcoming', params: { token: @token }

    assert_response :success
    ids = JSON.parse(response.body)['upcoming']['home']['games'].map { |g| g['game_id'] }
    assert_not_includes ids, vormittag.id
    assert_includes ids, naechste_woche.id
  end

  test 'die naechsten Spiele brauchen ein gueltiges Token' do
    get '/api/v2/public/overlay/upcoming', params: { token: 'gibtesnicht' }

    assert_response :gone
  end

  # ── Zugang ────────────────────────────────────────────────────────────────

  test 'ohne Token gibt es keine Daten' do
    get '/api/v2/public/overlay/live'

    assert_response :bad_request
  end

  test 'ein unbekanntes Token wird abgewiesen' do
    get '/api/v2/public/overlay/live', params: { token: 'gibtesnicht' }

    assert_response :gone
  end

  test 'ein abgelaufenes Token wird abgewiesen' do
    GameDayOverlayLink.find_by_token(@token).update_column(:expires_at, 1.minute.ago)

    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :gone
  end

  # 403 statt 410: Bühne und Bedienfeld hören nur bei 400/410 auf zu fragen.
  # Eine Tage vorher eingerichtete Browser-Quelle soll am Spieltag von selbst
  # anspringen (Feedback #70).
  test 'ein Token vor seinem Fenster wird mit dem Beginn abgewiesen' do
    @game_day.update!(date: 10.days.from_now.to_date.iso8601)

    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :forbidden
    body = JSON.parse(response.body)
    assert_predicate body['valid_from'], :present?
    assert_nil body['game']
  end

  test 'ein zurueckgezogenes Token wird abgewiesen' do
    login(@user)
    delete "/api/v2/user/game_days/#{@game_day.id}/overlay_link"
    assert_response :success

    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :gone
  end

  test 'ein neu erzeugtes Token entwertet das alte' do
    login(@user)
    post "/api/v2/user/game_days/#{@game_day.id}/overlay_link"
    assert_response :created

    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :gone
  end

  # ── Live-Daten ────────────────────────────────────────────────────────────

  test 'das Overlay bekommt auch das gerade eingetragene Tor' do
    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    game = JSON.parse(response.body)['game']
    assert_equal 2, game['events'].size, 'Die Verzögerung darf hier nicht greifen'
    assert_equal '2:0', game['result_string']
  end

  test 'Gegenprobe: derselbe Stand bleibt einem Schluessel ohne Echtzeit verborgen' do
    raw_key, = ApiKey.generate(name: 'Fremdzugang')

    get "/api/v2/games/#{@game.id}.json", headers: { 'HTTP_X_API_KEY' => raw_key }

    assert_response :success
    assert_equal '1:0', JSON.parse(response.body)['result_string']
  end

  test 'Trikotnummern sind zu Namen aufgeloest' do
    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    goal = JSON.parse(response.body)['game']['events'].find { |e| e['event_id'] == 1 }
    assert_equal 'M. Mustermann', goal['scorer_name']
    assert_equal 'Max Mustermann', goal['scorer_full_name']
    assert_equal 'E. Beispiel', goal['assist_name']
  end

  test 'last_goal nennt das zuletzt gefallene Tor' do
    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    last = JSON.parse(response.body)['game']['last_goal']
    assert_equal 2, last['event_id']
    assert_equal 'E. Beispiel', last['scorer_name']
  end

  test 'Abschnitt und Mannschaftskuerzel liegen bei' do
    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    game = JSON.parse(response.body)['game']
    assert_equal 'period2', game['ingame_status']
    assert game.dig('current_period_title', 'title').present?
    assert_equal 'Heimverein', game.dig('home', 'name')
    assert game.dig('home', 'short_name').present?
  end

  # Absichtlich anders als überall sonst: `League#resolved_logo` fällt auf den
  # Landesverband zurück, das Overlay nicht. In der Anzeigetafel steht das
  # Zeichen stellvertretend für den Wettbewerb, ein Verbandslogo an dieser
  # Stelle behauptete etwas Falsches. Ohne eigenes Ligazeichen bleibt deshalb
  # das mitgelieferte Bundesliga-Zeichen stehen.
  test 'das Overlay bekommt das Logo der Liga, wenn sie eines hat' do
    @league.logo.attach(io: File.open(logo_png), filename: 'liga.png', content_type: 'image/png')

    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    assert JSON.parse(response.body).dig('game', 'league', 'logo_url').present?
  end

  test 'das Logo des Landesverbands kommt im Overlay nicht durch' do
    @sa.logo.attach(io: File.open(logo_png), filename: 'sa.png', content_type: 'image/png')

    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    assert_nil JSON.parse(response.body).dig('game', 'league', 'logo_url')
  end

  test 'der Spielabruf nennt die Spieltags-Kennung fuer die Token-Anforderung' do
    # Der Spielbericht kennt nur das Spiel, der Overlay-Zugang haengt aber am
    # Spieltag. Ohne diese Kennung koennte die Oberfläche dort kein Token holen.
    raw_key, = ApiKey.generate(name: 'Frontend')

    get "/api/v2/games/#{@game.id}.json", headers: { 'HTTP_X_API_KEY' => raw_key }

    assert_response :success
    assert_equal @game_day.id, JSON.parse(response.body)['game_day_id']
  end

  test 'server_time liegt bei, damit die Uhr den Zeitversatz ausgleichen kann' do
    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    assert JSON.parse(response.body)['server_time'].to_i.positive?
  end

  # ── Sparsame Antwort ──────────────────────────────────────────────────────

  test 'mit bekanntem Stand bleibt der Spielblock weg' do
    get '/api/v2/public/overlay/live', params: { token: @token }
    version = JSON.parse(response.body)['game_version']

    get '/api/v2/public/overlay/live', params: { token: @token, v: version }

    assert_response :success
    body = JSON.parse(response.body)
    assert_nil body['game'], 'Unveraenderte Spieldaten muessen wegbleiben'
    assert_equal version, body['game_version']
  end

  test 'nach einer Aenderung kommt der Spielblock wieder mit' do
    get '/api/v2/public/overlay/live', params: { token: @token }
    version = JSON.parse(response.body)['game_version']

    @game.touch

    get '/api/v2/public/overlay/live', params: { token: @token, v: version }

    assert_response :success
    assert JSON.parse(response.body)['game'].present?
  end

  # ── Spielauswahl ──────────────────────────────────────────────────────────

  test 'ohne Auswahl kommt das erste Spiel des Spieltags' do
    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    assert_equal @game.id, JSON.parse(response.body)['game_id']
  end

  test 'ein Spiel eines fremden Spieltags ist ueber das Token nicht erreichbar' do
    other_day = create(:game_day, league: @league)
    other_game = create(:game, game_day: other_day, home_team: @home, guest_team: @guest)

    get '/api/v2/public/overlay/live', params: { token: @token, game_id: other_game.id }

    assert_response :success
    assert_equal @game.id, JSON.parse(response.body)['game_id'],
                 'Das Token gilt nur fuer seinen Spieltag'
  end

  test 'game_day listet die Spiele fuer die Umschaltung im Dock' do
    get '/api/v2/public/overlay/game_day', params: { token: @token }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal @game_day.id, body.dig('game_day', 'id')
    game_ids = body['games'].map { |g| g['id'] }
    assert_equal [@game.id], game_ids
  end

  # Die Thumbnail-Seite hinter dem Bedienfeld zeichnet aus dieser Antwort die
  # YouTube-Bilder: Wappen fuer beide Bilder, Endstand nur fuer das
  # Highlight-Bild und nur nach dem Schlusspfiff.
  test 'game_day traegt Wappen und erst nach dem Schlusspfiff den Endstand' do
    @home.logo.attach(io: StringIO.new('x'), filename: 'wappen.png', content_type: 'image/png')

    get '/api/v2/public/overlay/game_day', params: { token: @token }

    game = JSON.parse(response.body)['games'].first
    assert_match %r{\A/.*/wappen\.png\z}, game['home_team_logo'], 'pfadrelativ, also dieselbe Herkunft wie die Seite'
    assert_nil game['result'], 'ein laufendes Spiel hat noch keinen Endstand'

    @game.update!(ended: true)
    get '/api/v2/public/overlay/game_day', params: { token: @token }

    game = JSON.parse(response.body)['games'].first
    expected = @game.reload.result
    assert_equal expected[:home_goals], game.dig('result', 'home_goals')
    assert_equal expected[:guest_goals], game.dig('result', 'guest_goals')
    assert game['result'].key?('postfix')
    assert_equal 'Heimverein', game['home_team'], 'das Dock liest den Namen weiter hier'
  end

  # ── Steuerzustand ─────────────────────────────────────────────────────────

  test 'das Dock schreibt den Zustand und das Overlay liest ihn' do
    post '/api/v2/public/overlay/state',
         params: { token: @token, state: { scoreboard_visible: true, lower_third: { kind: 'goal' } } },
         as: :json

    assert_response :success

    get '/api/v2/public/overlay/live', params: { token: @token }

    state = JSON.parse(response.body)['state']
    assert_equal true, state['scoreboard_visible']
    assert_equal 'goal', state.dig('lower_third', 'kind')
  end

  # Ein einziger krummer Schreibvorgang legte sonst alle Browser-Quellen und
  # Docks dieses Spieltags lahm: resolve_game ruft `dig` auf dem Zustand auf.
  test 'ein Zustand, der kein Objekt ist, wird abgewiesen' do
    post '/api/v2/public/overlay/state', params: { token: @token, state: 'kaputt' }, as: :json

    assert_response :bad_request

    get '/api/v2/public/overlay/live', params: { token: @token }
    assert_response :success
  end

  test 'eine Liste als Zustand wird abgewiesen' do
    post '/api/v2/public/overlay/state', params: { token: @token, state: [1, 2, 3] }, as: :json

    assert_response :bad_request
  end

  test 'ein uebergrosser Zustand wird abgewiesen' do
    post '/api/v2/public/overlay/state',
         params: { token: @token, state: { blob: 'x' * 20_000 } }, as: :json

    assert_response :content_too_large
  end

  test 'ein state_updated_at, das keine Zahl ist, endet nicht im Serverfehler' do
    post '/api/v2/public/overlay/state',
         params: { token: @token, state: { a: 1 }, state_updated_at: { x: 1 } }, as: :json

    assert_response :success
  end

  # server_time dient dem Uhrenabgleich. Läge es im zwischengespeicherten
  # Spielblock, wäre es bis zu eine Minute alt und damit wertlos.
  test 'server_time steht nur in der Antwort, nicht im gecachten Spielblock' do
    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    body = JSON.parse(response.body)
    assert body['server_time'].to_i.positive?
    assert_nil body['game']['server_time']
  end

  test 'ein Schreibvorgang auf altem Stand wird abgewiesen' do
    post '/api/v2/public/overlay/state', params: { token: @token, state: { scoreboard_visible: true } },
                                         as: :json
    assert_response :success
    first = JSON.parse(response.body)['state_updated_at']

    travel 1.second do
      post '/api/v2/public/overlay/state',
           params: { token: @token, state: { scoreboard_visible: false } }, as: :json
      assert_response :success

      # Zweites Dock schreibt auf dem Stand von vorhin.
      post '/api/v2/public/overlay/state',
           params: { token: @token, state: { scoreboard_visible: true }, state_updated_at: first },
           as: :json

      assert_response :conflict
    end
  end

  test 'die Spielauswahl des Docks steuert, welches Spiel das Overlay zeigt' do
    second = create(:game, game_day: @game_day, home_team: @guest, guest_team: @home, start_time: '20:00')

    post '/api/v2/public/overlay/state', params: { token: @token, state: { active_game_id: second.id } },
                                         as: :json
    assert_response :success

    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_equal second.id, JSON.parse(response.body)['game_id']
  end

  # ── Auszeichnungen ────────────────────────────────────────────────────────

  test 'die Auszeichnungen des Spiels kommen mit' do
    @game.update!(awards: { 'home' => { 'mvp' => 1 }, 'guest' => {} })

    get '/api/v2/public/overlay/live', params: { token: @token }

    assert_response :success
    awards = JSON.parse(response.body)['game']['awards']
    assert_equal 'Mustermann', awards['home'].first['player_name']
    # Ohne Auszeichnung bleibt der Eintrag leer, statt zu fehlen: Das
    # Endstandbild muss damit nur einen Fall behandeln.
    assert_equal '', awards['guest'].first['player_id']
  end

  # ── Ligaweite Vollbilder ──────────────────────────────────────────────────

  test 'Tabelle und Scorerliste sind mit dem Spieltags-Token erreichbar' do
    get '/api/v2/public/overlay/table', params: { token: @token }
    assert_response :success
    body = JSON.parse(response.body)
    assert_equal @league.id, body['league']['id']
    assert body['table'].is_a?(Array)

    get '/api/v2/public/overlay/scorer', params: { token: @token }
    assert_response :success
    assert JSON.parse(response.body)['scorer'].is_a?(Array)
  end

  # Dieselbe Regel wie leagues#scorer: ohne öffentliche Scorerliste (U13 und
  # jünger) kommt auch im Stream keine.
  test 'Scorerliste im Overlay folgt enable_scorer der Liga' do
    @game.update!(ended: true)
    with_real_cache do
      @league.update!(enable_scorer: true)
      get '/api/v2/public/overlay/scorer', params: { token: @token }
      assert_response :success
      refute_empty JSON.parse(response.body)['scorer']

      @league.update!(enable_scorer: false)
      get '/api/v2/public/overlay/scorer', params: { token: @token }
      assert_response :success
      assert_equal [], JSON.parse(response.body)['scorer']

      @league.update!(enable_scorer: true)
      get '/api/v2/public/overlay/scorer', params: { token: @token }
      refute_empty JSON.parse(response.body)['scorer']
    end
  end

  test 'ohne gueltiges Token gibt es auch die Ligadaten nicht' do
    get '/api/v2/public/overlay/table'
    assert_response :bad_request

    get '/api/v2/public/overlay/scorer', params: { token: 'gibtesnicht' }
    assert_response :gone

    get '/api/v2/public/overlay/schedule', params: { token: 'gibtesnicht' }
    assert_response :gone
  end

  # Der Zugang ist an den Spieltag gebunden und nicht frei wählbar. Gäbe es
  # einen league_id-Parameter, wäre aus dem Token ein Generalschlüssel für den
  # Live-Bestand jeder Liga geworden.
  test 'eine fremde Liga laesst sich nicht anfordern' do
    fremde = create(:league, game_operation: @go, name: 'Fremde Liga')

    get '/api/v2/public/overlay/table', params: { token: @token, league_id: fremde.id }

    assert_response :success
    assert_equal @league.id, JSON.parse(response.body)['league']['id']
  end

  test 'ein Spieltag ohne Liga endet nicht im Serverfehler' do
    @game_day.update_column(:league_id, nil)

    get '/api/v2/public/overlay/table', params: { token: @token }

    assert_response :not_found
  end

  # ── Zwischenstände des eigenen Spieltags ──────────────────────────────────
  # Bis 2026-09 wurden die Zwischenstände paralleler Partien hier entfernt. Sie
  # kommen jetzt mit, weil die Spieltagsübersicht einer Übertragung genau davon
  # lebt und dieselben Zahlen auf der öffentlichen Live-Seite ohnehin stehen
  # (die Verzögerung gilt API-Schlüsseln ohne Echtzeit-Freigabe, nicht dem
  # Publikum). Die Grenze zieht der Endpunkt: dieselbe Liga, dieselbe
  # Spieltagsnummer, siehe den Test darunter.
  test 'parallel laufende Partien kommen mit Zwischenstand' do
    parallel_day = create(:game_day, league: @league, number: @game_day.number)
    parallel_game = create(:game, game_day: parallel_day,
                                  home_team: create(:team, league: @league, name: 'Dritter'),
                                  guest_team: create(:team, league: @league, name: 'Vierter'),
                                  started: true, ended: false,
                                  events: [{ 'row' => 1, 'period' => 1, 'event_type' => 'goal',
                                             'event_team' => 'home', 'home_number' => 5,
                                             'home_goals' => 4, 'guest_goals' => 1,
                                             'added_at' => 30.seconds.ago.to_i }])

    get '/api/v2/public/overlay/schedule', params: { token: @token }

    assert_response :success
    schedule = JSON.parse(response.body)['schedule']

    fremd = schedule.find { |g| g['game_id'] == parallel_game.id }
    assert fremd.present?, 'die parallele Partie fehlt im Spielplan'
    assert_equal '4:1', fremd['result_string'], 'der Zwischenstand der anderen Halle gehört dazu'
    assert fremd['started'], 'und die Kennzeichnung, dass sie läuft'
    assert_not fremd['ended']

    eigen = schedule.find { |g| g['game_id'] == @game.id }
    assert_equal '2:0', eigen['result_string'], 'das eigene Spiel bleibt live'
  end

  # Die Grenze des Tokens. Ohne diesen Test wäre nicht festgehalten, dass die
  # Freigabe der Zwischenstände an Liga UND Spieltagsnummer hängt und nicht am
  # Wegfall des Filters.
  test 'eine parallele Partie einer ANDEREN Liga kommt gar nicht mit' do
    fremde_liga = create(:league, game_operation: @go, name: 'Andere Liga')
    fremder_tag = create(:game_day, league: fremde_liga, number: @game_day.number)
    fremdes_spiel = create(:game, game_day: fremder_tag,
                                  home_team: create(:team, league: fremde_liga),
                                  guest_team: create(:team, league: fremde_liga),
                                  started: true, ended: false,
                                  events: [{ 'row' => 1, 'period' => 1, 'event_type' => 'goal',
                                             'event_team' => 'home', 'home_number' => 7,
                                             'home_goals' => 1, 'guest_goals' => 0,
                                             'added_at' => 30.seconds.ago.to_i }])

    get '/api/v2/public/overlay/schedule', params: { token: @token }

    assert_response :success
    ids = JSON.parse(response.body)['schedule'].map { |g| g['game_id'] }
    # BEIDE Richtungen: Ohne die zweite Zusicherung bestünde der Test auch bei
    # einem komplett leeren Spielplan.
    assert_includes ids, @game.id, 'das eigene Spiel muss drinstehen'
    assert_not_includes ids, fremdes_spiel.id
  end

  test 'beendete Partien anderer Hallen behalten ihren Endstand' do
    parallel_day = create(:game_day, league: @league, number: @game_day.number)
    beendet = create(:game, :with_result, game_day: parallel_day,
                                          home_team: create(:team, league: @league),
                                          guest_team: create(:team, league: @league),
                                          ended: true)

    get '/api/v2/public/overlay/schedule', params: { token: @token }

    assert_response :success
    eintrag = JSON.parse(response.body)['schedule'].find { |g| g['game_id'] == beendet.id }
    assert_equal '3:1', eintrag['result_string']
  end

  # Ohne diesen Hinweis sieht eine unvollständige Tabelle auf Sendung wie ein
  # Fehler aus. Das eigene Spiel läuft ebenfalls, ist aber vollständig zu sehen
  # und deshalb gesondert markiert.
  test 'running_games weist laufende Partien aus und trennt die eigene ab' do
    parallel_day = create(:game_day, league: @league, number: @game_day.number)
    parallel_game = create(:game, game_day: parallel_day,
                                  home_team: create(:team, league: @league),
                                  guest_team: create(:team, league: @league),
                                  started: true, ended: false)

    get '/api/v2/public/overlay/table', params: { token: @token }

    assert_response :success
    running = JSON.parse(response.body)['running_games']
    assert_equal [@game.id, parallel_game.id].sort, running.map { |r| r['game_id'] }.sort

    assert running.find { |r| r['game_id'] == @game.id }['own_game_day']
    assert_not running.find { |r| r['game_id'] == parallel_game.id }['own_game_day']
  end

  # Ohne Nummer heisst `League#games(nil)` nicht "kein Spieltag", sondern JEDER.
  # Ein Spieltag ohne Nummer haette so die ganze Saison ins Vollbild geholt.
  test 'ein Spieltag ohne Nummer holt nicht die ganze Saison ins Vollbild' do
    anderer_tag = create(:game_day, league: @league, number: 99)
    create(:game, game_day: anderer_tag,
                  home_team: create(:team, league: @league),
                  guest_team: create(:team, league: @league),
                  started: true, ended: false)
    @game_day.update_column(:number, nil)

    get '/api/v2/public/overlay/schedule', params: { token: @token }

    assert_response :success
    body = JSON.parse(response.body)
    assert_empty body['schedule'], 'ohne Spieltagsnummer gibt es keinen ligaweiten Spielplan'
    assert_empty body['running_games'], 'und damit auch keinen Hinweis auf fremde Termine'
  end

  # DIESER TEST BRAUCHT EINEN ECHTEN CACHE-STORE.
  #
  # config/environments/test.rb setzt :null_store, jeder `Rails.cache.fetch` fuehrt
  # seinen Block also bei jedem Aufruf aus. Die CI hat den warmen Cache deshalb
  # noch nie gesehen. Der Schluessel `leagues/<id>/overlay_schedule/<nummer>`
  # haengt an Liga und Spieltag, NICHT am Token, alle Hallen desselben Spieltags
  # teilen ihn sich also. Solange die Zwischenstaende je Token gefiltert wurden,
  # war das eine Falle: Lag der Filter im fetch-Block (naheliegende
  # Optimierung), bekam das zweite Token die fuer das erste gefilterte Liste.
  # Ohne Filter muss der geteilte Eintrag fuer beide Tokens gleich stimmen, und
  # das prueft dieser Test -- mit :null_store bliebe die Suite auch hier gruen.
  test 'beide Tokens derselben Liga sehen denselben Spielplan, auch aus dem Cache' do
    parallel_day = create(:game_day, league: @league, number: @game_day.number)
    parallel_game = create(:game, game_day: parallel_day,
                                  home_team: create(:team, league: @league),
                                  guest_team: create(:team, league: @league),
                                  started: true, ended: false,
                                  events: [{ 'row' => 1, 'period' => 1, 'event_type' => 'goal',
                                             'event_team' => 'guest', 'guest_number' => 5,
                                             'home_goals' => 0, 'guest_goals' => 1,
                                             'added_at' => 20.minutes.ago.to_i }])
    _link, fremd_token = GameDayOverlayLink.generate!(game_day: parallel_day, created_by: @user)

    # Der Cache-Schlüssel hängt an Liga und Spieltagsnummer, nicht am Token:
    # Beide Hallen teilen sich einen Eintrag. Solange ein Filter je Token ein
    # anderes Ergebnis lieferte, war das eine Fußangel (das zweite Token bekam
    # die Sicht des ersten, wenn der Filter im `fetch` lag). Ohne Filter muss
    # der geteilte Eintrag für beide stimmen -- dieser Test hält das fest,
    # deshalb ein echter Store statt :null_store.
    vorher = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    begin
      get '/api/v2/public/overlay/schedule', params: { token: @token }
      assert_response :success
      erste = JSON.parse(response.body)['schedule']

      # Zweites Token trifft den warmen Schlüssel.
      get '/api/v2/public/overlay/schedule', params: { token: fremd_token }
      assert_response :success
      zweite = JSON.parse(response.body)['schedule']

      [[erste, 'erstes Token'], [zweite, 'zweites Token']].each do |schedule, wer|
        assert_equal '2:0', schedule.find { |g| g['game_id'] == @game.id }['result_string'],
                     "#{wer} sieht den Stand der ersten Halle"
        assert_equal '0:1', schedule.find { |g| g['game_id'] == parallel_game.id }['result_string'],
                     "#{wer} sieht den Stand der zweiten Halle"
      end
    ensure
      Rails.cache = vorher
    end
  end

  # Ligaklasse und Wettbewerbsgeschlecht steuern das Erscheinungsbild der Buehne.
  # Kommen sie leer, faellt jedes Overlay still auf das Standardaussehen zurueck
  # und niemand merkt es, bis jemand den Stream sieht.
  test 'der Livedatenabruf nennt Wettbewerbsklasse und Geschlecht der Liga' do
    @league.update!(league_class_id: '1fbl', female: true)

    get '/api/v2/public/overlay/live', params: { token: @token, game_id: @game.id }

    assert_response :success
    liga = JSON.parse(response.body)['game']['league']
    assert_equal '1fbl', liga['league_class_id']
    assert_equal true, liga['female']
  end

  # Pokal und Meisterschaft haben PLANMAESSIG keine Ligaklasse: Das Ligaformular
  # verlangt sie nur bei league_modus == 'league'. Ohne league_type bliebe der
  # Buehne nur der Liganame, und ein Wettbewerb, der nicht "Pokal" heisst (auf
  # Prod etwa "Floorball Deutschland Cup"), liefe im Bild der 1. Bundesliga.
  test 'der Livedatenabruf nennt die Wettbewerbsart, auch ohne Ligaklasse' do
    @league.update!(league_class_id: nil, league_modus: 'cup')

    get '/api/v2/public/overlay/live', params: { token: @token, game_id: @game.id }

    assert_response :success
    liga = JSON.parse(response.body)['game']['league']
    assert_equal 'cup', liga['league_type']
    assert_nil liga['league_class_id'], 'ein Pokal hat planmaessig keine Ligaklasse'
  end

  # In BEIDE Nutzlasten, sonst haengt das Erscheinungsbild eines Vollbildes davon
  # ab, welcher der zwei Abrufe zuerst zurueckkommt.
  test 'auch die ligaweiten Abrufe nennen die Wettbewerbsart' do
    @league.update!(league_class_id: nil, league_modus: 'cup')

    get '/api/v2/public/overlay/table', params: { token: @token }

    assert_response :success
    assert_equal 'cup', JSON.parse(response.body)['league']['league_type']
  end

  # Bisher hielt nur `is_a?(Array)` fest, dass hier etwas ankommt. Das haette auch
  # eine dauerhaft leere Liste erfuellt: Tabelle und Scorerliste zaehlen nur
  # beendete Spiele, und die uebrigen Tests dieser Datei legen ausschliesslich
  # laufende an.
  test 'die Tabelle des Tokens zaehlt die beendeten Spiele dieser Liga' do
    beendet_day = create(:game_day, league: @league, number: @game_day.number)
    create(:game, :with_result, game_day: beendet_day, home_team: @home, guest_team: @guest,
                                ended: true)

    get '/api/v2/public/overlay/table', params: { token: @token }

    assert_response :success
    tabelle = JSON.parse(response.body)['table']
    heim = tabelle.find { |z| z['team_name'] == 'Heimverein' }
    assert heim.present?, 'der Heimverein fehlt in der Tabelle'
    assert_equal 1, heim['games'], 'das beendete Spiel muss gezaehlt werden'
    assert_equal 3, heim['goals_scored']
    assert_equal 1, heim['goals_received']
  end

  # ── Schussbild ───────────────────────────────────────────────────────────

  test 'ohne Tabletmodus meldet das Schussbild keine Daten statt eines Fehlers' do
    get '/api/v2/public/overlay/shots', params: { token: @token }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal @game.id, body['game_id']
    assert_equal false, body['available']
    assert_equal [], body['shots']
  end

  test 'das Schussbild liefert die Schuesse ohne Namen, ohne Freischlaege und vorgemerkte Szenen' do
    schussbild_erfassen(@game)

    get '/api/v2/public/overlay/shots', params: { token: @token }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal true, body['available']
    assert_equal @league.effective_field_size, body['field_size']

    schuesse = body['shots']
    assert_equal %w[goal saved], schuesse.map { |s| s['result'] }, 'nur Schuesse, keine Freischlaege oder Szenen'
    assert_equal %w[empty_net from_penalty_shot period result team x y], schuesse.first.keys.sort,
                 'keine Schuetzen- oder Torhueternamen im Overlay'
    assert_in_delta 0.8, schuesse.first['x']
    assert_equal 'home', schuesse.first['team']
    assert_equal 2, schuesse.second['period']
  end

  test 'das Schussbild braucht kein Zusatzpaket und steht auch dem Lesetoken offen' do
    schussbild_erfassen(@game)
    _link, lesetoken = GameDayOverlayReadLink.generate!(game_day: @game_day, club: @guest.club, created_by: @user)

    get '/api/v2/public/overlay/shots', params: { token: lesetoken }

    assert_response :success
    assert_equal 2, JSON.parse(response.body)['shots'].size
  end

  test 'das Schussbild zeigt kein Spiel eines fremden Spieltags' do
    fremdes = create(:game, game_day: create(:game_day, league: @league), home_team: @home, guest_team: @guest,
                            started: true)
    schussbild_erfassen(fremdes)

    get '/api/v2/public/overlay/shots', params: { token: @token, game_id: fremdes.id }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal @game.id, body['game_id']
    assert_equal false, body['available']
  end

  test 'das Schussbild braucht ein gueltiges Token' do
    get '/api/v2/public/overlay/shots', params: { token: 'falsch' }

    assert_response :gone
  end

  private

  # Ein winziges, gültiges PNG. Die Tempfile-Referenz muss leben bleiben:
  # Wird sie eingesammelt, ist die Datei weg, bevor jemand sie liest.
  def logo_png
    @logo_file ||= Tempfile.new(['logo', '.png'])
    @logo_png ||= begin
      Vips::Image.black(120, 60).add(200).cast('uchar').write_to_file(@logo_file.path)
      @logo_file.path
    end
  end

  def login(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
    assert_response :success
  end

  # Ein noch nicht beendetes Spiel der Mannschaft, an einem eigenen Spieltag.
  def anstehendes_spiel(team, datum, anstoss, heim: true)
    gegner = create(:team, league: @league)
    create(:game, game_day: create(:game_day, league: @league, date: datum),
                  home_team: heim ? team : gegner,
                  guest_team: heim ? gegner : team,
                  start_time: anstoss, started: false, ended: false)
  end

  # Ein beendetes Spiel der Mannschaft, an einem eigenen Spieltag mit Datum.
  # `game_days.date` ist eine Zeichenkette, deshalb wird hier ISO geschrieben --
  # danach sortiert der Endpunkt.
  def beendetes_spiel(team, datum, eigene, fremde, heim: true)
    gegner = create(:team, league: @league)
    tag = create(:game_day, league: @league, date: datum)

    create(:game, game_day: tag,
                  home_team: heim ? team : gegner,
                  guest_team: heim ? gegner : team,
                  started: true, ended: true,
                  events: [{ 'row' => 1, 'period' => 1, 'time' => '05:00',
                             'home_goals' => heim ? eigene : fremde,
                             'guest_goals' => heim ? fremde : eigene }])
  end

  # Zwei Schüsse, ein Freischlag und eine vorgemerkte Szene im Tabletmodus.
  def schussbild_erfassen(game)
    game.update!(tablet_capture_at: Time.current)
    t0 = 10.minutes.ago
    GameShot.create!(game: game, client_uuid: "sb-#{game.id}-1", kind: 'shot', team: 'home', period: 1,
                     game_time: '05:00', tapped_at: t0, x: 0.8, y: 0.4, result: 'goal')
    GameShot.create!(game: game, client_uuid: "sb-#{game.id}-2", kind: 'shot', team: 'guest', period: 2,
                     game_time: '01:00', tapped_at: t0 + 60, x: 0.7, y: 0.6, result: 'saved')
    GameShot.create!(game: game, client_uuid: "sb-#{game.id}-3", kind: 'free_hit', team: 'home', period: 2,
                     game_time: '02:00', tapped_at: t0 + 120, x: 0.5, y: 0.5)
    GameShot.create!(game: game, client_uuid: "sb-#{game.id}-4", kind: 'mark', team: nil, period: 2,
                     game_time: '03:00', tapped_at: t0 + 180)
  end
end
