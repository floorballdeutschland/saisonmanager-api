# frozen_string_literal: true

require 'test_helper'

# Verifiziert die reinen Transformationen des Alt-Import-PoC anhand eines echten
# Spiels aus dem MariaDB-Dump (fvd_2012_2013, Begegnung 488, Endstand 3:5).
# Spaltennamen und Werte entsprechen 1:1 dem Alt-Schema.
class LegacyImport::TransformerTest < ActiveSupport::TestCase # rubocop:disable Style/ClassAndModuleChildren
  # Spaltenreihenfolge einer global_*_ereignis-Zeile (ohne id_begegnung).
  EREIGNIS_COLS = %w[
    id_ereignis zeile nr_team1 ass_team1 periode zeit
    tore_team1 tore_team2 id_strafe id_strafcode nr_team2 ass_team2
  ].freeze

  # Baut eine ereignis-Zeile aus den Spaltenwerten. Vor der Konstante definiert,
  # weil EREIGNIS_488 sie zur Ladezeit aufruft.
  def self.e(*cols)
    EREIGNIS_COLS.zip(cols).to_h.merge('id_begegnung' => 488)
  end

  # Begegnung 488 (fvd_2012_2013), Reihenfolge bewusst gemischt → testet die
  # Sortierung nach `zeile`.
  EREIGNIS_488 = [
    e(10_379, 5, 18, 0, 3, '40:34', 1, 4, 0, 0, 0, 0),
    e(10_375, 1, 0, 0, 1, '9:56', 0, 1, 0, 0, 77, 29),
    e(10_382, 8, 12, 18, 3, '55:22', 3, 5, 0, 0, 0, 0),
    e(10_376, 2, 0, 0, 2, '25:21', 0, 2, 0, 0, 24, 77),
    e(10_380, 6, 7, 0, 3, '45:04', 2, 4, 0, 0, 0, 0),
    e(10_377, 3, 0, 0, 2, '29:31', 0, 3, 0, 0, 96, 21),
    e(10_381, 7, 0, 0, 3, '51:06', 2, 5, 0, 0, 9, 41),
    e(10_378, 4, 0, 0, 2, '30:21', 0, 4, 0, 0, 32, 21)
  ].freeze

  # global_*_mitspieler (Spalten: id_mitspieler, id_begegnung, id_spieler,
  # trikotnr, torwart, kapitain, team, name, vorname).
  MITSPIELER_488 = [
    { 'id_spieler' => 476, 'trikotnr' => 1, 'torwart' => 1, 'kapitain' => 0, 'team' => 1, 'name' => 'Jäger', 'vorname' => 'Louis' },
    { 'id_spieler' => 5163, 'trikotnr' => 18, 'torwart' => 0, 'kapitain' => 0, 'team' => 1, 'name' => 'Faber', 'vorname' => 'Christian' },
    { 'id_spieler' => 487, 'trikotnr' => 12, 'torwart' => 0, 'kapitain' => 0, 'team' => 1, 'name' => 'Westermann', 'vorname' => 'Marcel' },
    { 'id_spieler' => 0, 'trikotnr' => 77, 'torwart' => 0, 'kapitain' => 1, 'team' => 2, 'name' => 'Gast', 'vorname' => 'Spieler' }
  ].freeze

  # ── build_events ──────────────────────────────────────────────────────────────
  test 'build_events sortiert nach Zeile und ergibt den korrekten Endstand 3:5' do
    events = LegacyImport::Transformer.build_events(EREIGNIS_488)

    assert_equal 8, events.size
    assert_equal((10_375..10_382).to_a, events.map { |ev| ev['id'] }) # nach zeile sortiert
    assert_equal 3, events.last['home_goals']
    assert_equal 5, events.last['guest_goals']
  end

  test 'build_events erkennt das Tor-Team über den Spielstand-Sprung' do
    events = LegacyImport::Transformer.build_events(EREIGNIS_488)

    first = events.first # 0:1, Gast #77 Assist #29
    assert_equal 'guest', first['event_team']
    assert_equal 'goal', first['event_type']
    assert_equal 77, first['guest_number']
    assert_equal 29, first['guest_assist']
    assert_nil first['home_number']

    home_goal = events.find { |e| e['id'] == 10_379 } # 1:4, Heim #18
    assert_equal 'home', home_goal['event_team']
    assert_equal 18, home_goal['home_number']
    assert_nil home_goal['home_assist'] # ass_team1 war 0
  end

  test 'build_events übernimmt Assists nur wenn vorhanden' do
    events = LegacyImport::Transformer.build_events(EREIGNIS_488)
    last = events.last # 3:5, Heim #12 Assist #18
    assert_equal 12, last['home_number']
    assert_equal 18, last['home_assist']
  end

  test 'build_events mappt Strafen auf penalty_id und penalty_code_id' do
    strafe = self.class.e(20_000, 9, 14, 0, 3, '58:00', 3, 5, 2, 907, 0, 0) # id_strafe=2 (5'), code 907
    events = LegacyImport::Transformer.build_events([strafe])

    pen = events.first
    assert_equal 'penalty', pen['event_type']
    assert_equal 3, pen['penalty_id'] # alt 2 (5') → neu 3
    assert_equal 907, pen['penalty_code_id']
    assert_equal 'home', pen['event_team'] # nr_team1 gesetzt
    assert_equal 14, pen['home_number']
  end

  # ── #936: row, 0:0-Strafen, Torzuordnung nach Strafen ─────────────────────────
  # 2:1, dann eine Heimstrafe, an der das Altsystem 0:0 notiert hat, dann trifft der
  # Gast zum 2:2. Vorher galt der Ausgleich als Heimtor, und die Nummer kam aus der
  # leeren Heimspalte.
  STRAFE_ZWISCHEN_TOREN = [
    e(1, 1, 10, 0, 1, '05:00', 1, 0, 0, 0, 0, 0),
    e(2, 2, 11, 0, 1, '10:00', 2, 0, 0, 0, 0, 0),
    e(3, 3, 0, 0, 2, '25:00', 2, 1, 0, 0, 7, 0),
    e(4, 4, 5, 0, 2, '30:00', 0, 0, 1, 0, 0, 0),
    e(5, 5, 0, 0, 3, '50:00', 2, 2, 0, 0, 9, 8)
  ].freeze

  test 'build_events schreibt row in zeile-Reihenfolge' do
    events = LegacyImport::Transformer.build_events(EREIGNIS_488)

    assert_equal((1..8).to_a, events.map { |ev| ev['row'] })
    assert_equal([1, 2, 3, 4, 5, 6, 7, 8], events.map { |ev| EREIGNIS_488.find { |r| r['id_ereignis'] == ev['id'] }['zeile'] })
  end

  test 'build_events gibt einer 0:0-Strafe nach Toren den laufenden Stand' do
    strafe = LegacyImport::Transformer.build_events(STRAFE_ZWISCHEN_TOREN)[3]

    assert_equal 'penalty', strafe['event_type']
    assert_equal [2, 1], [strafe['home_goals'], strafe['guest_goals']]
    assert_equal 'home', strafe['event_team']
  end

  test 'build_events ordnet ein Tor nach einer 0:0-Strafe der richtigen Mannschaft zu' do
    ausgleich = LegacyImport::Transformer.build_events(STRAFE_ZWISCHEN_TOREN).last

    assert_equal 'guest', ausgleich['event_team']
    assert_equal 9, ausgleich['guest_number']
    assert_equal 8, ausgleich['guest_assist']
    assert_nil ausgleich['home_number']
  end

  test 'eine 0:0-Strafe am Ende verfaelscht das Endergebnis nicht mehr' do
    rows = STRAFE_ZWISCHEN_TOREN + [self.class.e(6, 6, 0, 0, 3, '58:00', 0, 0, 1, 0, 4, 0)]
    game = Game.new(legacy: true, events: LegacyImport::Transformer.build_events(rows), forfait: 0)

    assert_equal [2, 2], game.result.values_at(:home_goals, :guest_goals)
  end

  test 'eine Strafe mit veraltetem Stand bekommt den laufenden' do
    rows = STRAFE_ZWISCHEN_TOREN.first(3) + [self.class.e(9, 4, 5, 0, 2, '31:00', 1, 0, 1, 0, 0, 0)]
    strafe = LegacyImport::Transformer.build_events(rows).last

    assert_equal [2, 1], [strafe['home_goals'], strafe['guest_goals']]
  end

  test 'eine Torzeile mit 0:0 nach Toren setzt den Stand nicht zurueck' do
    rows = STRAFE_ZWISCHEN_TOREN.first(3) + [self.class.e(9, 4, 0, 0, 3, '59:00', 0, 0, 0, 0, 0, 0),
                                             self.class.e(10, 5, 0, 0, 3, '59:30', 2, 2, 0, 0, 9, 0)]
    events = LegacyImport::Transformer.build_events(rows)

    assert_equal [2, 1], [events[3]['home_goals'], events[3]['guest_goals']]
    assert_equal 'guest', events.last['event_team']
  end

  test 'eine 0:0-Strafe vor dem ersten Tor bleibt 0:0' do
    events = LegacyImport::Transformer.build_events([self.class.e(1, 1, 5, 0, 1, '01:00', 0, 0, 1, 0, 0, 0)])

    assert_equal [0, 0], [events.first['home_goals'], events.first['guest_goals']]
  end

  # ── build_players ───────────────────────────────────────────────────────────────
  test 'build_players gruppiert nach Heim/Gast und übernimmt Trikot/Rolle' do
    players = LegacyImport::Transformer.build_players(MITSPIELER_488)

    assert_equal 3, players['home'].size
    assert_equal 1, players['guest'].size

    goalie = players['home'].find { |p| p['trikot_number'] == 1 }
    assert_equal 476, goalie['player_id']
    assert goalie['goalkeeper']
    assert_equal 'Jäger', goalie['player_name']

    guest = players['guest'].first
    assert_nil guest['player_id'] # id_spieler war 0 → Gastspieler
    assert guest['captain']
    assert_equal 'Gast', guest['player_name']
  end

  test 'build_players bildet alte Spieler-ID via player_id_map auf neue ID ab' do
    players = LegacyImport::Transformer.build_players(MITSPIELER_488, player_id_map: { 476 => 99_001 })
    goalie = players['home'].find { |p| p['trikot_number'] == 1 }
    assert_equal 99_001, goalie['player_id']
  end

  # global_*_betreuer (eine Zeile je Begegnung+Team; betreuer1..5 Freitext,
  # Unterschrift nur für betreuer1).
  BETREUER_488 = [
    { 'id_begegnung' => 488, 'team' => 1, 'betreuer1' => 'Schmidt, Anna', 'betreuer2' => 'Weber, Tom',
      'betreuer3' => nil, 'betreuer4' => nil, 'betreuer5' => nil, 'betreuer1_unterschrift' => 1 },
    { 'id_begegnung' => 488, 'team' => 2, 'betreuer1' => 'Klein, Eva', 'betreuer2' => nil,
      'betreuer3' => nil, 'betreuer4' => nil, 'betreuer5' => nil, 'betreuer1_unterschrift' => 0 }
  ].freeze

  # global_*_spielbericht-Zeile (eine je Begegnung).
  SPIELBERICHT_488 = {
    'id_begegnung' => 488,
    'schiedsrichter1' => 'Müller, Max', 'schiedsrichter2' => 'Lang, Lea',
    'unterschrift_schiri1' => 1, 'unterschrift_schiri2' => 0,
    'unterschrift_kapitain1' => 1, 'unterschrift_kapitain2' => 1,
    'timeout1' => '45:12', 'timeout2' => nil,
    'kommentar' => 'Verspäteter Anpfiff', 'protest' => 0, 'verlaengerung' => 1
  }.freeze

  # ── build_coaches ───────────────────────────────────────────────────────────────
  test 'build_coaches baut den Hash home_team_coaches/guest_team_coaches im Live-Format' do
    coaches = LegacyImport::Transformer.build_coaches(BETREUER_488)

    assert_equal 'Schmidt, Anna', coaches['home']['coach1_string']
    assert_equal 'Weber, Tom', coaches['home']['coach2_string']
    assert coaches['home']['coach1_signed'] # betreuer1_unterschrift = 1
    refute coaches['home'].key?('coach3_string') # leere Betreuer nicht gesetzt

    assert_equal 'Klein, Eva', coaches['guest']['coach1_string']
    refute coaches['guest'].key?('coach1_signed') # Unterschrift = 0
  end

  test 'build_coaches liefert leere Hashes ohne Betreuer' do
    coaches = LegacyImport::Transformer.build_coaches([])
    assert_empty coaches['home']
    assert_empty coaches['guest']
  end

  # ── spielbericht_attrs ────────────────────────────────────────────────────────────
  test 'spielbericht_attrs mappt Schiri-Freitext, Timeouts, Kommentar, Protest, Verlängerung' do
    attrs = LegacyImport::Transformer.spielbericht_attrs(SPIELBERICHT_488)

    assert_equal 'Müller, Max', attrs[:referee1_string]
    assert_equal 'Lang, Lea', attrs[:referee2_string]
    assert attrs[:referee1_signed]
    refute attrs[:referee2_signed]
    assert attrs[:home_captain_signed]
    assert_equal '45:12', attrs[:home_timeout_string]
    refute attrs.key?(:guest_timeout_string) # timeout2 war nil → via compact entfernt
    assert_equal 'Verspäteter Anpfiff', attrs[:record_comment]
    refute attrs[:protest]
    assert attrs[:overtime]
  end

  test 'spielbericht_attrs liefert {} ohne Bericht' do
    assert_empty LegacyImport::Transformer.spielbericht_attrs(nil)
  end

  # global_*_lizenz-Zeile + zugehörige *_lizenzverlauf-Zeilen.
  LIZENZ_42 = {
    'id_lizenz' => 42, 'id_spieler' => 476, 'id_mannschaft' => 7,
    'id_klasse' => 30, 'id_kategorie' => 1, 'weiblich' => 0
  }.freeze

  # Bewusst verkehrt herum → testet die chronologische Sortierung nach timestamp.
  LIZENZVERLAUF_42 = [
    { 'id_lizenz' => 42, 'id_lizenzstatus' => 1, 'timestamp' => '2013-08-05 12:30:00' }, # erteilt
    { 'id_lizenz' => 42, 'id_lizenzstatus' => 2, 'timestamp' => '2013-08-01 10:00:00' }  # beantragt
  ].freeze

  # ── license_attrs ─────────────────────────────────────────────────────────────────
  test 'license_attrs baut einen players.licenses-Eintrag mit chronologischer History' do
    lic = LegacyImport::Transformer.license_attrs(
      LIZENZ_42, LIZENZVERLAUF_42, team_id: 99_007, license_id: 'LIC:fvd:2013_2014:42'
    )

    assert_equal 'LIC:fvd:2013_2014:42', lic['id']
    assert_equal 99_007, lic['team_id']
    assert_equal 'rl', lic['league_class_id'] # id_klasse 30
    assert_equal '1', lic['league_category_id'] # id_kategorie 1 (Passthrough)
    refute lic['female']

    assert_equal 2, lic['history'].size
    assert_equal License::REQUESTED, lic['history'].first['license_status_id'] # beantragt zuerst
    assert_equal License::APPROVED, lic['history'].last['license_status_id']
    assert_equal '2013-08-05T12:30:00', lic['history'].last['created_at'] # Space → ISO-T
  end

  test 'license_attrs mappt Lizenzstatus 1:1 auf die License-Konstanten' do
    verlauf = [{ 'id_lizenz' => 42, 'id_lizenzstatus' => 6, 'timestamp' => '2014-01-01 00:00:00' }]
    lic = LegacyImport::Transformer.license_attrs(LIZENZ_42, verlauf, team_id: 1, license_id: 'x')
    assert_equal License::TRANSFER, lic['history'].first['license_status_id']
  end

  test 'license_attrs kommt ohne Verlauf aus (leere History)' do
    lic = LegacyImport::Transformer.license_attrs(LIZENZ_42, nil, team_id: 1, license_id: 'x')
    assert_equal [], lic['history']
  end

  # ── club_attrs / arena_attrs (Stammdaten-Anlage) ──────────────────────────────────
  test 'club_attrs bildet einen global_verein auf clubs-Attribute ab' do
    verein = { 'name' => 'TSV Calw 1846', 'kurzname' => 'TSV Calw', 'kuerzel' => 'CAL',
               'strasse' => 'Hauptstr.', 'hausnummer' => '1', 'plz' => '75365', 'ort' => 'Calw' }
    attrs = LegacyImport::Transformer.club_attrs(verein)

    assert_equal 'TSV Calw 1846', attrs[:name]
    assert_equal 'TSV Calw', attrs[:short_name]
    assert_equal 'Calw', attrs[:city]
    assert_equal '75365', attrs[:postcode]
    refute attrs.key?(:state_association_id) # kein Alt-Pendant
  end

  test 'club_attrs lässt leere Felder weg' do
    attrs = LegacyImport::Transformer.club_attrs({ 'name' => 'SV Ohne', 'kurzname' => '', 'plz' => '', 'ort' => '' })
    assert_equal 'SV Ohne', attrs[:name]
    refute attrs.key?(:short_name)
    refute attrs.key?(:city)
  end

  test 'arena_attrs bildet einen global_spielort auf arenas-Attribute ab' do
    spielort = { 'name' => 'Sporthalle Mitte', 'strasse' => 'Ringstr.', 'hausnummer' => '7',
                 'plz' => '10115', 'ort' => 'Berlin' }
    attrs = LegacyImport::Transformer.arena_attrs(spielort)

    assert_equal 'Sporthalle Mitte', attrs[:name]
    assert_equal 'Ringstr.', attrs[:street]
    assert_equal '7', attrs[:housenumber]
    assert_equal '10115', attrs[:postcode]
    assert_equal 'Berlin', attrs[:city]
  end

  # ── player_attrs (Stammdaten-Anlage Spieler) ──────────────────────────────────────
  test 'player_attrs bildet einen global_spieler auf players-Attribute ab' do
    spieler = { 'name' => 'Jäger', 'vorname' => 'Louis', 'geb_datum' => '1990-05-17', 'geschlecht' => '1' }
    attrs = LegacyImport::Transformer.player_attrs(spieler)

    assert_equal 'Jäger', attrs[:last_name]
    assert_equal 'Louis', attrs[:first_name]
    assert_equal '1990-05-17', attrs[:birthdate]
    assert_equal 'M', attrs[:gender] # geschlecht 1 = männlich
  end

  test 'player_attrs mappt geschlecht 0 auf W und normalisiert geb_datum auf 10 Zeichen' do
    spieler = { 'name' => 'Muster', 'vorname' => 'Eva', 'geb_datum' => '1988-01-02 00:00:00', 'geschlecht' => '0' }
    attrs = LegacyImport::Transformer.player_attrs(spieler)

    assert_equal 'W', attrs[:gender]
    assert_equal '1988-01-02', attrs[:birthdate] # Zeitanteil abgeschnitten
  end

  test 'player_attrs lässt gender bei fehlendem/unbekanntem geschlecht weg (nicht W)' do
    attrs = LegacyImport::Transformer.player_attrs(
      { 'name' => 'Ohne', 'vorname' => 'Geschlecht', 'geb_datum' => '1990-01-01', 'geschlecht' => '' }
    )
    refute attrs.key?(:gender)
  end

  # ── game_day_attrs (Spieltagsdatum) ─────────────────────────────────────────────
  #
  # Das Datum ging bisher roh durch (`spieltag['datum'].to_s`), obwohl
  # player_attrs das Geburtsdatum längst normalisiert. Der ganze Bestand
  # vergleicht diese Spalte als Zeichenkette.

  test 'game_day_attrs schneidet den Zeitanteil ab, wie player_attrs beim geb_datum' do
    assert_equal '2026-08-11', game_day_attrs_for('2026-08-11 00:00:00')[:date]
  end

  test 'game_day_attrs normalisiert abweichende Schreibweisen auf JJJJ-MM-TT' do
    assert_equal '2026-08-11', game_day_attrs_for('11.08.2026')[:date]
    assert_equal '2026-08-11', game_day_attrs_for('2026-8-11')[:date]
    assert_equal '2026-08-11', game_day_attrs_for('  2026-08-11  ')[:date]
  end

  # Bewusst kein stilles nil: Der Spieltag käme sonst ohne Datum in die
  # Datenbank und niemand erfährt davon. So läuft der Wert in die Validierung
  # von GameDay und der Import scheitert laut.
  test 'game_day_attrs laesst ein unlesbares Datum stehen, statt es zu verwerfen' do
    assert_equal 'Sommerpause', game_day_attrs_for('Sommerpause')[:date]
  end

  # Date.parse ist großzügig bis zur Selbstschädigung: "12" wird zum 12. des
  # LAUFENDEN Monats, "1.1.26" zu 2026-01-01. Ein erfundenes, plausibel
  # aussehendes Datum wäre schlimmer als der Rohwert, weil es danach nirgends
  # mehr auffällt.
  test 'game_day_attrs erfindet aus einer Bruchstueckangabe kein Datum' do
    assert_equal '12', game_day_attrs_for('12')[:date]
    assert_equal '1.1.26', game_day_attrs_for('1.1.26')[:date]
    assert_equal '31.02.', game_day_attrs_for('31.02.')[:date]
  end

  test 'game_day_attrs laesst ein fehlendes Datum weg' do
    refute game_day_attrs_for(nil).key?(:date)
    refute game_day_attrs_for('').key?(:date)
  end

  # ── league_attrs (Vokabular) ────────────────────────────────────────────────────
  test 'league_attrs mappt Klasse, Feldgröße, Saison und setzt legacy_league' do
    liga = {
      'id_liga' => 5, 'id_spielsystem' => 1, 'id_klasse' => 30, 'id_kategorie' => 1,
      'id_saison' => 5, 'name' => 'Regionalliga Nord', 'kurzname' => 'RL Nord',
      'weiblich' => 0, 'ordnungsnr' => 3, 'stichtag' => nil, 'klasse_name' => 'Regionalliga'
    }
    attrs = LegacyImport::Transformer.league_attrs(liga, game_operation_id: 1)

    assert_equal '5', attrs[:season_id] # 2013/14
    assert_equal 'rl', attrs[:league_class_id]
    # Alt-Kategorie 1 (Großfeld) wird 1:1 als league_category_id übernommen –
    # League#forfait_goals/#period_count_normal_game/#league_type branchen darauf.
    assert_equal '1', attrs[:league_category_id]
    assert_nil attrs[:field_size]
    assert_equal 'three_point', attrs[:table_modus]
    assert attrs[:legacy_league]
    refute attrs[:female]
  end

  # id_spielsystem muss zusätzlich nach league_system_id: League#won_points und
  # Geschwister rechnen bei legacy_league ausschließlich aus diesem Feld. Blieb
  # es leer, verlor eine 3-Punkte-Liga die Punkte für Unentschieden und
  # Verlängerung (2/0/0/0 statt 3/1/2/1).
  test 'league_attrs legt id_spielsystem auch als league_system_id ab' do
    attrs = LegacyImport::Transformer.league_attrs(liga_row(spielsystem: 1), game_operation_id: 1)

    assert_equal '1', attrs[:league_system_id]
    league = League.new(attrs.slice(:legacy_league, :league_system_id, :table_modus))
    assert_equal [3, 1, 2, 1],
                 [league.won_points, league.draw_points, league.won_overtime_points, league.lost_overtime_points]
  end

  test 'league_attrs laesst league_system_id weg, wenn das Altsystem keins kennt' do
    attrs = LegacyImport::Transformer.league_attrs(liga_row(spielsystem: 0), game_operation_id: 1)

    assert_nil attrs[:league_system_id]
    assert_nil attrs[:table_modus]
  end

  # enable_scorer ist keine Altdatenangabe, sondern eine Anzeigeentscheidung.
  # Der Import setzt es als create_only-Vorgabe, nicht über league_attrs: Die
  # Attribute von hier weist upsert bei jedem Re-Run auch bestehenden Ligen zu,
  # ein zweiter Lauf machte sonst das Ausblenden bei U13 wieder rückgängig.
  test 'league_attrs fasst enable_scorer nicht an' do
    refute LegacyImport::Transformer.league_attrs(liga_row, game_operation_id: 1).key?(:enable_scorer)
  end

  test 'league_attrs flaggt eine unbekannte Klasse als nicht gemappt' do
    liga = { 'id_klasse' => 9999, 'id_kategorie' => 2, 'id_saison' => 4, 'id_spielsystem' => 2,
             'name' => 'Sonderliga', 'kurzname' => 'SL', 'weiblich' => 0, 'ordnungsnr' => 1 }
    attrs = LegacyImport::Transformer.league_attrs(liga, game_operation_id: 1)
    assert_nil attrs[:league_class_id]
    assert_equal '2', attrs[:league_category_id] # KF, Passthrough
  end

  private

  def liga_row(spielsystem: 1)
    { 'id_liga' => 5, 'id_spielsystem' => spielsystem, 'id_klasse' => 30, 'id_kategorie' => 1,
      'id_saison' => 5, 'name' => 'Regionalliga Nord', 'kurzname' => 'RL Nord',
      'weiblich' => 0, 'ordnungsnr' => 3, 'klasse_name' => 'Regionalliga' }
  end

  def game_day_attrs_for(datum)
    LegacyImport::Transformer.game_day_attrs(
      { 'spieltag_nr' => 1, 'datum' => datum }, league_id: 1, arena_id: nil, club_id: nil
    )
  end
end
