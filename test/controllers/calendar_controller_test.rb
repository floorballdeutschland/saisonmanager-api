require 'test_helper'

# Kalender-Abos (ICS) für Mannschaft, Liga und Einzelspiel.
#
# Die verlinkten Adressen waren nie erreichbar: Sie lagen auf Wurzelebene
# (`/calendar/...`), und nginx reicht nur /api und /verband an Rails weiter.
# Zusätzlich verlangte der ICS-Weg einen X-Api-Key, den kein Kalender-Programm
# mitschicken kann. Beide Hälften prüft dieser Test, sonst sieht ein Abo auch
# nach dem Fix nur scheinbar behoben aus.
class CalendarControllerTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting)
    @sa = create(:state_association)
    @go = create(:game_operation, state_association_id: @sa.id)
    @league = create(:league, game_operation: @go)
    @club = create(:club)
    @home = create(:team, league: @league, club: @club)
    @guest = create(:team, league: @league, club: @club)
  end

  test 'ein Mannschaftskalender kommt ohne API-Key' do
    game = game_with(start_time: '14:00')

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_includes response.body, 'BEGIN:VCALENDAR'
    assert_includes response.body, "sm_game_#{game.id}"
  end

  # Kalender-Programme entscheiden am Content-Type, ob sie ein Abo annehmen.
  # `render plain:` allein schickte text/plain.
  test 'der Kalender wird als text/calendar ausgeliefert' do
    game_with(start_time: '14:00')

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_equal 'text/calendar', response.media_type
  end

  # Der Anpfiff ist deutsche Ortszeit, und die Datei muss das auch sagen. Ohne
  # TZID schrieb die Bibliothek `DTSTART:20260905T140000` ohne Zone und ohne Z,
  # also eine „floating time": Ein Kalender-Programm liest sie als Ortszeit des
  # Betrachters. In Deutschland fiel das nicht auf, ein Abonnent in London hatte
  # den Anpfiff eine Stunde daneben. Die beigelegte VTIMEZONE half nicht, weil
  # kein Termin sie referenzierte.
  test 'Anpfiff und Spielende tragen die Zeitzone Europe/Berlin' do
    game_with(start_time: '14:00')

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    # Nur der Termin, nicht die ganze Datei: In der VTIMEZONE steht planmäßig
    # ein DTSTART ohne TZID, dort beschreibt es die Umstellungsregel selbst.
    termin = vevents(response.body).first
    assert_includes termin, 'DTSTART;TZID=Europe/Berlin:20260905T140000'
    assert_match(%r{DTEND;TZID=Europe/Berlin:20260905T\d{6}}, termin)
    assert_no_match(/^DTSTART:/, termin)
    assert_no_match(/^DTEND:/, termin)
  end

  # Gegenprobe zur TZID: Die VTIMEZONE muss die Zone auch beilegen, sonst
  # verweist der Termin auf eine Zone, die die Datei nicht kennt.
  test 'die referenzierte Zone liegt als VTIMEZONE bei' do
    game_with(start_time: '14:00')

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_includes response.body, 'BEGIN:VTIMEZONE'
    assert_includes response.body, 'TZID:Europe/Berlin'
  end

  # RFC 5545 verlangt CREATED und LAST-MODIFIED in UTC, also mit Z. Die
  # Bibliothek hängt das Z nur an, wenn die TZID 'UTC' lautet; ein bloßer
  # UTC-Zeitstempel wurde sonst ebenfalls als floating time geschrieben.
  test 'CREATED und LAST-MODIFIED stehen in UTC' do
    game_with(start_time: '14:00')

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    body = unfold(response.body)
    assert_match(/^CREATED:\d{8}T\d{6}Z$/, body)
    assert_match(/^LAST-MODIFIED:\d{8}T\d{6}Z$/, body)
  end

  # Manche Kalender-Programme lassen die Endung weg und fragen mit Accept: */*.
  test 'ein Abo ohne .ics-Endung bekommt ebenfalls einen Kalender' do
    game_with(start_time: '14:00')

    get "/api/v2/calendar/teams/#{@home.id}"

    assert_response :success
    assert_includes response.body, 'BEGIN:VCALENDAR'
  end

  test 'Liga- und Spielkalender kommen ohne API-Key' do
    game = game_with(start_time: '14:00')

    get "/api/v2/calendar/leagues/#{@league.id}.ics"
    assert_response :success
    assert_includes response.body, "sm_game_#{game.id}"

    get "/api/v2/calendar/games/#{game.id}.ics"
    assert_response :success
    assert_includes response.body, "sm_game_#{game.id}"
  end

  # Vorher HTTP 500 (Sentry SAISONMANAGER-29): `events.first.dtstart` auf einer
  # leeren Liste. Betraf jede Mannschaft ohne Termine, am Saisonanfang also alle.
  test 'eine Mannschaft ohne Spiele liefert einen leeren Kalender statt 500' do
    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_includes response.body, 'BEGIN:VCALENDAR'
    assert_not_includes response.body, 'BEGIN:VEVENT'
  end

  # Ein Spiel ohne Anpfiffzeit hat kein dtstart (Game#start_date ist nil, wenn
  # Datum oder Startzeit fehlen). Es darf den Kalender nicht kippen und gehört
  # auch nicht als Termin ohne Zeitpunkt hinein.
  test 'ein Spiel ohne Anpfiffzeit fällt aus dem Kalender statt ihn zu kippen' do
    ohne_zeit = game_with(start_time: nil)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_not_includes response.body, "sm_game_#{ohne_zeit.id}"
    assert_not_includes response.body, 'BEGIN:VEVENT'
  end

  test 'ein Spiel mit Zeit bleibt neben einem Spiel ohne Zeit im Kalender' do
    mit_zeit = game_with(start_time: '14:00')
    ohne_zeit = game_with(start_time: nil, number: 2)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_includes response.body, "sm_game_#{mit_zeit.id}"
    assert_not_includes response.body, "sm_game_#{ohne_zeit.id}"
  end

  # Vorher HTTP 500 (Sentry SAISONMANAGER-3Q): `game_day.league` in Game#league,
  # aufgerufen aus `game_title`. Eine einzige solche Begegnung riss das
  # komplette Abo mit — das Kalender-Programm bekam gar keine Termine mehr,
  # auch nicht die gesunden daneben.
  #
  # `update_column` statt eines gelöschten Spieltags, weil genau das der Zustand
  # auf Prod ist: `games.game_day_id` hat einen Fremdschlüssel, ist aber
  # nullable. Ein Spieltag lässt sich also nicht unter seinen Spielen
  # weglöschen (beide Löschpfade räumen ohnehin erst die Spiele ab) — wohl aber
  # steht die Spalte leer. Fünf Spiele auf Prod sind so, alle `legacy = true`,
  # also aus dem Altdaten-Import, der die Modell-Validierung nie durchlief.
  # Ein Test, der stattdessen `GameDay.delete_all` versucht, läuft in eine
  # ForeignKeyViolation und prüft den echten Fall nie.
  test 'ein Spiel ohne Spieltag fällt aus dem Kalender statt ihn zu kippen' do
    verwaist = game_with(start_time: '14:00')
    verwaist.update_column(:game_day_id, nil)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_includes response.body, 'BEGIN:VCALENDAR'
    assert_not_includes response.body, "sm_game_#{verwaist.id}"
  end

  test 'ein gesundes Spiel bleibt neben einem Spiel ohne Spieltag im Kalender' do
    gesund = game_with(start_time: '14:00')
    verwaist = game_with(start_time: '16:00', number: 2)
    verwaist.update_column(:game_day_id, nil)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_includes response.body, "sm_game_#{gesund.id}"
    assert_not_includes response.body, "sm_game_#{verwaist.id}"
  end

  # Zweite Stufe derselben Lücke: Der Spieltag steht, aber seine Liga fehlt.
  # `game_days.league_id` ist genauso nullable wie `games.game_day_id`, und
  # `game_title` braucht `league.name` und `league.game_operation.short_name`.
  test 'ein Spiel mit Spieltag ohne Liga fällt aus dem Kalender' do
    ohne_liga = game_with(start_time: '14:00')
    ohne_liga.game_day.update_column(:league_id, nil)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_includes response.body, 'BEGIN:VCALENDAR'
    assert_not_includes response.body, "sm_game_#{ohne_liga.id}"
  end

  # Auch der Einzelspiel-Kalender darf nicht kippen: derselbe Concern, aber ein
  # eigener Pfad, und beim letzten Fix an dieser Datei fehlte ausgerechnet er.
  test 'auch der Einzelspiel-Kalender übersteht ein Spiel ohne Spieltag' do
    verwaist = game_with(start_time: '14:00')
    verwaist.update_column(:game_day_id, nil)

    get "/api/v2/calendar/games/#{verwaist.id}.ics"

    assert_response :success
    assert_includes response.body, 'BEGIN:VCALENDAR'
    assert_not_includes response.body, 'BEGIN:VEVENT'
  end

  # Der Spieltag gehoert an den Anfang der SUMMARY: Kalender-Programme kuerzen
  # den Titel in der Monats- und Wochenansicht, hinten angehaengt waere die
  # Nummer dort nicht zu sehen.
  #
  # Das Komma steht in der Datei als `\,`: ICS maskiert Kommata im Textwert.
  # Eine Erwartung mit nacktem Komma ginge an der echten Zeile vorbei.
  test 'die SUMMARY fuehrt den Spieltag an erster Stelle' do
    game_with(start_time: '14:00', number: 3)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    termin = vevents(response.body).first
    assert_includes termin, "SUMMARY:3. Spieltag\\, #{@home.name} - #{@guest.name} ("
  end

  # Der Liga- und der Einzelspielkalender laufen ueber denselben Concern, aber
  # eigene Controller-Pfade; beim letzten Fix an dieser Datei fehlte
  # ausgerechnet einer der drei.
  test 'auch Liga- und Einzelspielkalender fuehren den Spieltag' do
    game = game_with(start_time: '14:00', number: 5)

    get "/api/v2/calendar/leagues/#{@league.id}.ics"
    assert_response :success
    assert_includes vevents(response.body).first, 'SUMMARY:5. Spieltag\\, '

    get "/api/v2/calendar/games/#{game.id}.ics"
    assert_response :success
    assert_includes vevents(response.body).first, 'SUMMARY:5. Spieltag\\, '
  end

  # `game_days.number` ist nullable und hat keine Presence-Validierung: Die
  # Verwaltung darf einen Spieltag ohne Nummer anlegen, Altbestaende tragen sie
  # teils nicht. Dann faellt das Praefix ersatzlos weg — „. Spieltag", was
  # League#game_day_title fuer nil liefert, waere schlechter als gar kein
  # Spieltag im Titel.
  test 'ein Spieltag ohne Nummer bekommt kein Praefix' do
    game_with(start_time: '14:00', number: nil)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    termin = vevents(response.body).first
    assert_includes termin, "SUMMARY:#{@home.name} - #{@guest.name} ("
    assert_no_match(/Spieltag/, termin)
  end

  # Die 0 ist kein Spieltag: Der Spielplan-Import schreibt `row['A'].to_i`, eine
  # nicht numerische Zelle in der Spieltagsspalte wird damit zur 0. `0.present?`
  # ist in Ruby wahr, eine Pruefung auf Anwesenheit statt auf eine positive Zahl
  # schriebe hier „0. Spieltag".
  test 'die Spieltagsnummer 0 bekommt kein Praefix' do
    game_with(start_time: '14:00', number: 0)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_no_match(/Spieltag/, vevents(response.body).first)
  end

  # Die Beschriftung kommt aus League#game_day_title, derselben Quelle wie die
  # oeffentliche Spielseite. In einem Pokal (Kategorie 3 oder 4 und Modus
  # Pokal, #1007) heisst der siebte Spieltag dort „Finale", nicht „7.
  # Spieltag" — der Kalender verweist auf genau diese Ansicht und darf sie
  # nicht anders benennen.
  test 'eine Pokal-Kategorie nennt die Runde statt der Spieltagsnummer' do
    @league.update_columns(league_category_id: '4', league_modus: 'cup')
    game_with(start_time: '14:00', number: 7)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    termin = vevents(response.body).first
    assert_includes termin, 'SUMMARY:Finale\\, '
    assert_no_match(/Spieltag/, termin)
  end

  test 'die Phase des Spieltags steht im Kalendertermin (#1007)' do
    game = game_with(start_time: '14:00', number: 2)
    game.game_day.update!(stage: 'semifinal')

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_includes vevents(response.body).first, 'SUMMARY:Halbfinale\\, '
  end

  # Derselbe Ausfall wie bei den fehlenden Verknuepfungen weiter oben, aber eine
  # andere Ursache: nicht eine leere Fremdschluesselspalte, sondern ein
  # Textwert, der keinen Zeitpunkt ergibt. Die Anpfiffzeit wird weder im Modell
  # noch in der Datenbank geprueft; Time.new scheitert dann mit ArgumentError,
  # und vorher hiess das HTTP 500 fuer das gesamte Abo (Sentry
  # SAISONMANAGER-2T), also auch fuer jede gesunde Begegnung daneben.
  #
  # `16:99` ist einer der beiden echten Werte aus der Produktion (Spiel 3864,
  # Liga 402; der andere ist `12:585` in Spiel 16179, Liga 680) -- ein
  # ausgedachter Wert liefe Gefahr, eine andere Fehlerklasse zu treffen als die
  # gemeldete.
  #
  # Nicht jeder unsinnige Wert faellt darunter: Ein 30. Februar wirft nicht,
  # Time.new rechnet ihn still auf den 2. Maerz um, und die Stunde 24 ist mit
  # Minute 0 sogar zulaessig. Der Riegel greift genau dort, wo sonst die
  # Antwort zerbricht.
  test 'ein Spiel mit unmöglicher Anpfiffzeit kippt das Liga-Abo nicht' do
    gesund = game_with(start_time: '14:00')
    unmoeglich = game_with(start_time: '16:99', number: 2)

    get "/api/v2/calendar/leagues/#{@league.id}.ics"

    assert_response :success
    assert_includes response.body, "sm_game_#{gesund.id}"
    assert_not_includes response.body, "sm_game_#{unmoeglich.id}"
  end

  # Derselbe Concern, aber ein eigener Controller-Weg. Die Gegenprobe steht
  # hier, weil an dieser Datei schon einmal ein Fix nur zwei der drei
  # Abo-Adressen erwischt hat (api#365, fehlender Preload am Einzelspiel).
  test 'auch das Mannschafts-Abo übersteht eine unmögliche Anpfiffzeit' do
    gesund = game_with(start_time: '14:00')
    unmoeglich = game_with(start_time: '16:99', number: 2)

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_includes response.body, "sm_game_#{gesund.id}"
    assert_not_includes response.body, "sm_game_#{unmoeglich.id}"
  end

  # Dritte Adresse, damit die Hausregel dieser Datei gewahrt bleibt: Das
  # Einzelspiel-Abo laeuft ueber denselben Concern, aber einen eigenen
  # Controller. Hier bleibt der Kalender leer, weil es kein gesundes Spiel
  # daneben gibt -- gekippt werden darf er trotzdem nicht.
  test 'auch das Einzelspiel-Abo uebersteht eine unmoegliche Anpfiffzeit' do
    unmoeglich = game_with(start_time: '16:99')

    get "/api/v2/calendar/games/#{unmoeglich.id}.ics"

    assert_response :success
    assert_includes response.body, 'BEGIN:VCALENDAR'
    assert_not_includes response.body, 'BEGIN:VEVENT'
  end

  # Gegenprobe gegen einen zu breiten rescue: Eine gepflegte Zeit muss weiter
  # als Zeitpunkt herauskommen, nicht still als nil.
  test 'Game#start_date liefert für eine gültige Zeit weiterhin den Anpfiff' do
    game = game_with(start_time: '14:00')

    erwartet = Time.find_zone!('Europe/Berlin').parse("#{game.game_day.date} 14:00")
    assert_equal erwartet, game.start_date
  end

  # Gegenprobe zum Key-Verzicht: Er gilt nur für die Kalender-Actions. Die
  # JSON-Endpunkte derselben Controller müssen weiter einen Key verlangen, sonst
  # hätte der Fix die öffentliche API nebenbei geöffnet.
  test 'der Key-Verzicht gilt nicht für die JSON-Endpunkte' do
    game = game_with(start_time: '14:00')

    get "/api/v2/leagues/#{@league.id}.json"
    assert_response :unauthorized

    get "/api/v2/games/#{game.id}.json"
    assert_response :unauthorized

    get "/api/v2/teams/#{@home.id}/stats.json"
    assert_response :unauthorized
  end

  # Der Endpunkt verlangt keinen API-Schlüssel, es gibt also keine Grenze je
  # Schlüssel, die den Aufwand deckelt. Der Cache-Header ist damit die einzige
  # Bremse gegen wiederholte Abrufe desselben Abos.
  test 'der Kalender ist eine Stunde öffentlich cachebar' do
    game_with(start_time: '14:00')

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    assert_match(/max-age=3600/, response.headers['Cache-Control'])
    assert_match(/public/, response.headers['Cache-Control'])
  end

  # Ein Kalender-Abo läuft unbeaufsichtigt und ohne API-Schlüssel: Kalender-
  # Programme fragen von selbst regelmäßig nach. Ohne Preloading kostet jedes
  # Spiel rund sechs Abfragen (Spieltag, Halle, Liga, Spielbetrieb, zwei
  # Mannschaften). Der Test hält fest, dass mehr Spiele die Abfragezahl nicht
  # mitwachsen lassen — sonst schleicht sich genau das N+1 zurück, das im
  # Spielplan rund 70.000 Meldungen erzeugt hat.
  test 'die Abfragezahl wächst nicht mit der Anzahl der Spiele' do
    game_with(start_time: '14:00')
    queries_for_one = count_queries { get "/api/v2/calendar/teams/#{@home.id}.ics" }
    assert_response :success

    4.times { |i| game_with(start_time: '16:00', number: i + 2) }
    queries_for_five = count_queries { get "/api/v2/calendar/teams/#{@home.id}.ics" }

    assert_response :success
    assert_equal 5, response.body.scan('BEGIN:VEVENT').size
    assert_equal queries_for_one, queries_for_five,
                 "Abfragen: #{queries_for_one} bei einem Spiel, #{queries_for_five} bei fünf — Preloading fehlt"
  end

  # Der Preload muss an allen drei Kalender-Pfaden hängen, nicht nur an zweien.
  # Beim ersten Anlauf fehlte er ausgerechnet am Einzelspiel, weil die Änderung
  # nicht mit committet wurde – ein Test, der nur den Mannschaftskalender misst,
  # hätte das durchgelassen.
  test 'auch Liga- und Spielkalender laden ihre Assoziationen vor' do
    game = game_with(start_time: '14:00')
    4.times { |i| game_with(start_time: '16:00', number: i + 2) }

    liga_queries = count_queries { get "/api/v2/calendar/leagues/#{@league.id}.ics" }
    assert_response :success
    assert_equal 5, response.body.scan('BEGIN:VEVENT').size

    einzel_queries = count_queries { get "/api/v2/calendar/games/#{game.id}.ics" }
    assert_response :success

    # Fünf Spiele über wenige vorgeladene Abfragen; ohne Preload wären es rund
    # sechs je Spiel. Die Grenze ist bewusst grob, geprüft wird die
    # Größenordnung, nicht eine exakte Zahl.
    assert_operator liga_queries, :<, 15, "Liga-Kalender: #{liga_queries} Abfragen, Preloading fehlt"
    assert_operator einzel_queries, :<, 10, "Spiel-Kalender: #{einzel_queries} Abfragen, Preloading fehlt"
  end

  # Dieselbe Fehlerklasse eine Ebene tiefer: `leagues.game_operation_id` ist im
  # Schema nullable, `game_title` liest dort `short_name` und `url` den `slug`.
  # Ohne den Riegel riss eine Liga ohne Verband das Abo genauso mit wie ein
  # Spiel ohne Spieltag, und zwar zusaetzlich im Liga-Abo, das der INNER JOIN
  # sonst schuetzt.
  test 'Liga ohne Spielbetrieb kippt das Abo nicht' do
    gesund = game_with(start_time: '14:00')

    waise = create(:league, game_operation: @go)
    waise.update_column(:game_operation_id, nil)
    tag = GameDay.create!(
      league: waise, arena: create(:arena), club: @club, number: 9, date: '2026-09-06'
    )
    Game.create!(
      game_day: tag, home_team: @home, guest_team: @guest, start_time: '16:00',
      started: false, ended: false, forfait: 0, overtime: false, legacy: false,
      events: [], players: { 'home' => [], 'guest' => [] }
    )

    get "/api/v2/calendar/teams/#{@home.id}.ics"

    assert_response :success
    # Das gesunde Spiel steht drin, das kaputte faellt still heraus.
    assert_includes response.body, "sm_game_#{gesund.id}"
  end

  private

  # ICS faltet Zeilen nach 75 Zeichen um (Fortsetzung mit einem Leerzeichen)
  # und trennt sie mit CRLF. Eine Prüfung auf Zeilenanfang oder Zeilenende muss
  # deshalb auf dem entfalteten Text mit normalen Umbrüchen laufen, sonst
  # schlägt sie am \r fehl oder zufällig je nach Länge des Nachbarfeldes.
  # Die VEVENT-Blöcke, entfaltet. Eine Prüfung „steht nicht in der Datei" muss
  # sich auf den Termin beschränken, sonst trifft sie die VTIMEZONE mit.
  def vevents(body)
    unfold(body).scan(/BEGIN:VEVENT\n(.*?)END:VEVENT/m).flatten
  end

  def unfold(body)
    body.gsub(/\r\n[ \t]/, '').gsub("\r\n", "\n")
  end

  def count_queries(&block)
    count = 0
    counter = lambda do |_name, _start, _finish, _id, payload|
      count += 1 unless payload[:name] == 'SCHEMA' || payload[:sql].start_with?('BEGIN', 'COMMIT', 'ROLLBACK')
    end
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record', &block)
    count
  end

  def game_with(start_time:, number: 1)
    game_day = GameDay.create!(
      league: @league, arena: create(:arena), club: @club, number:, date: '2026-09-05'
    )
    Game.create!(
      game_day:, home_team: @home, guest_team: @guest, start_time:,
      started: false, ended: false, forfait: 0, overtime: false, legacy: false,
      events: [], players: { 'home' => [], 'guest' => [] }
    )
  end
end
