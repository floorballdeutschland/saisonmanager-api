require 'test_helper'
require_relative '../support/obsolete_series_game'

# Spielsekretariats-Link: Vereins- und Teammanager:innen geben ihn selbst aus,
# und er deckt alle Spieltage ab, die am selben Tag in derselben Halle laufen.
# Das Sekretariat sitzt pro Halle am Tisch, nicht pro Liga.
class GameDaySecretaryLinksControllerTest < ActionDispatch::IntegrationTest
  include ObsoleteSeriesGame

  setup do
    create(:setting, current_season_id: '18')
    @go = create(:game_operation)
    @other_go = create(:game_operation)
    @arena = create(:arena, name: 'Sporthalle Nord')
    # Innerhalb des Gültigkeitsfensters (GameDayLinkWindow, ab 72 Stunden
    # vorher): Mehrere Tests lösen den erzeugten Link gleich ein.
    @date = 2.days.from_now.to_date.to_s

    @host_club = create(:club)
    @guest_club = create(:club)

    @league = create(:league, game_operation: @go)
    @game_day = create_game_day(@league, @host_club)
    @home = create(:team, league: @league, club: @host_club)
    @guest = create(:team, league: @league, club: @guest_club)
    @game = Game.create!(game_day: @game_day, home_team: @home, guest_team: @guest, start_time: '14:00')
  end

  # --- Berechtigung ----------------------------------------------------------

  test 'Vereinsmanager des Ausrichters darf einen Link erzeugen' do
    login(create(:user, :vm, club_id: @host_club.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :created
    body = JSON.parse(response.body)
    assert_match %r{/spielsekretariat\?token=}, body['url']
    assert_equal [@game_day.id], body['game_day_ids']
  end

  test 'die Antwort traegt den abtippbaren Code und die Adresse zum Eingeben' do
    login(create(:user, :vm, club_id: @host_club.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :created
    body = JSON.parse(response.body)
    assert_equal GameDaySecretaryLink::CODE_LENGTH, body['code'].length
    assert_match %r{/spielsekretariat\z}, body['entry_url'],
                 'die Eingabeadresse traegt keinen Token -- sie wird abgetippt'
    assert_not_nil GameDaySecretaryLink.redeem(body['code'])
  end

  test 'Vereinsmanager des Gastvereins bekommt 403' do
    login(create(:user, :vm, club_id: @guest_club.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :forbidden
    assert_equal 0, GameDaySecretaryLink.count,
                 'am Sekretariatstisch sitzt der Ausrichter, nicht der Gast'
  end

  test 'Teammanager der Heimmannschaft darf einen Link erzeugen' do
    login(create(:user, :tm, team_id: @home.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :created
  end

  test 'Teammanager der Gastmannschaft bekommt 403' do
    login(create(:user, :tm, team_id: @guest.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :forbidden
    assert_equal 0, GameDaySecretaryLink.count
  end

  # Eine Spielgemeinschaft steht mit einem Verein in `club_id` und ihren
  # Partnervereinen in `syndicate_clubs`. Richtet sie unter dem Partner aus,
  # trägt der Spieltag dessen ID – ein Vergleich nur über `club_id` sperrte sie
  # aus ihrer eigenen Halle aus.
  test 'Teammanager einer Spielgemeinschaft darf am Spieltag des Partnervereins' do
    partner = create(:club)
    sg = create(:team, league: @league, club: @host_club,
                       syndicate: true, syndicate_clubs: [partner.id])
    day = create_game_day(@league, partner)
    Game.create!(game_day: day, home_team: sg, guest_team: @guest, start_time: '12:00')
    login(create(:user, :tm, team_id: sg.id))

    post "/api/v2/user/game_days/#{day.id}/secretary_link"

    assert_response :created
  end

  test 'SBK des Spielbetriebs darf einen Link erzeugen' do
    login(create(:user, :sbk_scoped, game_operation_id: @go.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :created
  end

  test 'SBK eines fremden Spielbetriebs bekommt 403' do
    login(create(:user, :sbk_scoped, game_operation_id: @other_go.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :forbidden
    assert_equal 0, GameDaySecretaryLink.count
  end

  test 'Vereinsmanager eines unbeteiligten Vereins bekommt 403' do
    login(create(:user, :vm, club_id: create(:club).id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :forbidden
    assert_equal 0, GameDaySecretaryLink.count
  end

  # --- Hallenweiter Umfang ---------------------------------------------------

  test 'Link deckt alle Spieltage derselben Halle am selben Tag ab' do
    second = build_parallel_game_day(@go)
    login(create(:user, :vm, club_id: @host_club.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :created
    ids = JSON.parse(response.body)['game_day_ids']
    assert_equal [@game_day.id, second.id].sort, ids.sort,
                 'beide Ligen in derselben Halle am selben Tag gehören in denselben Link'
  end

  test 'Spieltag derselben Halle an einem anderen Tag bleibt außen vor' do
    other_day = create_game_day(create(:league, game_operation: @go), @host_club,
                                date: (Date.parse(@date) + 7).to_s)
    login(create(:user, :vm, club_id: @host_club.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    ids = JSON.parse(response.body)['game_day_ids']
    assert_not_includes ids, other_day.id
  end

  test 'Spieltag ohne Halle steht für sich allein' do
    @game_day.update!(arena: nil)
    create_game_day(create(:league, game_operation: @go), @host_club, arena: nil)
    login(create(:user, :vm, club_id: @host_club.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_equal [@game_day.id], JSON.parse(response.body)['game_day_ids'],
                 'ohne arena_id gibt es keine Halle, über die gruppiert werden könnte'
  end

  test 'fremde Liga in derselben Halle kommt nicht in den Link' do
    build_foreign_game_day

    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    ids = JSON.parse(response.body)['game_day_ids']
    assert_equal [@game_day.id], ids,
                 'eine gemeinsam genutzte Halle darf keinen Zugriff auf fremde Ligen öffnen'
  end

  test 'SBK-Umfang endet am fremden Spielbetrieb derselben Halle' do
    foreign_day = build_parallel_game_day(@other_go)
    login(create(:user, :sbk_scoped, game_operation_id: @go.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    ids = JSON.parse(response.body)['game_day_ids']
    assert_not_includes ids, foreign_day.id
  end

  test 'Teammanager bekommt nur den Spieltag der eigenen Mannschaft' do
    second = build_parallel_game_day(@go)
    login(create(:user, :tm, team_id: @home.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_equal [@game_day.id], JSON.parse(response.body)['game_day_ids'],
                 'die zweite Liga derselben Halle gehört nicht zu den Mannschaften dieses TM'
    assert_not_nil second
  end

  test 'Admin bekommt auch die fremde Liga derselben Halle in den Link' do
    foreign_day = build_parallel_game_day(@other_go)
    login(create(:user, :admin))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    ids = JSON.parse(response.body)['game_day_ids']
    assert_equal [@game_day.id, foreign_day.id].sort, ids.sort
  end

  # --- Token-Wirkung ---------------------------------------------------------

  test 'Token gilt für die Spiele aller abgedeckten Spieltage' do
    second = build_parallel_game_day(@go)
    second_game = second.games.first
    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"
    token = JSON.parse(response.body)['token']
    reset!

    get '/api/v2/public/secretary', params: { token: token }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal 2, body['game_days'].size
    assert_includes body['games'].map { |g| g['id'] }, second_game.id
    # Welcher der beiden Spieltage vorn steht, hängt an der Sortierung nach
    # Datum und Liganame und ist für die Zusage ohne Belang: game_day muss der
    # erste der Liste sein, damit ein älteres Frontend denselben sieht wie ein
    # neues. Auf @game_day zu prüfen hieße, die Liganamen der Factory-Sequenz
    # festzuschreiben.
    assert_equal body['game_days'].first['id'], body.dig('game_day', 'id'),
                 'game_day bleibt für ältere Frontends der erste abgedeckte Spieltag'
  end

  test 'Lizenzlisten umfassen die Mannschaften aller abgedeckten Spieltage' do
    second = build_parallel_game_day(@go)
    second_home = second.games.first.home_team
    create(:player, with_licenses: [{ team: second_home, status: License::APPROVED }])
    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"
    token = JSON.parse(response.body)['token']
    reset!

    get '/api/v2/public/secretary', params: { token: token }

    lists = JSON.parse(response.body)['license_lists']
    assert_includes lists.keys, second_home.id.to_s
    assert_equal 1, lists[second_home.id.to_s]['players'].size
  end

  # --- Schreibzugriff --------------------------------------------------------

  # Der Umfang des Tokens entscheidet sich an der Zuordnungstabelle, nicht an
  # der JSON-Antwort des Erzeugens. Eine schreibende Action beweist das.
  test 'Token schreibt auf allen abgedeckten Spieltagen, nicht auf der fremden Liga' do
    second = build_parallel_game_day(@go)
    foreign = build_parallel_game_day(@other_go)
    _link, token = GameDaySecretaryLink.generate!(game_days: [@game_day, second],
                                                  created_by: create(:user, :admin))

    post "/api/v2/user/games/#{second.games.first.id}/set_field",
         params: { secretary_token: token, game: { audience: '120' } }
    assert_response :success
    assert_equal 120, second.games.first.reload.audience

    post "/api/v2/user/games/#{foreign.games.first.id}/set_field",
         params: { secretary_token: token, game: { audience: '120' } }
    assert_response :forbidden
    assert_nil foreign.games.first.reload.audience
  end

  # --- Neuausgabe ------------------------------------------------------------

  test 'Neuausgabe entzieht dem alten Link genau die neu vergebenen Spieltage' do
    second = build_foreign_game_day
    _old_link, old_token = GameDaySecretaryLink.generate!(game_days: [@game_day, second],
                                                          created_by: create(:user, :admin))

    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"
    assert_response :created
    reset!

    # Der VM darf nur seinen eigenen Spieltag neu vergeben. Der alte Link
    # verliert deshalb genau diesen und behält die fremde Liga – sonst stünde
    # deren Sekretariat mitten am Spieltag ohne Token da, ohne Ersatz.
    get '/api/v2/public/secretary', params: { token: old_token }
    assert_response :success
    remaining_ids = JSON.parse(response.body)['game_days'].map { |gd| gd['id'] }
    assert_equal [second.id], remaining_ids
  end

  # Dieselbe Eigenschaft ueber den Code statt ueber den Token. Seit fe#450 ist
  # der Code der einzige Weg zum Sekretariat; wer `revoke_coverage_of` zu einem
  # `destroy_all` auf dem ganzen Link vereinfacht, nimmt der fremden Liga mitten
  # am Spieltag den Zugang, und der Test ueber den Token merkt es nicht mehr.
  test 'der alte Code behaelt die fremde Liga und verliert nur den neu vergebenen Spieltag' do
    second = build_foreign_game_day
    _old_link, _old_token, old_code = GameDaySecretaryLink.generate!(game_days: [@game_day, second],
                                                                     created_by: create(:user, :admin))

    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"
    assert_response :created
    reset!

    post '/api/v2/public/secretary/redeem', params: { code: old_code }
    assert_response :success
    token = JSON.parse(response.body)['token']

    get '/api/v2/public/secretary', params: { token: token }
    assert_response :success
    remaining_ids = JSON.parse(response.body)['game_days'].map { |gd| gd['id'] }
    assert_equal [second.id], remaining_ids
  end

  test 'Neuausgabe entfernt einen Link, dem kein Spieltag mehr bleibt' do
    _old_link, old_token = GameDaySecretaryLink.generate!(game_days: [@game_day],
                                                          created_by: create(:user, :admin))

    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"
    reset!

    get '/api/v2/public/secretary', params: { token: old_token }
    assert_response :gone
    assert_equal 1, GameDaySecretaryLink.count, 'der leergeräumte Link darf nicht zurückbleiben'
  end

  # --- Übersicht -------------------------------------------------------------

  test 'Übersicht gruppiert nach Halle und Tag und nennt den aktiven Link' do
    second = build_parallel_game_day(@go)
    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    groups = JSON.parse(response.body)
    assert_equal 1, groups.size
    group = groups.first
    assert_equal 'Sporthalle Nord', group['arena']
    assert_equal @date, group['date']
    assert_equal [@game_day.id, second.id].sort, group['game_days'].map { |gd| gd['id'] }.sort
    assert_equal [], group['other_game_days_in_hall']
    assert_not_nil group.dig('link', 'expires_at')
  end

  # Die Übersicht ist seit api#599 auch die Ausgabestelle des Overlay-Zugangs.
  # Ohne den Zustand je Spieltag ließe sich dort nicht anzeigen, dass schon ein
  # Zugang läuft – und ein zweiter Klick entwertete den bereits weitergegebenen.
  test 'Übersicht nennt den aktiven Overlay-Zugang je Spieltag' do
    second = build_parallel_game_day(@go)
    creator = create(:user, :vm, club_id: @host_club.id, first_name: 'Mia', last_name: 'Berg')
    GameDayOverlayLink.generate!(game_day: @game_day, created_by: creator)

    login(create(:user, :vm, club_id: @host_club.id))
    get '/api/v2/user/secretary_game_days'

    assert_response :success
    stubs = JSON.parse(response.body).first['game_days'].index_by { |gd| gd['id'] }
    assert_equal true, stubs[@game_day.id].dig('overlay_link', 'active')
    assert_equal 'Mia Berg', stubs[@game_day.id].dig('overlay_link', 'created_by')
    assert_not_nil stubs[@game_day.id].dig('overlay_link', 'expires_at')
    # Der Schlüssel muss DA sein und auf nil stehen. Das Frontend unterscheidet
    # „kein Zugang" (null) von „Feld fehlt" (ältere API, dann fragt es selbst
    # nach); ohne diese Zeile bestünde der Test auch, wenn der Schlüssel ganz
    # fehlte, und der Vertrag des getrennten Rollouts wäre ungeprüft.
    assert stubs[second.id].key?('overlay_link'),
           'das Feld gehört an jeden eigenen Spieltag, auch ohne Zugang'
    assert_nil stubs[second.id]['overlay_link'],
               'ein Token gilt für genau einen Spieltag, nicht für die ganze Halle'
  end

  test 'Übersicht meldet einen abgelaufenen Overlay-Zugang nicht als aktiv' do
    link, = GameDayOverlayLink.generate!(game_day: @game_day,
                                         created_by: create(:user, :vm, club_id: @host_club.id))
    link.update!(expires_at: 1.hour.ago)

    login(create(:user, :vm, club_id: @host_club.id))
    get '/api/v2/user/secretary_game_days'

    stub = JSON.parse(response.body).first['game_days'].find { |gd| gd['id'] == @game_day.id }
    assert_nil stub['overlay_link']
  end

  # Der Zustand hängt am Recht: `other_game_days_in_hall` sind fremde Spieltage,
  # für die es hier nichts zu vergeben gibt – und deren Erzeuger:in niemanden
  # außerhalb des Vereins etwas angeht.
  test 'Übersicht nennt den Overlay-Zugang fremder Spieltage nicht' do
    foreign_day = build_foreign_game_day
    GameDayOverlayLink.generate!(game_day: foreign_day, created_by: create(:user, :admin))

    login(create(:user, :vm, club_id: @host_club.id))
    get '/api/v2/user/secretary_game_days'

    foreign = JSON.parse(response.body).first['other_game_days_in_hall'].first
    assert_equal foreign_day.id, foreign['id']
    assert_not foreign.key?('overlay_link')
  end

  test 'Übersicht weist fremde Spieltage derselben Halle getrennt aus' do
    foreign_day = build_foreign_game_day

    login(create(:user, :vm, club_id: @host_club.id))
    get '/api/v2/user/secretary_game_days'

    group = JSON.parse(response.body).first
    own_ids = group['game_days'].map { |gd| gd['id'] }
    foreign_ids = group['other_game_days_in_hall'].map { |gd| gd['id'] }
    assert_equal [@game_day.id], own_ids
    assert_equal [foreign_day.id], foreign_ids,
                 'der Verein soll sehen, dass die Halle noch anderweitig belegt ist'
  end

  test 'Übersicht ohne VM/TM-Rolle ist leer' do
    login(create(:user, :admin))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    assert_equal [], JSON.parse(response.body),
                 'Admin und SBK erzeugen ihre Links in der Spielplan-Verwaltung'
  end

  test 'Übersicht des Gastvereins nennt den Auswärtsspieltag nicht' do
    login(create(:user, :vm, club_id: @guest_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    assert_equal [], JSON.parse(response.body),
                 'der Gast soll fremde Spieltage nicht in seiner Übersicht finden'
  end

  test 'Übersicht des Gastvereins bleibt auch als Teammanager leer' do
    login(create(:user, :tm, team_id: @guest.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    assert_equal [], JSON.parse(response.body)
  end

  # Die Vorauswahl der Übersicht (candidate_game_day_ids) sucht über
  # `game_days.club_id`. Für eine Spielgemeinschaft steht dort der Partnerverein,
  # nicht der Verein, unter dem sie geführt wird – deshalb sammelt
  # tm_team_club_ids die `all_club_ids` der betreuten Mannschaften.
  #
  # Bewusst in einer anderen Halle an einem anderen Tag als @game_day: Läge der
  # Spieltag in derselben Halle am selben Tag, zöge ihn sibling_game_days über
  # den Spieltag des eigenen Vereins mit herein und der Test wäre grün, ohne die
  # Vorauswahl zu prüfen.
  test 'Übersicht nennt der Spielgemeinschaft den Spieltag des Partnervereins' do
    partner = create(:club)
    sg = create(:team, league: @league, club: @host_club,
                       syndicate: true, syndicate_clubs: [partner.id])
    day = create_game_day(@league, partner, arena: create(:arena, name: 'Partnerhalle'),
                                            date: 25.days.from_now.to_date.to_s)
    Game.create!(game_day: day, home_team: sg, guest_team: @guest, start_time: '12:00')
    login(create(:user, :tm, team_id: sg.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    ids = JSON.parse(response.body).flat_map { |g| g['game_days'].map { |gd| gd['id'] } }
    assert_includes ids, day.id,
                    'ohne all_club_ids findet die Spielgemeinschaft ihren eigenen Spieltag nicht'
  end

  # Der eigene Auswärtsspieltag verschwindet nicht aus der Halle, er wird
  # herabgestuft: Richtet der Verein am selben Tag in derselben Halle einen
  # eigenen Spieltag aus, steht der fremde weiter als Belegungshinweis daneben.
  # Nur dieser Test unterscheidet „korrekt herabgestuft" von „stumm verschwunden".
  test 'eigener Auswärtsspieltag rutscht in die Hallenbelegung des Gastes' do
    own = create_game_day(create(:league, game_operation: @go), @guest_club)
    Game.create!(game_day: own,
                 home_team: create(:team, league: own.league, club: @guest_club),
                 guest_team: create(:team, league: own.league, club: create(:club)),
                 start_time: '18:00')
    login(create(:user, :vm, club_id: @guest_club.id))

    get '/api/v2/user/secretary_game_days'

    group = JSON.parse(response.body).first
    own_ids = group['game_days'].map { |gd| gd['id'] }
    hall_ids = group['other_game_days_in_hall'].map { |gd| gd['id'] }
    assert_equal [own.id], own_ids
    assert_equal [@game_day.id], hall_ids,
                 'der Auswärtsspieltag bleibt als Belegungshinweis sichtbar, nur ohne Zugriff'
  end

  # Spieltage ohne Halle gehen ohne den Umweg über sibling_game_days direkt in
  # die Rechteprüfung, und `own_teams` fasst dort zu jedem Spiel beide
  # Mannschaften als Objekt an. Ohne Preloading kostet das je Spiel zwei
  # Abfragen — bei acht Spieltagen mit je drei Spielen gemessen 77 statt 18.
  # Der Test hält fest, dass mehr Spieltage die Abfragezahl nicht mitwachsen
  # lassen.
  test 'die Abfragezahl der Übersicht wächst nicht mit den Spieltagen ohne Halle' do
    user = create(:user, :tm, team_id: @home.id)
    @game_day.update!(arena: nil)
    # Wie in hall_less_game_day_for: Sonst fiele die Abfrage nach den
    # Schiedsrichtern nur bei der zweiten Messung an.
    publish_assignment(@game, referee1: create(:referee), referee2: create(:referee), coach: create(:referee))
    login(user)
    queries_for_one = count_queries { get '/api/v2/user/secretary_game_days' }
    assert_response :success

    3.times { |i| hall_less_game_day_for(user, number: i + 2) }
    queries_for_four = count_queries { get '/api/v2/user/secretary_game_days' }

    assert_response :success
    assert_equal 4, JSON.parse(response.body).size
    assert_equal queries_for_one, queries_for_four,
                 "Abfragen: #{queries_for_one} bei einem Spieltag, " \
                 "#{queries_for_four} bei vier — Preloading fehlt"
  end

  # authorize_vm_or_tm! hängt an create UND show: Der Gast hat auch den
  # Lesezugriff auf den Linkstatus verloren, nicht nur die Ausgabe.
  test 'Gastverein sieht auch den Zustand eines Links nicht' do
    login(create(:user, :vm, club_id: @guest_club.id))

    get "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :forbidden
  end

  # Ohne Ausrichter kein Link – und das ist die Absicht, nicht eine Lücke. Ein
  # Ersatz aus den Heimmannschaften wäre an einem Turniertag nicht "der
  # Ausrichter", sondern jeder Verein mit Heimspiel. Für eine Zusatzfunktion,
  # deren Voraussetzung jeder jederzeit nachtragen kann, ist das die falsche
  # Aufweichung der Regel. Geprüft mit dem Verein der Heimmannschaft, also dem
  # aussichtsreichsten Anwärter: Auch er kommt nicht heran.
  test 'Spieltag ohne Ausrichter hat keinen Sekretariatslink' do
    @game_day.update!(club: nil)
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    assert_equal [], JSON.parse(response.body)

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :forbidden
  end

  # Der Weg zurück steht offen und braucht keinen Sonderfall im Code: Sobald der
  # Ausrichter eingetragen ist, ist der Link da.
  test 'nachgetragener Ausrichter macht den Spieltag wieder erreichbar' do
    @game_day.update!(club: nil)
    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"
    assert_response :forbidden

    @game_day.update!(club: @host_club)

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :created
  end

  test 'zwei Spieltage ohne Halle am selben Tag bleiben getrennte Gruppen' do
    @game_day.update!(arena: nil)
    second = create_game_day(create(:league, game_operation: @go), @host_club, arena: nil)
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    ids = JSON.parse(response.body).flat_map { |g| g['game_days'].map { |gd| gd['id'] } }
    assert_equal [@game_day.id, second.id].sort, ids.sort,
                 'ohne Halle lässt sich nicht gruppieren – kein Spieltag darf dabei verloren gehen'
  end

  test 'Übersicht nennt die abgedeckten Spieltage des aktiven Links' do
    second = build_parallel_game_day(@go)
    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    get '/api/v2/user/secretary_game_days'

    link_ids = JSON.parse(response.body).first.dig('link', 'game_day_ids')
    assert_equal [@game_day.id, second.id].sort, link_ids.sort
  end

  test 'Übersicht zeigt einen Spieltag von gestern noch an' do
    @game_day.update!(date: 1.day.ago.to_date.to_s)
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_equal 1, JSON.parse(response.body).size,
                 'während der 72-Stunden-Gültigkeit muss ein Link neu ausgegeben werden können'
  end

  # `game_days.date` ist Text, und die Altdaten sind nicht durchgängig sauber.
  # Der Verein kommt nur über diese Seite an seinen Link, also darf ein
  # unbrauchbares Datum den Spieltag weder verschwinden lassen noch die Liste
  # mitreißen.
  test 'Spieltag mit leerem Datum verschwindet nicht aus der Übersicht' do
    @game_day.update_column(:date, '')
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    ids = JSON.parse(response.body).flat_map { |g| g['game_days'].map { |gd| gd['id'] } }
    assert_includes ids, @game_day.id,
                    "TO_DATE('') ergibt ein Datum vor Christus und fiele lautlos aus dem Fenster"
  end

  test 'unbrauchbares Datum reißt die Übersicht nicht in einen Serverfehler' do
    @game_day.update_column(:date, 'TBD')
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    ids = JSON.parse(response.body).flat_map { |g| g['game_days'].map { |gd| gd['id'] } }
    assert_includes ids, @game_day.id
  end

  test 'Spieltag ohne verwertbares Datum wird ohne Hallennamen ausgewiesen' do
    @game_day.update_column(:date, '')
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    group = JSON.parse(response.body).first
    assert_nil group['arena_id']
    assert_nil group['arena'],
               'Name ohne ID widerspräche der Zusage, die das Frontend als Union typisiert'
  end

  test 'Übersicht zeigt keine weit zurückliegenden Spieltage' do
    @game_day.update!(date: 30.days.ago.to_date.to_s)
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_equal [], JSON.parse(response.body)
  end

  test 'GET secretary_link liefert den Link auch über einen Nachbarspieltag' do
    second = build_parallel_game_day(@go)
    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    get "/api/v2/user/game_days/#{second.id}/secretary_link"

    assert_response :success
    body = JSON.parse(response.body)
    assert_not_nil body['expires_at']
    assert_equal [@game_day.id, second.id].sort, body['game_day_ids'].sort
  end

  test 'GET secretary_link meldet einen abgelaufenen Link als inaktiv' do
    login(create(:user, :vm, club_id: @host_club.id))
    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"
    GameDaySecretaryLink.covering([@game_day.id]).first.update_column(:expires_at, 1.hour.ago)

    get "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :success
    assert_equal false, JSON.parse(response.body)['active']
  end

  # --- Spieltag löschen ------------------------------------------------------

  test 'gelöschter Spieltag entfernt nur seine Zuordnung, nicht den Link' do
    second = build_parallel_game_day(@go)
    link, token = GameDaySecretaryLink.generate!(game_days: [@game_day, second], created_by: create(:user, :admin))

    second.games.destroy_all
    second.destroy!

    assert GameDaySecretaryLink.exists?(link.id)
    assert_equal [@game_day.id], link.reload.game_days.pluck(:id)
    assert_not_nil GameDaySecretaryLink.find_by_token(token)
  end

  test 'Link ohne verbleibende Spieltage gilt als ungültig' do
    _link, token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: create(:user, :admin))
    @game_day.games.destroy_all
    @game_day.destroy!

    get '/api/v2/public/secretary', params: { token: token }

    assert_response :gone,
                    'sonst käme eine 200 ohne Spieltag zurück und die Seite liefe in einen Fehler'
  end

  test 'ein Link ohne Spieltag lässt sich gar nicht erst anlegen' do
    assert_raises(ActiveRecord::RecordInvalid) do
      GameDaySecretaryLink.create!(
        created_by: create(:user, :admin),
        token_digest: 'x' * 64,
        expires_at: 1.hour.from_now
      )
    end
  end

  # --- Saisonstapel der Thumbnails (feedback#77) ------------------------------

  test 'season liefert die ausgerichteten Spieltage der Saison samt Spielen' do
    @home.logo.attach(io: StringIO.new('x'), filename: 'wappen.png', content_type: 'image/png')
    # Weit ausserhalb des Fensters der Uebersicht: Der Stapel gilt der Saison.
    late = create_game_day(@league, @host_club, date: 100.days.from_now.to_date.to_s)
    Game.create!(game_day: late, home_team: @home, guest_team: @guest, start_time: '16:00')
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days/season'

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal 18, body['season_id']
    assert_equal([@game_day.id, late.id], body['game_days'].map { |gd| gd['id'] })
    game = body['game_days'].first['games'].first
    assert_equal @game.id, game['id']
    assert_equal '14:00', game['start_time']
    assert_match %r{\A/.*/wappen\.png\z}, game['home_team_logo'], 'pfadrelativ, also dieselbe Herkunft wie die Seite'
    assert_equal 'Sporthalle Nord', body['game_days'].first.dig('arena', 'name')
    assert_nil game['result']
  end

  test 'season traegt den Endstand beendeter Spiele' do
    @game.update!(started: true, ended: true,
                  events: [{ 'row' => 1, 'period' => 1, 'time' => '05:00', 'event_type' => 'goal',
                             'event_team' => 'guest', 'home_goals' => 0, 'guest_goals' => 1 }])
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days/season'

    game = JSON.parse(response.body)['game_days'].first['games'].first
    assert_equal 0, game.dig('result', 'home_goals')
    assert_equal 1, game.dig('result', 'guest_goals')
  end

  test 'season zeigt dem Gastverein keine fremden Spieltage' do
    login(create(:user, :vm, club_id: @guest_club.id))

    get '/api/v2/user/secretary_game_days/season'

    assert_response :success
    assert_empty JSON.parse(response.body)['game_days']
  end

  test 'season filtert nach der gewaehlten Saison und nennt die Saisons des Vereins' do
    old_league = create(:league, game_operation: @go, season_id: '9')
    old_day = create_game_day(old_league, @host_club)
    Game.create!(game_day: old_day, home_team: @home, guest_team: @guest, start_time: '12:00')
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days/season', params: { season_id: 9 }

    body = JSON.parse(response.body)
    assert_equal [old_day.id], body['game_days'].map { |gd| gd['id'] },
                 'season_id ist Text; Saison 9 darf nicht die 18 mitnehmen und umgekehrt'
    assert_equal([18, 9], body['seasons'].map { |season| season['id'] })
  end

  # Ein Teammanager sieht nur ausgerichtete Spieltage, an denen seine eigene
  # Mannschaft spielt, nicht jeden Spieltag seines Vereins.
  test 'season zeigt dem Teammanager nur Spieltage mit seiner Mannschaft' do
    second = create(:team, league: @league, club: @host_club)
    other_day = create_game_day(@league, @host_club, date: 9.days.from_now.to_date.to_s)
    Game.create!(game_day: other_day, home_team: second, guest_team: @guest, start_time: '10:00')
    login(create(:user, :tm, team_id: @home.id))

    get '/api/v2/user/secretary_game_days/season'

    assert_response :success
    assert_equal([@game_day.id], JSON.parse(response.body)['game_days'].map { |gd| gd['id'] })
  end

  test 'season bietet dem Teammanager nur Saisons an, in denen er etwas sieht' do
    old_league = create(:league, game_operation: @go, season_id: '9')
    foreign = create(:team, league: old_league, club: @host_club)
    old_day = create_game_day(old_league, @host_club)
    Game.create!(game_day: old_day, home_team: foreign, guest_team: @guest, start_time: '12:00')
    own_old_league = create(:league, game_operation: @go, season_id: '8')
    own_old_day = create_game_day(own_old_league, @host_club)
    Game.create!(game_day: own_old_day, home_team: @home, guest_team: @guest, start_time: '12:00')
    login(create(:user, :tm, team_id: @home.id))

    get '/api/v2/user/secretary_game_days/season'

    assert_equal([18, 8], JSON.parse(response.body)['seasons'].map { |season| season['id'] })
  end

  test 'season verlangt eine Anmeldung' do
    get '/api/v2/user/secretary_game_days/season'

    assert_response :unauthorized
  end

  # --- Schiedsrichter des Spieltags ------------------------------------------

  test 'Übersicht nennt dem Ausrichter die veröffentlichten Schiedsrichter mit E-Mail' do
    regular = create(:referee, vorname: 'Anna', nachname: 'Pfiff', email: 'anna@example.org',
                               telefonnummer: '0170 123')
    guest = create(:referee, lizenznummer: nil, guest: true, vorname: 'Jan', nachname: 'Knap',
                             email: 'jan@example.org')
    coach = create(:referee, vorname: 'Carl', nachname: 'Coach', email: 'carl@example.org')
    publish_assignment(@game, referee1: regular, referee2: guest, coach: coach)
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    game = JSON.parse(response.body).first['game_days'].first['games'].first
    assert_equal @game.id, game['id']
    assignment = game['referee_assignment']
    assert_equal 'published', assignment['status']
    assert_equal [
      { 'name' => 'Anna Pfiff', 'guest' => false, 'email' => 'anna@example.org' },
      { 'name' => 'Jan Knap', 'guest' => true, 'email' => 'jan@example.org' }
    ], assignment['referees']
    assert_equal({ 'name' => 'Carl Coach', 'guest' => false, 'email' => 'carl@example.org' }, assignment['coach'])
    assert_not_includes response.body, '0170 123', 'die Telefonnummer bleibt bei der Ansetzung'
  end

  # Aus dem Review: Spieltage ohne lesbares Datum umgehen das Listenfenster (damit der
  # Verein den Link erreicht). Die Kontakte des Gespanns hängen dort nicht dran.
  test 'Spieltag ohne lesbares Datum liefert keine Schiedsrichter-Kontakte' do
    publish_assignment(@game, referee1: create(:referee, email: 'alt@example.org'))
    @game_day.update_columns(date: 'TBD')
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    assert_not_includes response.body, 'alt@example.org'
    tag = JSON.parse(response.body).flat_map { |halle| halle['game_days'] }.find { |gd| gd['id'] == @game_day.id }
    assert tag, 'der Spieltag erscheint weiter, damit der Verein den Link erreicht'
    assert_not tag.key?('games'), 'aber ohne Spiele und Schiri-Kontakte'
  end

  test 'Teammanager des Ausrichters sieht die Schiedsrichter ebenfalls' do
    publish_assignment(@game, referee1: create(:referee, email: 'r1@example.org'))
    login(create(:user, :tm, team_id: @home.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    referees = JSON.parse(response.body).first['game_days'].first['games'].first.dig('referee_assignment', 'referees')
    assert_equal(['r1@example.org'], referees.map { |r| r['email'] })
  end

  test 'vorläufige Ansetzung nennt dem Ausrichter keine Personen' do
    RefereeAssignment.create!(game: @game, referee1: create(:referee, email: 'geheim@example.org'),
                              status: 'tentative')
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    game = JSON.parse(response.body).first['game_days'].first['games'].first
    assert_equal({ 'status' => 'tentative' }, game['referee_assignment'])
    assert_not_includes response.body, 'geheim@example.org'
  end

  test 'Spiel ohne Ansetzung hat keine' do
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    assert_nil JSON.parse(response.body).first['game_days'].first['games'].first['referee_assignment']
  end

  test 'Vereinsansetzung nennt den stellenden Verein ohne Personen' do
    club = create(:club, name: 'SR-Verein Mitte')
    RefereeAssignment.create!(game: @game, club: club, status: 'published', published_at: Time.current)
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    assignment = JSON.parse(response.body).first['game_days'].first['games'].first['referee_assignment']
    assert_equal 'SR-Verein Mitte', assignment['club']
    assert_equal [], assignment['referees']
    assert_nil assignment['coach']
  end

  # Die fremde Liga derselben Halle steht unter other_game_days_in_hall. Deren
  # Schiedsrichter gehen den Verein nichts an, er richtet sie nicht aus.
  test 'fremde Spieltage derselben Halle tragen keine Schiedsrichter' do
    foreign = build_foreign_game_day
    publish_assignment(foreign.games.first, referee1: create(:referee, email: 'fremd@example.org'))
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    other = JSON.parse(response.body).first['other_game_days_in_hall']
    assert_equal([foreign.id], other.map { |gd| gd['id'] })
    assert_nil other.first['games']
    assert_not_includes response.body, 'fremd@example.org'
  end

  test 'zwei eigene Spieltage einer Halle tragen je ihre eigenen Schiedsrichter' do
    second = build_parallel_game_day(@go)
    publish_assignment(@game, referee1: create(:referee, email: 'erster@example.org'))
    publish_assignment(second.games.first, referee1: create(:referee, email: 'zweiter@example.org'))
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    by_day = JSON.parse(response.body).first['game_days'].index_by { |gd| gd['id'] }
    emails = lambda do |day|
      day['games'].flat_map { |g| g.dig('referee_assignment', 'referees').map { |r| r['email'] } }
    end
    assert_equal([@game.id], by_day[@game_day.id]['games'].map { |g| g['id'] })
    assert_equal ['erster@example.org'], emails.call(by_day[@game_day.id])
    assert_equal([second.games.first.id], by_day[second.id]['games'].map { |g| g['id'] })
    assert_equal ['zweiter@example.org'], emails.call(by_day[second.id])
  end

  # Mischrolle: SBK eines Spielbetriebs und zugleich VM. Den fremden Spieltag
  # derselben Halle deckt der SBK-Zweig von may_manage_game_day_link? ab, er
  # steht deshalb unter game_days. Die Schiedsrichter-Kontakte dort gehen die
  # SBK-Rolle aber nichts an, die sieht sie auch sonst nirgends.
  test 'SBK-Rolle neben VM liefert keine Schiedsrichter fremder Ausrichter' do
    foreign_club = create(:club)
    foreign_league = create(:league, game_operation: @go)
    foreign_day = create_game_day(foreign_league, foreign_club)
    foreign_game = Game.create!(game_day: foreign_day,
                                home_team: create(:team, league: foreign_league, club: foreign_club),
                                guest_team: create(:team, league: foreign_league, club: create(:club)),
                                start_time: '18:00')
    publish_assignment(foreign_game, referee1: create(:referee, email: 'fremd@example.org'))
    publish_assignment(@game, referee1: create(:referee, email: 'eigen@example.org'))
    user = create(:user, permissions: [
      { 'user_group_id' => 2, 'game_operation_id' => @go.id },
      { 'user_group_id' => 4, 'game_operation_id' => 0, 'club_id' => @host_club.id }
    ])
    login(user)

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    by_day = JSON.parse(response.body).first['game_days'].index_by { |gd| gd['id'] }
    assert by_day.key?(foreign_day.id), 'Vorbedingung: der SBK-Zweig deckt den fremden Spieltag ab'
    assert_nil by_day[foreign_day.id]['games']
    assert_not_includes response.body, 'fremd@example.org'
    assert_includes response.body, 'eigen@example.org'
  end

  # Der Zähler oben läuft durch load_with_games (Spieltage ohne Halle). Das hier
  # ist der Normalfall mit Halle über sibling_game_days.
  test 'die Abfragezahl der Übersicht wächst nicht mit den Spielen einer Halle' do
    publish_assignment(@game, referee1: create(:referee), referee2: create(:referee), coach: create(:referee))
    login(create(:user, :vm, club_id: @host_club.id))
    queries_for_one = count_queries { get '/api/v2/user/secretary_game_days' }
    assert_response :success

    3.times do
      day = build_parallel_game_day(@go)
      publish_assignment(day.games.first, referee1: create(:referee), referee2: create(:referee),
                                          coach: create(:referee))
    end
    queries_for_four = count_queries { get '/api/v2/user/secretary_game_days' }

    assert_response :success
    assert_equal 4, JSON.parse(response.body).first['game_days'].size
    assert_equal queries_for_one, queries_for_four,
                 "Abfragen: #{queries_for_one} bei einem Spieltag, " \
                 "#{queries_for_four} bei vier — Preloading fehlt"
  end

  test 'Spiele stehen nach Anstoß sortiert, auch ohne führende Null' do
    late = @game # 14:00
    early = Game.create!(game_day: @game_day, home_team: @home, guest_team: @guest, start_time: '9:30')
    open_time = Game.create!(game_day: @game_day, home_team: @home, guest_team: @guest, start_time: '')
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    ids = JSON.parse(response.body).first['game_days'].first['games'].map { |g| g['id'] }
    assert_equal [early.id, late.id, open_time.id], ids
  end

  # --- Entfallende Serienspiele (#1010) --------------------------------------

  test 'ein Spieltag nur mit entfallendem Serienspiel steht nicht in der Uebersicht' do
    make_series_obsolete!(@game)
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    assert_response :success
    ids = JSON.parse(response.body).flat_map { |g| g['game_days'].map { |gd| gd['id'] } }
    assert_not_includes ids, @game_day.id
  end

  test 'fuer einen Spieltag nur mit entfallendem Serienspiel gibt es keinen Code' do
    make_series_obsolete!(@game)
    login(create(:user, :vm, club_id: @host_club.id))

    post "/api/v2/user/game_days/#{@game_day.id}/secretary_link"

    assert_response :unprocessable_entity
    assert_equal 0, GameDaySecretaryLink.count
  end

  test 'die Uebersicht zaehlt und listet nur stattfindende Spiele' do
    entfaellt = make_series_obsolete!(
      Game.create!(game_day: @game_day, home_team: @home, guest_team: @guest, start_time: '18:00')
    )
    login(create(:user, :vm, club_id: @host_club.id))

    get '/api/v2/user/secretary_game_days'

    day = JSON.parse(response.body).flat_map { |g| g['game_days'] }.find { |gd| gd['id'] == @game_day.id }
    assert_equal 1, day['games_count']
    assert_not_includes day['games'].map { |g| g['id'] }, entfaellt.id
  end

  private

  def login(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
    assert_response :success
  end

  def create_game_day(league, club, date: @date, arena: @arena)
    GameDay.create!(league: league, arena: arena, club: club, number: 1, date: date)
  end

  def count_queries(&block)
    count = 0
    counter = lambda do |_name, _start, _finish, _id, payload|
      count += 1 unless payload[:name] == 'SCHEMA' ||
                        payload[:sql].start_with?('BEGIN', 'COMMIT', 'ROLLBACK')
    end
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record', &block)
    count
  end

  # Ein weiterer Spieltag ohne Halle beim selben Ausrichter, mit drei Spielen
  # und einer eigenen Mannschaft des angemeldeten Teammanagers. Ohne Halle
  # bildet er eine eigene Gruppe und läuft damit durch den Zweig, den der
  # Abfragezähler oben prüft.
  def hall_less_game_day_for(user, number:)
    league = create(:league, game_operation: @go)
    day = GameDay.create!(league: league, arena: nil, club: @host_club,
                          number: number, date: @date)
    home = create(:team, league: league, club: @host_club)
    3.times do |i|
      game = Game.create!(game_day: day, home_team: home,
                          guest_team: create(:team, league: league, club: create(:club)),
                          start_time: "1#{i}:00")
      # Mit veröffentlichter Ansetzung, damit der Zähler auch das Vorladen der
      # Schiedsrichter und des Coaches prüft (game_day_games_json).
      publish_assignment(game, referee1: create(:referee), referee2: create(:referee), coach: create(:referee))
    end
    user.update!(teams: user.teams + [home.id])
    day
  end

  # Zweiter Spieltag in derselben Halle am selben Tag – die Konstellation, um
  # die es geht: zwei Ligen hintereinander, ein Sekretariat.
  def build_parallel_game_day(game_operation)
    league = create(:league, game_operation: game_operation)
    day = create_game_day(league, @host_club)
    Game.create!(game_day: day,
                 home_team: create(:team, league: league, club: @host_club),
                 guest_team: create(:team, league: league, club: @guest_club),
                 start_time: '16:00')
    day
  end

  # Ebenfalls dieselbe Halle am selben Tag, aber mit fremdem Ausrichter und
  # fremden Mannschaften: nichts daran gehört dem Verein aus dem Setup.
  def build_foreign_game_day
    club = create(:club)
    league = create(:league, game_operation: @other_go)
    day = create_game_day(league, club)
    Game.create!(game_day: day,
                 home_team: create(:team, league: league, club: club),
                 guest_team: create(:team, league: league, club: create(:club)),
                 start_time: '18:00')
    day
  end

  def publish_assignment(game, **people)
    RefereeAssignment.create!(game: game, status: 'published', published_at: Time.current, **people)
  end
end
