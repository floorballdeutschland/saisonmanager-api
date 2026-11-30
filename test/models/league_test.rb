require 'test_helper'

class LeagueTest < ActiveSupport::TestCase
  # ---------------------------------------------------------------------------
  # age_eligible? (Stichtag-Spielberechtigung)
  # ---------------------------------------------------------------------------

  test 'age_eligible?: before_deadline=true erlaubt geboren bis einschließlich Stichtag' do
    l = League.new(deadline: Date.new(2010, 1, 1), before_deadline: true)
    assert l.age_eligible?(Date.new(2010, 1, 1)), 'Stichtag selbst ist spielberechtigt'
    assert l.age_eligible?(Date.new(2009, 12, 31))
    assert_not l.age_eligible?(Date.new(2010, 1, 2))
  end

  test 'age_eligible?: before_deadline=false erlaubt geboren ab einschließlich Stichtag' do
    l = League.new(deadline: Date.new(2010, 1, 1), before_deadline: false)
    assert l.age_eligible?(Date.new(2010, 1, 1))
    assert l.age_eligible?(Date.new(2011, 6, 15))
    assert_not l.age_eligible?(Date.new(2009, 12, 31))
  end

  test 'age_eligible?: akzeptiert weiterhin String-Geburtsdaten' do
    l = League.new(deadline: Date.new(2010, 1, 1), before_deadline: false)
    assert l.age_eligible?('2010-06-01')
    assert_not l.age_eligible?('2009-06-01')
  end

  test 'age_eligible?: ohne Stichtag oder ohne (lesbares) Geburtsdatum keine Sperre' do
    assert League.new(deadline: nil).age_eligible?(Date.new(1990, 1, 1))

    l = League.new(deadline: Date.new(2010, 1, 1), before_deadline: true)
    assert l.age_eligible?(nil)
    assert l.age_eligible?('unbekannt')
  end

  # ---------------------------------------------------------------------------
  # Overage-Regel fuer Spielerinnen (female_overage_years)
  # ---------------------------------------------------------------------------

  test 'age_eligible?: Overage-Regel laesst Spielerinnen ein Jahr aelter zu' do
    l = League.new(deadline: Date.new(2014, 1, 1), before_deadline: false, female_overage_years: 1)

    assert l.age_eligible?(Date.new(2013, 1, 1), 'W'), 'genau ein Jahr vor dem Stichtag'
    assert l.age_eligible?(Date.new(2013, 6, 1), 'w'), 'Kleinschreibung im Altbestand'
    assert_not l.age_eligible?(Date.new(2012, 12, 31), 'W'), 'mehr als ein Jahr zu alt'
  end

  test 'age_eligible?: Overage-Regel gilt nicht fuer Spieler, divers oder ohne Geschlecht' do
    l = League.new(deadline: Date.new(2014, 1, 1), before_deadline: false, female_overage_years: 1)
    dob = Date.new(2013, 6, 1)

    assert_not l.age_eligible?(dob, 'M')
    assert_not l.age_eligible?(dob, 'D')
    assert_not l.age_eligible?(dob, nil)
    assert_not l.age_eligible?(dob), 'ohne Geschlecht bleibt es beim Stichtag'
  end

  test 'age_eligible?: ohne Overage-Regel aendert das Geschlecht nichts' do
    l = League.new(deadline: Date.new(2014, 1, 1), before_deadline: false)
    assert_not l.age_eligible?(Date.new(2013, 6, 1), 'W')
  end

  test 'female_overage?: nur wer allein ueber die Regel spielberechtigt ist' do
    l = League.new(deadline: Date.new(2014, 1, 1), before_deadline: false, female_overage_years: 1)

    assert l.female_overage?(Date.new(2013, 6, 1), 'W')
    assert_not l.female_overage?(Date.new(2014, 1, 1), 'W'), 'am Stichtag regulaer spielberechtigt'
    assert_not l.female_overage?(Date.new(2012, 6, 1), 'W'), 'zu alt, auch mit Regel'
    assert_not l.female_overage?(Date.new(2013, 6, 1), 'M')
    assert_not l.female_overage?(nil, 'W')
    assert_not League.new(deadline: Date.new(2014, 1, 1)).female_overage?(Date.new(2013, 6, 1), 'W')
  end

  test 'female_overage_years: nur 1 bis 9 und nur mit Stichtag geboren ab' do
    l = build(:league, deadline: Date.new(2014, 1, 1), before_deadline: false)

    l.female_overage_years = 0
    assert_not l.valid?
    assert_includes l.errors.attribute_names, :female_overage_years

    l.female_overage_years = 10
    assert_not l.valid?

    l.female_overage_years = 1
    assert l.valid?, l.errors.full_messages.to_sentence

    l.before_deadline = true
    assert_not l.valid?, 'bei geboren bis gibt es nichts zu lockern'

    l.before_deadline = false
    l.deadline = nil
    assert_not l.valid?, 'ohne Stichtag gibt es nichts zu lockern'

    l.female_overage_years = nil
    assert l.valid?, l.errors.full_messages.to_sentence
  end

  # ---------------------------------------------------------------------------
  # minimum_age_met? (Mindestalter, tagesgenau)
  # ---------------------------------------------------------------------------

  test 'minimum_age_met?: greift ab dem Geburtstag, nicht vorher' do
    l = League.new(minimum_age: 15)
    reference = Date.new(2026, 9, 19)

    assert l.minimum_age_met?(Date.new(2011, 9, 16), reference), 'drei Tage nach dem 15. Geburtstag'
    assert l.minimum_age_met?(Date.new(2011, 9, 19), reference), 'der 15. Geburtstag selbst'
    assert_not l.minimum_age_met?(Date.new(2011, 9, 20), reference), 'einen Tag vor dem 15. Geburtstag'
  end

  test 'minimum_age_met?: derselbe Spieler ist vor dem Geburtstag gesperrt und danach frei' do
    l = League.new(minimum_age: 15)
    dob = Date.new(2011, 9, 16)

    assert_not l.minimum_age_met?(dob, Date.new(2026, 8, 20))
    assert l.minimum_age_met?(dob, Date.new(2026, 9, 16))
  end

  # Der Bezugstag kommt aus derselben Quelle wie in der Methode. Mit
  # `15.years.ago.to_date` (also Time.current, im Test UTC) laufen Test und
  # Methode zwischen 22:00 und 24:00 UTC eine Kalenderzeile auseinander und die
  # zweite Zusicherung kippt -- ein Test, der nachts rot wird.
  test 'minimum_age_met?: ohne Referenzdatum zaehlt der heutige deutsche Tag' do
    l = League.new(minimum_age: 15)
    heute = Time.find_zone('Europe/Berlin').today

    assert l.minimum_age_met?(heute - 15.years)
    assert_not l.minimum_age_met?(heute - 15.years + 1.day)
  end

  # Der Server laeuft in UTC, gemeint ist aber der deutsche Kalendertag: In der
  # Nacht des Geburtstags steht Date.current noch auf dem Vortag und haette den
  # Antrag an genau diesem Tag abgewiesen.
  test 'minimum_age_met?: der Stichtag ist der deutsche Tag, nicht der UTC-Tag' do
    l = League.new(minimum_age: 15)
    dob = Date.new(2011, 9, 16)

    # 00:30 deutscher Zeit am Geburtstag = 22:30 UTC am Vortag.
    travel_to Time.utc(2026, 9, 15, 22, 30) do
      assert_equal Date.new(2026, 9, 15), Date.current, 'Annahme des Tests: die Serveruhr steht auf UTC'
      assert l.minimum_age_met?(dob)
    end
  end

  # Wer am Schalttag geboren ist, erreicht das Alter im Nicht-Schaltjahr erst am
  # 01.03.: 2026-02-28 minus 15 Jahre ergibt 2011-02-28, der 29.02. liegt
  # danach. Achtung, DocumentType#age_at rechnet an dieser Stelle andersherum
  # (dort gilt der 28.02. schon als erreicht) -- der Unterschied ist bekannt und
  # hier festgenagelt, damit er nicht unbemerkt kippt.
  test 'minimum_age_met?: Geburtstag am 29.02. zaehlt im Nicht-Schaltjahr ab dem 01.03.' do
    l = League.new(minimum_age: 15)
    dob = Date.new(2012, 2, 29)

    assert_not l.minimum_age_met?(dob, Date.new(2027, 2, 28))
    assert l.minimum_age_met?(dob, Date.new(2027, 3, 1))
    assert l.minimum_age_met?(dob, Date.new(2028, 2, 29)), 'im Schaltjahr am Geburtstag selbst'
  end

  # Der Schalttag als Referenztag: 2028-02-29 minus 15 Jahre ergibt 2013-02-28,
  # weil es den 29.02.2013 nicht gibt.
  test 'minimum_age_met?: Referenztag 29.02. reicht bis zum 28.02. des Jahrgangs' do
    l = League.new(minimum_age: 15)
    reference = Date.new(2028, 2, 29)

    assert l.minimum_age_met?(Date.new(2013, 2, 28), reference)
    assert_not l.minimum_age_met?(Date.new(2013, 3, 1), reference)
  end

  test 'minimum_age_met?: akzeptiert String-Geburtsdaten' do
    l = League.new(minimum_age: 15)
    reference = Date.new(2026, 9, 19)

    assert l.minimum_age_met?('2011-09-16', reference)
    assert_not l.minimum_age_met?('2011-09-20', reference)
  end

  test 'minimum_age_met?: ohne Mindestalter oder ohne (lesbares) Geburtsdatum keine Sperre' do
    assert League.new(minimum_age: nil).minimum_age_met?(Date.new(2020, 1, 1))

    l = League.new(minimum_age: 15)
    assert l.minimum_age_met?(nil)
    assert l.minimum_age_met?('unbekannt')
  end

  # Stichtag und Mindestalter sind zwei Regeln nebeneinander: Das Mindestalter
  # oeffnet keinen Stichtag, der weiter gesetzt ist (Doku in minimum_age_met?).
  test 'Stichtag und Mindestalter gelten unabhaengig voneinander' do
    l = League.new(deadline: Date.new(2011, 9, 1), before_deadline: true, minimum_age: 15)
    dob = Date.new(2011, 9, 16)

    assert l.minimum_age_met?(dob, Date.new(2026, 9, 19))
    assert_not l.age_eligible?(dob), 'der Stichtag sperrt unabhaengig vom Mindestalter weiter'
  end

  test 'minimum_age: 0 und dreistellige Werte sind ungueltig, nil bleibt erlaubt' do
    l = build(:league)

    l.minimum_age = 0
    assert_not l.valid?
    assert_includes l.errors.attribute_names, :minimum_age

    l.minimum_age = 100
    assert_not l.valid?

    l.minimum_age = 15
    assert l.valid?, l.errors.full_messages.to_sentence

    l.minimum_age = nil
    assert l.valid?, l.errors.full_messages.to_sentence
  end

  # ---------------------------------------------------------------------------
  # Pure point calculation methods (no DB needed)
  # ---------------------------------------------------------------------------

  test 'won_points: classic Modus ergibt 3' do
    l = League.new(table_modus: 'classic')
    assert_equal 3, l.won_points
  end

  test 'won_points: non-classic Modus ergibt 10' do
    l = League.new(table_modus: 'points10')
    assert_equal 10, l.won_points
  end

  test 'draw_points: immer 1' do
    assert_equal 1, League.new(table_modus: 'classic').draw_points
    assert_equal 1, League.new(table_modus: 'points10').draw_points
  end

  test 'won_overtime_points: classic ergibt 2' do
    l = League.new(table_modus: 'classic')
    assert_equal 2, l.won_overtime_points
  end

  test 'won_overtime_points: non-classic ergibt 0' do
    l = League.new(table_modus: 'points10')
    assert_equal 0, l.won_overtime_points
  end

  test 'lost_overtime_points: gleich draw_points' do
    l = League.new(table_modus: 'classic')
    assert_equal l.draw_points, l.lost_overtime_points
  end

  # Legacy-League-Zweig: league_system_id trägt das Wertungssystem des
  # Altsystems (1 = 3-Punkte, 2 = 2-Punkte, 4 = "Anderes").
  def legacy_scheme(system_id)
    l = League.new(legacy_league: true, league_system_id: system_id)
    [l.won_points, l.draw_points, l.won_overtime_points, l.lost_overtime_points]
  end

  test 'legacy System 1 ist das 3-Punkte-System' do
    assert_equal [3, 1, 2, 1], legacy_scheme('1')
  end

  # Bis 08/2026 fiel System 2 in denselben Sammelzweig wie 4 und gab null Punkte
  # für ein Unentschieden. Das ist kein 2-Punkte-System.
  test 'legacy System 2 gibt einen Punkt fuer ein Unentschieden' do
    assert_equal [2, 1, 2, 1], legacy_scheme('2')
  end

  test 'legacy System 4 bleibt im Sammelzweig' do
    assert_equal [2, 0, 0, 0], legacy_scheme('4')
  end

  # Die Alt-Importe der Saisons 2 bis 5 liefen ohne dieses Feld; ein leeres Feld
  # darf nicht versehentlich als System 1 gelten (''.to_i und nil.to_i sind 0).
  test 'legacy ohne Wertungssystem bleibt im Sammelzweig' do
    assert_equal [2, 0, 0, 0], legacy_scheme(nil)
    assert_equal [2, 0, 0, 0], legacy_scheme('')
  end

  # ---------------------------------------------------------------------------
  # Spielabschnitte (#316): period_count_normal_game und die davon abgeleiteten
  # Nummern müssen zu period_titles passen, aus der das Formular die Abschnitte
  # anbietet und aus der die gespeicherten Ereignisse ihre Nummer haben.
  # ---------------------------------------------------------------------------

  def assert_periods_match_titles(league)
    titles = league.period_titles
    overtime = titles.find { |t| t[:status_id] == 'extratime' }
    shootout = titles.find { |t| t[:status_id] == 'penalty_shots' }
    assert_equal overtime[:period], league.period_overtime,
                 'Verlängerung muss dieselbe Nummer haben wie in period_titles'
    assert_equal shootout[:period], league.period_penalty_shots,
                 'Penalty-Schießen muss dieselbe Nummer haben wie in period_titles'
  end

  test 'period_count_normal_game: neue Drittel-Liga zählt 3 Abschnitte' do
    l = League.new(legacy_league: false, league_category_id: '', periods: 3)
    assert_equal 3, l.period_count_normal_game
    assert_equal 4, l.period_overtime
    assert_equal 5, l.period_penalty_shots
    assert_periods_match_titles(l)
  end

  test 'period_count_normal_game: neue Hälften-Liga zählt 2 Abschnitte' do
    l = League.new(legacy_league: false, league_category_id: '', periods: 2)
    assert_equal 2, l.period_count_normal_game
    assert_equal 3, l.period_overtime
    assert_equal 4, l.period_penalty_shots
    assert_periods_match_titles(l)
  end

  test 'period_count_normal_game: neue Liga ignoriert league_category_id' do
    # Kopierte Altligen bringen die alte Kategorie mit, sind aber
    # legacy_league=false. Dort muss `periods` entscheiden, sonst widerspricht
    # die Zählung wieder period_titles.
    l = League.new(legacy_league: false, league_category_id: '1', periods: 2)
    assert_equal 2, l.period_count_normal_game
    assert_periods_match_titles(l)

    l = League.new(legacy_league: false, league_category_id: '2', periods: 3)
    assert_equal 3, l.period_count_normal_game
    assert_periods_match_titles(l)
  end

  test 'period_count_normal_game: ohne Angabe bleibt es bei 2 Abschnitten' do
    l = League.new(legacy_league: false, league_category_id: '', periods: nil)
    assert_equal 2, l.period_count_normal_game
    assert_periods_match_titles(l)
  end

  test 'period_count_normal_game: Altliga entscheidet weiter über league_category_id' do
    %w[1 4 102].each do |category|
      l = League.new(legacy_league: true, league_category_id: category, periods: 2)
      assert_equal 3, l.period_count_normal_game, "Kategorie #{category} ist Großfeld"
      assert_equal 5, l.period_penalty_shots
      assert_periods_match_titles(l)
    end

    l = League.new(legacy_league: true, league_category_id: '2', periods: 3)
    assert_equal 2, l.period_count_normal_game
    assert_equal 4, l.period_penalty_shots
    assert_periods_match_titles(l)
  end

  # ---------------------------------------------------------------------------
  # period_titles: Nummerierung folgt der Reihenfolge
  # ---------------------------------------------------------------------------

  test 'period_titles: Nummern steigen in Listenreihenfolge (Drittel und Hälften)' do
    { 3 => 'Drittel-Liga', 2 => 'Hälften-Liga' }.each do |count, label|
      periods = League.new(legacy_league: false, periods: count).period_titles.map { |t| t[:period] }
      assert_equal periods.sort, periods, "#{label}: Abschnitte müssen aufsteigend nummeriert sein"
      assert_equal periods.uniq, periods, "#{label}: keine Nummer doppelt"
    end
  end

  test 'period_titles: Pause trägt die halbe Nummer nach dem Abschnitt davor' do
    [2, 3].each do |count|
      titles = League.new(legacy_league: false, periods: count).period_titles
      titles.each_cons(2) do |previous, current|
        next if current[:running]

        assert_equal previous[:period] + 0.5, current[:period],
                     "#{current[:title]} muss auf #{previous[:title]} folgen"
      end
    end
  end

  # ---------------------------------------------------------------------------
  # class_rank — Ligastufen-Rang für Erst-/Zweitlizenz-Bestimmung (#291, #297)
  # ---------------------------------------------------------------------------

  test 'class_rank: Codes sortieren nach Ligastufe (kleiner = höher)' do
    assert League.class_rank('1fbl') < League.class_rank('2fbl')
    assert League.class_rank('2fbl') < League.class_rank('rl')
    assert League.class_rank('rl') < League.class_rank('vl')
    assert League.class_rank('vl') < League.class_rank('ll')
  end

  test 'class_rank: unbekannte oder leere Klasse landet am Ende' do
    assert_equal League::UNKNOWN_CLASS_RANK, League.class_rank('foo')
    assert_equal League::UNKNOWN_CLASS_RANK, League.class_rank(nil)
    assert_equal League::UNKNOWN_CLASS_RANK, League.class_rank('')
    assert League.class_rank('ll') < League.class_rank('foo'), 'Landesliga über unbekannt'
  end

  test 'class_rank: liefert JSON-sicheren Integer (kein Float::INFINITY)' do
    assert_kind_of Integer, League.class_rank('1fbl')
    assert_kind_of Integer, League.class_rank('rl')
    assert_kind_of Integer, League.class_rank('foo')
  end

  # ---------------------------------------------------------------------------
  # league_class_id-Validierung (#297)
  # ---------------------------------------------------------------------------

  test 'league_class_id: Codes und leer sind gültig, Legacy-Werte nicht mehr' do
    league = build(:league)

    %w[1fbl 2fbl rl vl ll].each do |code|
      league.league_class_id = code
      assert league.valid?, "#{code} sollte gültig sein"
    end

    [nil, ''].each do |blank|
      league.league_class_id = blank
      assert league.valid?, 'leer sollte gültig sein'
    end

    %w[1 30 520 xx].each do |legacy|
      league.league_class_id = legacy
      assert_not league.valid?, "#{legacy} sollte ungültig sein"
    end
  end

  # ---------------------------------------------------------------------------
  # evaluate_table_results (full object graph needed)
  # ---------------------------------------------------------------------------

  def build_go
    GameOperation.create!(name: 'Test GO', short_name: 'TGO')
  end

  def build_league(go)
    League.create!(
      game_operation: go,
      name: 'Testliga',
      season_id: '1',
      table_modus: 'classic'
    )
  end

  def build_club
    Club.create!
  end

  def build_arena
    Arena.create!(name: 'Testhalle', city: 'Teststadt')
  end

  # Spieltag mit abweichend formatiertem Datum, wie er als Altbestand in der
  # Datenbank steht. Die Formatpruefung an GameDay (#380) greift beim Schreiben
  # und liesse sich hier nicht umgehen, ohne den zu pruefenden Zustand zu
  # verlieren: Die Faelle oben belegen, dass die LESER solche Zeilen aushalten.
  def legacy_game_day(**attrs)
    GameDay.new(**attrs).tap { |game_day| game_day.save!(validate: false) }
  end

  # Liga mit erstem Spieltag in `days_ahead` Tagen. `express` steuert den
  # Schalter am LV des Spielbetriebs; nil heißt: gar kein LV verknüpft.
  # sbk_email gehoert zur Grundausstattung: express_license_possible? verlangt eine
  # erreichbare SBK, sonst waere jeder Fall hier aus dem falschen Grund false.
  def express_league(days_ahead:, express:, sbk_email: 'sbk@example.de')
    go =
      if express.nil?
        GameOperation.create!(name: 'GO ohne LV', short_name: 'GOX')
      else
        sa = StateAssociation.create!(name: "LV #{express}", express_license_enabled: express,
                                      sbk_email: sbk_email)
        GameOperation.create!(name: 'GO mit LV', short_name: 'GOY', state_association_id: sa.id)
      end

    league = build_league(go)
    GameDay.create!(league: league, arena: build_arena, club: build_club, number: 1,
                    date: (Date.current + days_ahead).to_s)
    league
  end

  def build_game_day(league, arena, club)
    GameDay.create!(league: league, arena: arena, club: club, number: 1, date: '2025-01-01')
  end

  def build_team(league, club, name)
    Team.create!(league: league, club: club, name: name)
  end

  def build_game(game_day, home_team, guest_team, attrs = {})
    Game.create!({
      game_day: game_day,
      home_team: home_team,
      guest_team: guest_team,
      started: true,
      ended: true,
      forfait: 0,
      overtime: false,
      legacy: false,
      events: []
    }.merge(attrs))
  end

  test 'evaluate_table_results: Heimsieg ergibt 3 Punkte (classic)' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    home = build_team(league, club, 'Heim')
    guest = build_team(league, club, 'Gast')

    events = [
      { 'period' => 1, 'home_goals' => 1, 'guest_goals' => 0, 'row' => 1 }
    ]
    build_game(game_day, home, guest, events: events)

    results = league.evaluate_table_results(league.games)
    assert_equal 3, results[home.id][:points]
    assert_equal 0, results[guest.id][:points]
    assert_equal 1, results[home.id][:won]
    assert_equal 1, results[guest.id][:lost]
  end

  test 'evaluate_table_results: Unentschieden ergibt je 1 Punkt' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    home = build_team(league, club, 'Heim')
    guest = build_team(league, club, 'Gast')

    events = [
      { 'period' => 1, 'home_goals' => 1, 'guest_goals' => 1, 'row' => 1 }
    ]
    build_game(game_day, home, guest, events: events)

    results = league.evaluate_table_results(league.games)
    assert_equal 1, results[home.id][:points]
    assert_equal 1, results[guest.id][:points]
    assert_equal 1, results[home.id][:draw]
    assert_equal 1, results[guest.id][:draw]
  end

  test 'evaluate_table_results: OT-Sieg ergibt 2 Punkte für Sieger, 1 für Verlierer (classic)' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    home = build_team(league, club, 'Heim')
    guest = build_team(league, club, 'Gast')

    events = [
      { 'period' => 3, 'home_goals' => 2, 'guest_goals' => 1, 'row' => 1 }
    ]
    build_game(game_day, home, guest, events: events, overtime: true)

    results = league.evaluate_table_results(league.games)
    assert_equal 2, results[home.id][:points]
    assert_equal 1, results[guest.id][:points]
    assert_equal 1, results[home.id][:won_ot]
    assert_equal 1, results[guest.id][:lost_ot]
  end

  test 'evaluate_table_results: Gaststieg ergibt korrekte Punkte' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    home = build_team(league, club, 'Heim')
    guest = build_team(league, club, 'Gast')

    events = [
      { 'period' => 1, 'home_goals' => 0, 'guest_goals' => 2, 'row' => 1 }
    ]
    build_game(game_day, home, guest, events: events)

    results = league.evaluate_table_results(league.games)
    assert_equal 0, results[home.id][:points]
    assert_equal 3, results[guest.id][:points]
  end

  test 'table: Teams werden nach Punkten sortiert' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    team_a = build_team(league, club, 'Team A')
    team_b = build_team(league, club, 'Team B')

    # Team A gewinnt 3:0
    events = [{ 'period' => 1, 'home_goals' => 3, 'guest_goals' => 0, 'row' => 1 }]
    build_game(game_day, team_a, team_b, events: events)

    sorted = league.table
    assert_equal 1, sorted.find { |r| r[:team_id] == team_a.id }[:position]
    assert_equal 2, sorted.find { |r| r[:team_id] == team_b.id }[:position]
  end

  test 'table: Punktgleiche Teams erhalten gleiche Position' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    team_a = build_team(league, club, 'Team A')
    team_b = build_team(league, club, 'Team B')
    team_c = build_team(league, club, 'Team C')

    # Team A schlägt Team C, Team B schlägt Team C → A und B je 3 Punkte, C 0
    events_1 = [{ 'period' => 1, 'home_goals' => 1, 'guest_goals' => 0, 'row' => 1 }]
    build_game(game_day, team_a, team_c, events: events_1)
    build_game(game_day, team_b, team_c, events: events_1)

    sorted = league.table
    a_pos = sorted.find { |r| r[:team_id] == team_a.id }[:position]
    b_pos = sorted.find { |r| r[:team_id] == team_b.id }[:position]
    assert_equal a_pos, b_pos
  end

  test 'table: Teams ohne Spiele erscheinen in der Gesamttabelle' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    team_a = build_team(league, club, 'Team A')
    team_b = build_team(league, club, 'Team B')
    team_c = build_team(league, club, 'Ohne Spiele')

    events = [{ 'period' => 1, 'home_goals' => 1, 'guest_goals' => 0, 'row' => 1 }]
    build_game(game_day, team_a, team_b, events: events)

    sorted = league.table
    assert_equal [team_a, team_b, team_c].map(&:id).sort, sorted.map { |r| r[:team_id] }.sort
    assert_equal 0, sorted.find { |r| r[:team_id] == team_c.id }[:games]
  end

  def score(home_goals, guest_goals)
    { events: [{ 'period' => 1, 'home_goals' => home_goals, 'guest_goals' => guest_goals, 'row' => 1 }] }
  end

  # Nachbau von Liga 2599 am 11.10.2026 nach dem fünften Spiel: drei Teams auf
  # 3 Punkten, nur eins der drei Duelle ist gespielt.
  test 'table: direkter Vergleich greift nicht, solange Duelle der Punktgleichen fehlen' do
    league = build_league(build_go)
    league.update!(direct_comparison: true)
    club = build_club
    game_day = build_game_day(league, build_arena, club)
    weiss, hochdahl, alphas, rabbits, sigmas, juniorinnen =
      %w[Weiss Hochdahl Alphas Rabbits Sigmas Juniorinnen].map { |name| build_team(league, club, name) }

    build_game(game_day, rabbits, alphas, score(10, 4))
    build_game(game_day, weiss, sigmas, score(17, 2))
    build_game(game_day, rabbits, juniorinnen, score(13, 2))
    build_game(game_day, weiss, hochdahl, score(8, 13))
    build_game(game_day, alphas, sigmas, score(6, 5))

    order = league.table.map { |r| r[:team_id] }

    # Weiss +10, Hochdahl +5, Alphas -5. Bisher stand Alphas mit 0:0 Toren im
    # direkten Vergleich vor Weiss, das sein Duell gegen Hochdahl verloren hatte.
    # Dass Hochdahl trotz gewonnenem Duell hinter Weiss steht, ist gewollt:
    # Solange Alphas gegen keins der beiden gespielt hat, gilt für alle drei
    # die Tordifferenz.
    assert_equal [rabbits, weiss, hochdahl, alphas].map(&:id), order.first(4)
  end

  test 'table: ein fehlendes Duell unter drei Punktgleichen genügt für die Tordifferenz' do
    league = build_league(build_go)
    league.update!(direct_comparison: true)
    club = build_club
    game_day = build_game_day(league, build_arena, club)
    team_a, team_b, team_c, team_x = %w[A B C X].map { |name| build_team(league, club, name) }

    build_game(game_day, team_a, team_b, score(1, 0))
    build_game(game_day, team_c, team_b, score(0, 1))
    build_game(game_day, team_c, team_x, score(5, 0))
    # A gegen C ist angesetzt, aber noch nicht gespielt.
    build_game(game_day, team_a, team_c, started: false, ended: false)

    order = league.table.map { |r| r[:team_id] }

    # A, B und C je 3 Punkte. Mit zwei von drei Duellen hätte die Mini-Tabelle
    # A, B, C ergeben; nach Tordifferenz ist es C (+4), A (+1), B (0).
    assert_equal [team_c, team_a, team_b, team_x].map(&:id), order
  end

  test 'table: direkter Vergleich entscheidet unter drei Punktgleichen gegen die Tordifferenz' do
    league = build_league(build_go)
    league.update!(direct_comparison: true)
    club = build_club
    game_day = build_game_day(league, build_arena, club)
    team_y, team_a, team_b, team_c = %w[Y A B C].map { |name| build_team(league, club, name) }

    build_game(game_day, team_a, team_b, score(3, 0))
    # Heimteams mit der höheren ID, damit die Paarprüfung beide Richtungen sieht.
    build_game(game_day, team_c, team_b, score(0, 1))
    build_game(game_day, team_c, team_a, score(1, 0))
    build_game(game_day, team_y, team_a, score(10, 0))
    build_game(game_day, team_y, team_b, score(1, 0))
    build_game(game_day, team_y, team_c, score(1, 0))

    order = league.table.map { |r| r[:team_id] }

    # A, B und C je 3 Punkte. Tordifferenz: C -1, B -3, A -8. Im direkten
    # Vergleich: A 3:1, C 1:1, B 1:3.
    assert_equal [team_y, team_a, team_c, team_b].map(&:id), order
  end

  test 'table: direkter Vergleich entscheidet, wenn alle Punktgleichen gegeneinander gespielt haben' do
    league = build_league(build_go)
    league.update!(direct_comparison: true)
    club = build_club
    game_day = build_game_day(league, build_arena, club)
    team_a, team_b, team_c, team_d = %w[A B C D].map { |name| build_team(league, club, name) }

    build_game(game_day, team_a, team_b, score(1, 0))
    build_game(game_day, team_b, team_c, score(10, 0))
    build_game(game_day, team_d, team_a, score(5, 0))
    build_game(game_day, team_d, team_c, score(1, 0))

    order = league.table.map { |r| r[:team_id] }

    # A und B je 3 Punkte, B mit der besseren Tordifferenz (+9 zu -4), aber A
    # hat das Duell gewonnen.
    assert_equal [team_d, team_a, team_b, team_c].map(&:id), order
  end

  test 'grouped_table: Gruppentabellen enthalten nur die Teams der jeweiligen Gruppe' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    team_a1 = build_team(league, club, 'A1')
    team_a2 = build_team(league, club, 'A2')
    team_b1 = build_team(league, club, 'B1')
    team_b2 = build_team(league, club, 'B2')

    events = [{ 'period' => 1, 'home_goals' => 1, 'guest_goals' => 0, 'row' => 1 }]
    build_game(game_day, team_a1, team_a2, events: events, group_identifier: 'group_a')
    build_game(game_day, team_b1, team_b2, events: events, group_identifier: 'group_b')

    grouped = league.grouped_table
    assert_equal [team_a1.id, team_a2.id].sort, grouped['group_a'][:table].map { |r| r[:team_id] }.sort
    assert_equal [team_b1.id, team_b2.id].sort, grouped['group_b'][:table].map { |r| r[:team_id] }.sort
  end

  test 'grouped_table: geplante (nicht beendete) Gruppenspiele bringen ihre Teams in die Gruppentabelle' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    team_a1 = build_team(league, club, 'A1')
    team_a2 = build_team(league, club, 'A2')

    build_game(game_day, team_a1, team_a2, started: false, ended: false, group_identifier: 'group_a')

    grouped = league.grouped_table
    table = grouped['group_a'][:table]
    assert_equal [team_a1.id, team_a2.id].sort, table.map { |r| r[:team_id] }.sort
    assert(table.all? { |r| r[:games].zero? })
  end

  test 'grouped_table: Punktekorrekturen wirken auch in der Gruppentabelle' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    team_a1 = build_team(league, club, 'A1')
    team_a2 = build_team(league, club, 'A2')
    league.update!(point_corrections: { team_a1.id.to_s => { 'points' => -2 } })

    # A1 gewinnt (3 Punkte), Korrektur -2 → 1 Punkt
    events = [{ 'period' => 1, 'home_goals' => 1, 'guest_goals' => 0, 'row' => 1 }]
    build_game(game_day, team_a1, team_a2, events: events, group_identifier: 'group_a')

    table = league.grouped_table['group_a'][:table]
    assert_equal 1, table.find { |r| r[:team_id] == team_a1.id }[:points]
    assert_equal 0, table.find { |r| r[:team_id] == team_a2.id }[:points]
  end

  # ---------------------------------------------------------------------------
  # express_license_window_open?
  # ---------------------------------------------------------------------------

  test 'express_license_window_open?: false ohne Spieltage' do
    go = build_go
    league = build_league(go)
    refute league.express_license_window_open?
  end

  test 'express_license_window_open?: false wenn erster Spieltag > 3 Tage in der Zukunft' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    GameDay.create!(league: league, arena: arena, club: club, number: 1,
                    date: (Date.current + 10).to_s)
    refute league.express_license_window_open?
  end

  test 'express_license_window_open?: true wenn erster Spieltag genau 3 Tage entfernt' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    GameDay.create!(league: league, arena: arena, club: club, number: 1,
                    date: (Date.current + 3).to_s)
    assert league.express_license_window_open?
  end

  test 'express_license_window_open?: true wenn erster Spieltag in der Vergangenheit' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    GameDay.create!(league: league, arena: arena, club: club, number: 1,
                    date: (Date.current - 14).to_s)
    assert league.express_license_window_open?
  end

  test 'express_license_window_open?: nutzt frühesten Spieltag' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    GameDay.create!(league: league, arena: arena, club: club, number: 2,
                    date: (Date.current + 20).to_s)
    GameDay.create!(league: league, arena: arena, club: club, number: 1,
                    date: (Date.current + 1).to_s)
    assert league.express_license_window_open?
  end

  test 'express_license_window_open?: unplausibles Datum bricht die Pruefung nicht ab' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    # game_days.date ist eine Textspalte; ein krummer Eintrag darf die
    # Expresslizenz-Pruefung nicht zum Serverfehler machen.
    #
    # Ohne Validierung angelegt: Seit #380 weist GameDay ein solches Datum beim
    # SCHREIBEN ab. Hier geht es aber um ALTBESTAND, der so in der Datenbank
    # steht, und genau dafuer muessen die Leser robust bleiben.
    legacy_game_day(league: league, arena: arena, club: club, number: 1, date: '31.02.2026')
    GameDay.create!(league: league, arena: arena, club: club, number: 2,
                    date: (Date.current + 1).to_s)

    assert_equal(Date.current + 1, league.first_game_day_date)
    assert league.express_license_window_open?
  end

  test 'express_license_window_open?: nur unplausible Daten ergeben kein Fenster' do
    go = build_go
    league = build_league(go)
    legacy_game_day(league: league, arena: build_arena, club: build_club, number: 1, date: 'unbekannt')

    assert_nil league.first_game_day_date
    refute league.express_license_window_open?
  end

  # ---------------------------------------------------------------------------
  # express_license_possible? — Erlaubnis (LV des Spielbetriebs) und Zeitfenster
  # (erster Spieltag DIESER Liga) gehoeren zusammen.
  # ---------------------------------------------------------------------------

  test 'express_license_possible?: LV des Spielbetriebs erlaubt und Fenster offen' do
    assert express_league(days_ahead: 1, express: true).express_license_possible?
  end

  test 'express_license_possible?: false wenn der LV des Spielbetriebs es nicht erlaubt' do
    refute express_league(days_ahead: 1, express: false).express_license_possible?
  end

  test 'express_license_possible?: false wenn das Fenster noch nicht offen ist' do
    refute express_league(days_ahead: 10, express: true).express_license_possible?
  end

  test 'express_license_possible?: false ohne Landesverband am Spielbetrieb' do
    refute express_league(days_ahead: 1, express: nil).express_license_possible?
  end

  test 'express_license_possible?: der uebergeordnete Verband kann es freigeben' do
    parent = StateAssociation.create!(name: 'Dach-LV', express_license_enabled: true,
                                      sbk_email: 'dach-sbk@example.de')
    sa = StateAssociation.create!(name: 'Kind-LV', express_license_enabled: false, parent: parent)
    go = GameOperation.create!(name: 'GO mit Dach', short_name: 'GOD', state_association_id: sa.id)
    league = build_league(go)
    GameDay.create!(league: league, arena: build_arena, club: build_club, number: 1,
                    date: (Date.current + 1).to_s)

    assert league.express_license_possible?
  end

  # Die Expresslizenz ist im Kern die sofortige Benachrichtigung der SBK und kostet
  # den Verein extra. Ohne erreichbare Adresse bricht der Mailer still ab
  # (`return if sbk_email.blank?`), die Lizenz galt aber als Express-Antrag: bezahlte
  # Eilbearbeitung, von der niemand erfuhr. Deshalb gar nicht erst anbieten.
  test 'express_license_possible?: false ohne erreichbare SBK-Adresse' do
    refute express_league(days_ahead: 1, express: true, sbk_email: nil).express_license_possible?
  end

  # Ein untergeordneter LV pflegt oft kein eigenes Postfach und ist ueber den
  # Verbund trotzdem erreichbar. Der Vererbungsweg darf die Expresslizenz nicht
  # blockieren, sonst faellt sie fuer die drei LV der SBK Ost aus.
  test 'express_license_possible?: die Adresse des Verbunds genuegt' do
    parent = StateAssociation.create!(name: 'Dach-LV mit Postfach', express_license_enabled: true,
                                      sbk_email: 'dach-sbk@example.de')
    sa = StateAssociation.create!(name: 'Kind-LV ohne Postfach', express_license_enabled: true,
                                  sbk_email: nil, parent: parent)
    go = GameOperation.create!(name: 'GO Kind', short_name: 'GOK', state_association_id: sa.id)
    league = build_league(go)
    GameDay.create!(league: league, arena: build_arena, club: build_club, number: 1,
                    date: (Date.current + 1).to_s)

    assert league.express_license_possible?
  end

  # ---------------------------------------------------------------------------
  # League#licenses — Filter über Saison/Status. Tests via Factories, decken
  # die Pfade aus dem „Bonner-Vorfall" ab.
  # ---------------------------------------------------------------------------

  test 'licenses: Spieler mit APPROVED-Lizenz der Liga-Saison ist enthalten' do
    create(:setting, current_season_id: '18')
    league = create(:league, :current_season)
    team   = create(:team, league: league)

    player = create(:player, with_licenses: [
      { team: team, status: License::APPROVED, season_id: '18' }
    ])

    result = league.licenses
    player_ids = result.flat_map { |t| t[:players].map { |p| p[:id] } }
    assert_includes player_ids, player.id
  end

  test 'licenses: Lizenz mit season_id einer Vorsaison wird ausgefiltert' do
    create(:setting, current_season_id: '18')
    current_league = create(:league, :current_season)
    current_team   = create(:team, league: current_league)

    player = create(:player, with_licenses: [
      { team: current_team, status: License::APPROVED, season_id: '17' }
    ])

    result = current_league.licenses
    player_ids = result.flat_map { |t| t[:players].map { |p| p[:id] } }
    refute_includes player_ids, player.id
  end

  test 'licenses: Lizenz mit season_id == nil rutscht aktuell durch (nil-Bypass in league.rb:715)' do
    # Dokumentiert das aktuelle Verhalten explizit. Wenn jemand das Tightening
    # angeht (z. B. künftig `lic_season.nil?` entfernen), bricht dieser Test
    # bewusst — als Erinnerung, dass das eine Verhaltensänderung ist.
    create(:setting, current_season_id: '18')
    current_league = create(:league, :current_season)
    current_team   = create(:team, league: current_league)

    player = create(:player, with_licenses: [
      { team: current_team, status: License::APPROVED, season_id: nil }
    ])

    result = current_league.licenses
    player_ids = result.flat_map { |t| t[:players].map { |p| p[:id] } }
    assert_includes player_ids, player.id,
                    'nil-Bypass aktiv: season_id=nil durchgelassen — bewusst getestet'
  end

  test 'licenses: DELETED-Lizenz wird ausgefiltert' do
    create(:setting, current_season_id: '18')
    league = create(:league, :current_season)
    team   = create(:team, league: league)

    player = create(:player, with_licenses: [
      { team: team, status: License::DELETED, season_id: '18' }
    ])

    result = league.licenses
    player_ids = result.flat_map { |t| t[:players].map { |p| p[:id] } }
    refute_includes player_ids, player.id
  end

  test 'licenses: DENIED-Lizenz wird ausgefiltert (nicht in active_statuses)' do
    create(:setting, current_season_id: '18')
    league = create(:league, :current_season)
    team   = create(:team, league: league)

    player = create(:player, with_licenses: [
      { team: team, status: License::DENIED, season_id: '18' }
    ])

    result = league.licenses
    player_ids = result.flat_map { |t| t[:players].map { |p| p[:id] } }
    refute_includes player_ids, player.id
  end

  test 'licenses: REQUESTED zählt als aktiv (player taucht auf)' do
    create(:setting, current_season_id: '18')
    league = create(:league, :current_season)
    team   = create(:team, league: league)

    player = create(:player, with_licenses: [
      { team: team, status: License::REQUESTED, season_id: '18' }
    ])

    result = league.licenses
    player_ids = result.flat_map { |t| t[:players].map { |p| p[:id] } }
    assert_includes player_ids, player.id
  end

  test 'licenses: Mannschaften kommen alphabetisch, wie bei League#teams' do
    # Die Liga-Lizenzansicht sortiert nicht selbst nach, sie übernimmt die
    # Reihenfolge der Schnittstelle. Ohne diesen Test kippt sie beim nächsten
    # Umbau still auf die Anlage-Reihenfolge.
    create(:setting, current_season_id: '18')
    league = create(:league, :current_season)
    %w[Zebras Adler Möwen].each { |name| create(:team, league: league, name: name) }

    names = league.licenses.map { |t| t[:name] }
    assert_equal %w[Adler Möwen Zebras], names
  end

  test 'licenses: other_licenses listet Lizenzen anderer Teams derselben Saison' do
    create(:setting, current_season_id: '18')
    target_league = create(:league, :current_season)
    other_league  = create(:league, :current_season)
    target_team   = create(:team, league: target_league)
    other_team    = create(:team, league: other_league)

    player = create(:player, with_licenses: [
      { team: target_team, status: License::APPROVED, season_id: '18' },
      { team: other_team,  status: License::APPROVED, season_id: '18' }
    ])

    result = target_league.licenses
    target_team_block = result.find { |t| t[:id] == target_team.id }
    player_entry = target_team_block[:players].find { |p| p[:id] == player.id }

    refute_nil player_entry
    assert_kind_of Array, player_entry[:other_licenses]
    assert_equal 1, player_entry[:other_licenses].size,
                 'Andere Liga in derselben Saison: in other_licenses sichtbar'
  end

  # Die Genehmigungskarte listet alle Lizenzen der Saison und braucht je Lizenz
  # den Namen der Mannschaft. Holte sie ihn per admin/teams/:id nach, scheiterte
  # das bei einer Lizenz in einem fremden Spielbetrieb mit 403 und warf die
  # zustaendige SBK aus ihrer eigenen Liga auf die Startseite. Deshalb steht der
  # Name in der Antwort -- auch fuer eine ABGELEHNTE Lizenz, die
  # other_license_items bewusst weglaesst.
  test 'licenses: jede Lizenz der Saison traegt Mannschafts- und Liganamen, auch die abgelehnte' do
    create(:setting, current_season_id: '18')
    target_league = create(:league, :current_season, name: 'Zielliga')
    # Eigener Spielbetrieb fuer die Fremdliga: Genau daran scheiterte der
    # nachgeholte Abruf (can_read_admin_team? prueft den Spielbetrieb der Liga).
    # Ohne ihn pruefte der Test nur "Lizenz ausserhalb der gelisteten Liga".
    other_league  = create(:league, :current_season, name: 'Fremdliga',
                                                     game_operation: create(:game_operation))
    denied_league = create(:league, :current_season, name: 'Abgelehnt-Liga')
    target_team   = create(:team, league: target_league, name: 'Zielmannschaft')
    other_team    = create(:team, league: other_league, name: 'Fremdmannschaft')
    denied_team   = create(:team, league: denied_league, name: 'Abgelehnt-Mannschaft')

    player = create(:player, with_licenses: [
      { team: target_team, status: License::APPROVED, season_id: '18' },
      { team: other_team,  status: License::APPROVED, season_id: '18' },
      { team: denied_team, status: License::DENIED,   season_id: '18' }
    ])

    result = target_league.licenses
    player_entry = result.find { |t| t[:id] == target_team.id }[:players].find { |p| p[:id] == player.id }
    refute_nil player_entry

    named = player_entry[:licenses].to_h { |l| [l['team_id'].to_i, [l[:team_name], l[:league_name]]] }
    assert_equal %w[Zielmannschaft Zielliga], named[target_team.id]
    assert_equal %w[Fremdmannschaft Fremdliga], named[other_team.id]
    assert_equal %w[Abgelehnt-Mannschaft Abgelehnt-Liga], named[denied_team.id],
                 'abgelehnte Lizenz braucht den Namen genauso, other_licenses laesst sie weg'
  end

  test 'licenses: other_licenses listet keine Lizenzen aus Vorsaisons' do
    create(:setting, current_season_id: '18')
    target_league   = create(:league, :current_season)
    previous_league = create(:league, :previous_season)
    target_team     = create(:team, league: target_league)
    previous_team   = create(:team, league: previous_league)

    player = create(:player, with_licenses: [
      { team: target_team,   status: License::APPROVED, season_id: '18' },
      { team: previous_team, status: License::APPROVED, season_id: '17' }
    ])

    result = target_league.licenses
    target_team_block = result.find { |t| t[:id] == target_team.id }
    player_entry = target_team_block[:players].find { |p| p[:id] == player.id }

    refute_nil player_entry
    assert_empty player_entry[:other_licenses],
                 'Vorsaison-Lizenz nicht in other_licenses'
  end

  test 'licenses: other_licenses blendet Altlizenzen ohne season_id aus' do
    # Der Prod-Fall vom 12.08.2026: Altbestände tragen kein season_id im
    # Lizenz-Eintrag. Die frühere Bedingung (`lic_season.nil? ||`) hielt sie
    # deshalb für aktuell — Lizenzen von 2012 tauchten in der Genehmigungskarte
    # als „bestehende GF-Lizenz" auf und verlangten eine Erst-/Zweitlizenz-
    # Zuordnung, die das Backend nirgends verbucht hätte.
    create(:setting, current_season_id: '18')
    target_league = create(:league, :current_season, field_size: 'GF', age_group: 'Herren')
    legacy_league = create(:league, :previous_season, field_size: 'GF', age_group: 'Herren')
    target_team   = create(:team, league: target_league)
    legacy_team   = create(:team, league: legacy_league)

    player = create(:player, with_licenses: [
      { team: target_team, status: License::REQUESTED, season_id: '18' },
      { team: legacy_team, status: License::APPROVED,  season_id: nil }
    ])

    result = target_league.licenses
    target_team_block = result.find { |t| t[:id] == target_team.id }
    player_entry = target_team_block[:players].find { |p| p[:id] == player.id }

    refute_nil player_entry
    assert_empty player_entry[:other_licenses],
                 'Lizenz ohne season_id gehört zur Liga ihrer Mannschaft, nicht zur laufenden Saison'
  end

  test 'licenses: other_licenses nimmt Lizenzen ohne season_id derselben Saison mit' do
    # Gegenprobe: fehlt das Feld, aber die Liga der anderen Mannschaft läuft in
    # dieser Saison, bleibt der Eintrag sichtbar. Die Liga entscheidet, nicht das Feld.
    create(:setting, current_season_id: '18')
    target_league = create(:league, :current_season)
    other_league  = create(:league, :current_season)
    target_team   = create(:team, league: target_league)
    other_team    = create(:team, league: other_league)

    player = create(:player, with_licenses: [
      { team: target_team, status: License::APPROVED, season_id: '18' },
      { team: other_team,  status: License::APPROVED, season_id: nil }
    ])

    result = target_league.licenses
    target_team_block = result.find { |t| t[:id] == target_team.id }
    player_entry = target_team_block[:players].find { |p| p[:id] == player.id }

    assert_equal 1, player_entry[:other_licenses].size,
                 'Liga der anderen Mannschaft liegt in dieser Saison → sichtbar'
  end

  test 'licenses: other_licenses liefert GF-Kontext für die Erst-/Zweitlizenz-Zuordnung' do
    create(:setting, current_season_id: '18')
    target_league = create(:league, :current_season, field_size: 'GF')
    other_league  = create(:league, :current_season, field_size: 'GF', female: false)
    target_team   = create(:team, league: target_league)
    other_team    = create(:team, league: other_league)

    player = create(:player, with_licenses: [
      { team: target_team, status: License::APPROVED, season_id: '18' },
      { team: other_team,  status: License::APPROVED, season_id: '18', gf_role: 'erstlizenz' }
    ])

    result = target_league.licenses
    target_team_block = result.find { |t| t[:id] == target_team.id }
    player_entry = target_team_block[:players].find { |p| p[:id] == player.id }
    entry = player_entry[:other_licenses].first

    refute_nil entry
    # Diese Felder steuern, ob die Genehmigungskarte die Erst-/Zweitlizenz-
    # Auswahl anzeigt – ohne sie verschwindet das Feature stillschweigend.
    assert_equal true, entry[:gf_adult]
    assert_equal false, entry[:female]
    assert_equal 'erstlizenz', entry[:gf_role]
    assert_equal player.licenses.find { |l| l['team_id'] == other_team.id }['id'], entry[:license_id]
    assert_equal License::APPROVED, entry[:last_status_id]
  end

  test 'licenses: other_licenses löst auch Teams derselben Liga auf' do
    create(:setting, current_season_id: '18')
    league = create(:league, :current_season)
    team_a = create(:team, league: league)
    team_b = create(:team, league: league)

    player = create(:player, with_licenses: [
      { team: team_a, status: License::APPROVED, season_id: '18' },
      { team: team_b, status: License::APPROVED, season_id: '18' }
    ])

    result = league.licenses
    team_a_block = result.find { |t| t[:id] == team_a.id }
    player_entry = team_a_block[:players].find { |p| p[:id] == player.id }

    assert_equal 1, player_entry[:other_licenses].size,
                 'Lizenz beim anderen Team derselben Liga muss auflösbar sein'
    assert_equal team_b.name, player_entry[:other_licenses].first[:team_name]
  end

  # ---------------------------------------------------------------------------
  # gf_adult? — Erst-/Zweitlizenz gibt es nur im GF-Erwachsenenbereich
  # ---------------------------------------------------------------------------

  test 'gf_adult?: GF-Erwachsenenligen ja, Jugend und Kleinfeld nein' do
    go = create(:game_operation)
    assert create(:league, game_operation: go, field_size: 'GF').gf_adult?, 'GF ohne age_group = Erwachsene'
    assert create(:league, game_operation: go, field_size: 'GF', age_group: 'Herren').gf_adult?
    assert create(:league, game_operation: go, field_size: 'GF', age_group: 'Ü30').gf_adult?,
           'Ü30 ist Erwachsenenbereich (Regex-Anker \\AU\\d greift nicht auf Ü)'
    refute create(:league, game_operation: go, field_size: 'GF', age_group: 'U17 Junioren').gf_adult?
    refute create(:league, game_operation: go, field_size: 'GF', age_group: 'U19 Juniorinnen').gf_adult?
    refute create(:league, game_operation: go, field_size: 'KF').gf_adult?, 'Kleinfeld nie'
  end

  test 'gf_league_competition?: Liga, Playoff und leerer Modus ja, Pokal und Meisterschaft nein (#891)' do
    go = create(:game_operation)
    gf = ->(**attrs) { create(:league, game_operation: go, field_size: 'GF', **attrs) }

    assert gf.call(league_modus: 'league').gf_league_competition?
    assert gf.call(league_modus: 'playoff').gf_league_competition?
    assert gf.call(league_modus: nil).gf_league_competition?, 'ohne Modus keine stille Entfernung'
    refute gf.call(league_modus: 'cup', league_class_id: nil).gf_league_competition?
    refute gf.call(league_modus: 'champ', league_class_id: nil).gf_league_competition?
    refute gf.call(league_modus: 'league', age_group: 'U17 Junioren').gf_league_competition?
  end

  # ---------------------------------------------------------------------------
  # Scorer aus dem Spielbericht-Snapshot (R2)
  # ---------------------------------------------------------------------------

  test 'scorer: Namen aus dem Snapshot, kein stiller Wegfall ohne Player-Record' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    home = build_team(league, club, 'Heim')
    guest = build_team(league, club, 'Gast')

    # player_id 999999 existiert bewusst NICHT als Player-Record
    players = {
      'home' => [{ 'trikot_number' => 7, 'player_id' => 999_999, 'player_firstname' => 'Max', 'player_name' => 'Muster' }],
      'guest' => []
    }
    events = [
      { 'period' => 1, 'time' => '05:00', 'home_number' => 7, 'home_goals' => 1, 'guest_goals' => 0, 'row' => 1 }
    ]
    build_game(game_day, home, guest, players: players, events: events)

    entry = league.scorer.find { |s| s[:player_id] == 999_999 }
    refute_nil entry, 'Scorer mit fehlendem Player-Record darf nicht still wegfallen'
    assert_equal 'Max', entry[:first_name]
    assert_equal 'Muster', entry[:last_name]
    assert_equal 1, entry[:goals]
  end

  # Die Scorerliste ist per X-Api-Key abrufbar; ein Spielerporträt gehört nicht
  # auf diese offene Fläche.
  test 'scorer: liefert keine Spielerfotos' do
    go = build_go
    league = build_league(go)
    club = build_club
    arena = build_arena
    game_day = build_game_day(league, arena, club)
    home = build_team(league, club, 'Heim')
    guest = build_team(league, club, 'Gast')

    players = {
      'home' => [{ 'trikot_number' => 7, 'player_id' => 999_999, 'player_firstname' => 'Max', 'player_name' => 'Muster' }],
      'guest' => []
    }
    events = [
      { 'period' => 1, 'time' => '05:00', 'home_number' => 7, 'home_goals' => 1, 'guest_goals' => 0, 'row' => 1 }
    ]
    build_game(game_day, home, guest, players: players, events: events)

    entry = league.scorer.find { |s| s[:player_id] == 999_999 }
    refute_includes entry.keys, :image
    refute_includes entry.keys, :image_small
  end

  # ---------------------------------------------------------------------------
  # Punktekorrekturen & eingefrorene Labels an der Liga (R3)
  # ---------------------------------------------------------------------------

  test 'empty_table_item: Punktekorrektur aus der Liga-Spalte wird angewandt' do
    go = build_go
    league = build_league(go)
    club = build_club
    home = build_team(league, club, 'Heim')
    league.update!(point_corrections: { home.id.to_s => { 'points' => -3 } })

    item = league.empty_table_item(home)
    assert_equal(-3, item[:points])
    assert_equal({ 'points' => -3 }, item[:point_corrections])
  end

  test 'full_hash: liefert eingefrorene Klassen-/Kategorie-Namen' do
    go = build_go
    league = build_league(go)
    league.update!(league_class_name: 'Bundesliga', league_category_name: 'Herren')

    h = league.full_hash
    assert_equal 'Bundesliga', h[:league_class_name]
    assert_equal 'Herren', h[:league_category_name]
  end

  # Guard für die loaded?-Zweige (game_day_numbers, sorted_qualifications):
  # vorgeladen (with_full_hash_includes) und unvorgeladen muss full_hash
  # dasselbe Ergebnis liefern – inkl. Sortierung.
  test 'full_hash: identisch mit und ohne with_full_hash_includes-Preloading' do
    go = build_go
    league = build_league(go)
    target = League.create!(game_operation: go, name: 'Zielliga', season_id: '2', table_modus: 'classic')
    arena = build_arena
    club = build_club
    GameDay.create!(league:, arena:, club:, number: 2, date: '2025-01-08')
    GameDay.create!(league:, arena:, club:, number: 1, date: '2025-01-01')
    LeagueQualification.create!(source_league: league, target_league: target,
                                rank_from: 3, rank_to: 4, qualification_type: 'playoff')
    LeagueQualification.create!(source_league: league, target_league: target,
                                rank_from: 1, rank_to: 2, qualification_type: 'promotion')

    plain = League.find(league.id).full_hash
    preloaded = League.with_full_hash_includes.find(league.id).full_hash

    assert_equal plain, preloaded
    assert_equal [1, 2], preloaded[:game_day_numbers]
    assert_equal([1, 3], preloaded[:qualifications].map { |q| q[:rank_from] })
    assert_equal(%w[Zielliga Zielliga], preloaded[:qualifications].map { |q| q[:target_league_name] })

    # similar_leagues (gleiche Saison/System/Klasse) laufen über den Scope –
    # Smoke-Test, dass die Preload-Kette in full_hash(true) funktioniert.
    similar = League.create!(game_operation: go, name: 'Parallelliga', season_id: '1', table_modus: 'classic')
    assert_equal([similar.id], league.full_hash(true)[:similar_leagues].map { |l| l[:id] })
  end

  # ---------------------------------------------------------------------------
  # League#games – kein N+1 auf die Logo-Anhänge
  #
  # schedule_item liest je Spiel logo_url_fallback/logo_small_url_fallback
  # beider Mannschaften. Beide prüfen `logo.attached?` und fallen bei fehlendem
  # Team-Logo auf das Vereinslogo zurück; ohne Preload holt ActiveStorage jeden
  # Anhang einzeln nach. Das war der häufigste N+1 im Spielplan.
  # ---------------------------------------------------------------------------

  test 'schedule laedt die Logo-Anhaenge gebuendelt statt pro Spiel' do
    league = build_league(build_go)
    club = build_club
    game_day = build_game_day(league, build_arena, club)

    # 4 Spiele mit je eigenen Mannschaften: ohne Preload sind das 8
    # Mannschaften plus deren Vereine, jeder Anhang einzeln abgefragt.
    4.times do |i|
      build_game(game_day,
                 build_team(league, club, "Heim #{i}"),
                 build_team(league, club, "Gast #{i}"),
                 game_number: (i + 1).to_s)
    end

    attachment_queries = capture_sql { league.schedule }
                         .count { |sql| sql =~ /\bfrom\s+"active_storage_attachments"/i }

    # Mit Preload bündelt Rails je Zweig (home_team, guest_team) einen Anhang-
    # Query für die Mannschaften und einen für deren Vereine. Die Zahl darf
    # nicht mit der Spielanzahl wachsen.
    assert_operator attachment_queries, :<=, 4,
                    "Anhang-Queries skalieren mit der Spielanzahl (N+1): #{attachment_queries}"
  end

  # ---------------------------------------------------------------------------
  # Reihenfolge des Spielplans
  #
  # Die Liga-Ansicht bedient sich aus drei Methoden: current_schedule beim
  # Erstaufruf, game_day_schedule beim Blättern, schedule bei „Alle Anzeigen".
  # Alle drei sortieren gleich (Spieltag, Datum, Uhrzeit, Spielnummer), sonst
  # sah dieselbe Liga je nach Weg anders aus (#430).
  # ---------------------------------------------------------------------------

  # Ein Spieltag, zwei Hallen, zeitlich verschränkt: Nach Spielnummer ergäbe das
  # 1, 2, 3, 4 und damit einen Tag, der zeitlich hin- und herspringt.
  def parallel_game_day_league
    league = build_league(build_go)
    club = build_club

    [%w[10:00 12:00], %w[11:00 13:00]].each_with_index do |times, hall|
      game_day = GameDay.create!(league: league, arena: build_arena, club: club,
                                 number: 1, date: '2025-01-01')
      times.each_with_index do |time, slot|
        number = (hall * 2) + slot + 1
        build_game(game_day,
                   build_team(league, club, "Heim #{number}"),
                   build_team(league, club, "Gast #{number}"),
                   game_number: number.to_s, start_time: time)
      end
    end

    league
  end

  test 'schedule sortiert nach Uhrzeit, nicht nach Spielnummer' do
    league = parallel_game_day_league

    numbers = league.schedule.map { |game| game[:game_number] }

    assert_equal [1, 3, 2, 4], numbers
  end

  test 'game_day_schedule sortiert nach Uhrzeit, nicht nach Spielnummer' do
    league = parallel_game_day_league

    numbers = league.game_day_schedule(1).map { |game| game[:game_number] }

    assert_equal [1, 3, 2, 4], numbers
  end

  # Pokalrunde: Nummern folgen der Paarung. Zeitgleiche Spiele ordnet die
  # Spielnummer, „9:00" steht trotz Textspalte vor „10:00", „14.00" mit Punkt
  # wird als Uhrzeit gelesen, ein Spiel ohne Uhrzeit steht am Tagesende.
  test 'schedule ordnet gleiche Uhrzeit nach Spielnummer und liest einstellige Stunden' do
    league = build_league(build_go)
    club = build_club
    game_day = GameDay.create!(league: league, arena: build_arena, club: club,
                               number: 1, date: '2025-01-01')

    { '4' => '10:00', '3' => '10:00', '1' => '14.00', '2' => '9:00', '5' => nil }.each do |number, time|
      build_game(game_day,
                 build_team(league, club, "Heim #{number}"),
                 build_team(league, club, "Gast #{number}"),
                 game_number: number, start_time: time)
    end

    numbers = league.schedule.map { |game| game[:game_number] }

    assert_equal [2, 3, 4, 1, 5], numbers
  end

  test 'current_schedule liefert dieselbe Reihenfolge wie game_day_schedule' do
    league = parallel_game_day_league

    numbers = league.current_schedule.map { |game| game[:game_number] }

    assert_equal league.game_day_schedule(1).map { |game| game[:game_number] }, numbers
  end

  # Altbestand ohne Spielnummer: schedule_item liefert dort 0. Die Reihenfolge
  # ergibt sich dann allein aus Datum und Uhrzeit, die ohnehin vor der
  # Spielnummer stehen.
  test 'schedule sortiert Spiele ohne Spielnummer weiter nach Uhrzeit' do
    league = build_league(build_go)
    club = build_club
    game_day = GameDay.create!(league: league, arena: build_arena, club: club,
                               number: 1, date: '2025-01-01')

    %w[13:00 10:00 11:30].each_with_index do |time, i|
      build_game(game_day,
                 build_team(league, club, "Heim #{i}"),
                 build_team(league, club, "Gast #{i}"),
                 game_number: nil, start_time: time)
    end

    times = league.schedule.map { |game| game[:time] }

    assert_equal %w[10:00 11:30 13:00], times
  end

  # Playoffs und Pokalrunden legen einen Spieltag über mehrere Tage, und die
  # Spielnummern folgen dort der Paarung, nicht dem Kalender. Stünde die Nummer
  # vor dem Datum, liefe der Spielplan zeitlich rückwärts.
  test 'schedule haelt einen mehrtaegigen Spieltag in Kalenderreihenfolge' do
    league = build_league(build_go)
    club = build_club

    # Nummer 1 am zweiten Tag, Nummer 2 am ersten: genau der Fall, den die
    # Bundesliga-Playoffs erzeugen.
    { '2025-01-05' => 1, '2025-01-04' => 2 }.each do |date, number|
      game_day = GameDay.create!(league: league, arena: build_arena, club: club,
                                 number: 1, date: date)
      build_game(game_day,
                 build_team(league, club, "Heim #{number}"),
                 build_team(league, club, "Gast #{number}"),
                 game_number: number.to_s, start_time: '10:00')
    end

    dates = league.schedule.map { |game| game[:date] }

    assert_equal %w[2025-01-04 2025-01-05], dates
  end

  # K.-o.-Runden tragen „HF1", „FIN" oder „Pl. 3" als Spielnummer; schedule_item
  # macht daraus 0. Sie stehen nach ihrer Uhrzeit, und bei gleicher Uhrzeit
  # hinter den durchnummerierten Spielen statt davor.
  test 'schedule sortiert nicht-numerische Spielnummern nach Uhrzeit ein' do
    league = build_league(build_go)
    club = build_club
    game_day = GameDay.create!(league: league, arena: build_arena, club: club,
                               number: 1, date: '2025-01-01')

    # Das Spiel um Platz 3 läuft zeitgleich mit Nummer 2 und käme nach roher
    # Nummer (0) davor.
    { '1' => '10:00', 'FIN' => '11:00', 'Pl. 3' => '12:00', '2' => '12:00' }.each do |number, time|
      build_game(game_day,
                 build_team(league, club, "Heim #{number}"),
                 build_team(league, club, "Gast #{number}"),
                 game_number: number, start_time: time)
    end

    schedule = league.schedule

    assert_equal([1, 0, 2, 0], schedule.map { |game| game[:game_number] })
    assert_equal(%w[10:00 11:00 12:00 12:00], schedule.map { |game| game[:time] })
  end

  # Die Tabellenseite liest dieselben beiden Logo-Methoden, nur je Team statt je
  # Spiel (empty_table_item). Sie gehört zu den meistaufgerufenen öffentlichen
  # Seiten und wird zusätzlich vorgerendert.
  test 'die Tabelle laedt die Logo-Anhaenge gebuendelt statt pro Team' do
    league = build_league(build_go)
    club = build_club
    8.times { |i| build_team(league, club, "Team #{i}") }

    attachment_queries = capture_sql { league.table }
                         .count { |sql| sql =~ /\bfrom\s+"active_storage_attachments"/i }

    assert_operator attachment_queries, :<=, 2,
                    "Anhang-Queries skalieren mit der Teamanzahl (N+1): #{attachment_queries}"
  end

  private

  def capture_sql
    sqls = []
    subscriber = ActiveSupport::Notifications.subscribe('sql.active_record') do |*, payload|
      next if payload[:name] == 'SCHEMA'
      next if payload[:sql] =~ /^\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i

      sqls << payload[:sql]
    end
    yield
    sqls
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end
  # ---------------------------------------------------------------------------
  # Ligamodus playoff und Wettbewerbsgruppe (#603)
  # ---------------------------------------------------------------------------

  test 'competition_group: league und playoff liegen beide im Ligaspielbetrieb' do
    assert_equal League::GROUP_LIGA, League.new(league_modus: 'league').competition_group
    assert_equal League::GROUP_LIGA, League.new(league_modus: 'playoff').competition_group
  end

  test 'competition_group: cup ist Pokal, champ ist Meisterschaft' do
    assert_equal League::GROUP_POKAL, League.new(league_modus: 'cup').competition_group
    assert_equal League::GROUP_MEISTERSCHAFT, League.new(league_modus: 'champ').competition_group
  end

  test 'competition_group: fehlender Modus ergibt Ligaspielbetrieb, nicht nil' do
    # Sichere Richtung: Eine Sperre im Ligaspielbetrieb greift dann eher zu
    # weit als zu kurz. 1597 Altligen tragen keinen Modus.
    assert_equal League::GROUP_LIGA, League.new(league_modus: nil).competition_group
    assert_equal League::GROUP_LIGA, League.new(league_modus: '').competition_group
  end

  test 'competition_group: Altligen entscheiden über league_category_id' do
    assert_equal League::GROUP_LIGA, League.new(legacy_league: true, league_category_id: '1').competition_group
    assert_equal League::GROUP_POKAL, League.new(legacy_league: true, league_category_id: '4').competition_group
    assert_equal League::GROUP_MEISTERSCHAFT,
                 League.new(legacy_league: true, league_category_id: '102').competition_group
  end

  test 'knockout?: Pokal und Playoff ja, Liga und Meisterschaft nein' do
    assert League.new(league_modus: 'cup').knockout?
    assert League.new(league_modus: 'playoff').knockout?
    assert_not League.new(league_modus: 'league').knockout?
    assert_not League.new(league_modus: 'champ').knockout?
  end

  test 'league_modus: playoff ist ein gültiger Wert, Unsinn nicht' do
    league = build(:league, league_modus: 'playoff')
    assert league.valid?, league.errors.full_messages.join(', ')

    league.league_modus = 'endrunde'
    assert_not league.valid?

    # Altligen ohne Modus bleiben gültig.
    league.league_modus = nil
    assert league.valid?
  end

  test 'league_type gibt playoff nach außen weiter' do
    assert_equal 'playoff', build(:league, league_modus: 'playoff').league_type
  end

  test 'effective_age_group: erbt von der Hauptrunde, wenn das Feld leer ist' do
    haupt = create(:league, age_group: 'Herren', field_size: 'GF')
    playoff = create(:league, league_modus: 'playoff', age_group: nil, field_size: nil,
                              league_id_preround: haupt.id)

    assert_equal 'Herren', playoff.effective_age_group
    assert_equal 'GF', playoff.effective_field_size
  end

  test 'effective_age_group: eigener Wert schlägt den der Hauptrunde' do
    haupt = create(:league, age_group: 'Herren', field_size: 'GF')
    playoff = create(:league, league_modus: 'playoff', age_group: 'U17 Junioren', field_size: 'KF',
                              league_id_preround: haupt.id)

    assert_equal 'U17 Junioren', playoff.effective_age_group
    assert_equal 'KF', playoff.effective_field_size
  end

  test 'max_lineup_players: Großfeld 20, Kleinfeld 14, sonst keine Grenze' do
    assert_equal 20, build(:league, field_size: 'GF').max_lineup_players
    assert_equal 14, build(:league, field_size: 'KF').max_lineup_players
    assert_nil build(:league, field_size: nil).max_lineup_players
    assert_nil build(:league, field_size: 'XX').max_lineup_players
  end

  test 'max_lineup_players: Playoff ohne Feldgröße erbt die Grenze der Hauptrunde' do
    haupt = create(:league, field_size: 'KF')
    playoff = create(:league, league_modus: 'playoff', field_size: nil, league_id_preround: haupt.id)

    assert_equal 14, playoff.max_lineup_players
  end

  test 'preround_league: kein Selbstbezug und keine Endlosschleife' do
    league = create(:league, age_group: 'Herren')
    league.update_column(:league_id_preround, league.id)

    assert_nil league.reload.preround_league
    assert_equal 'Herren', league.effective_age_group
  end

  test 'full_hash nennt die Wettbewerbsgruppe' do
    league = create(:league, league_modus: 'playoff')
    assert_equal League::GROUP_LIGA, league.full_hash[:competition_group]
  end
end
