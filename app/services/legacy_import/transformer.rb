# frozen_string_literal: true

module LegacyImport
  # Reine Transformationen vom Alt-Schema (MariaDB, Zeilen als Hashes mit den
  # ursprünglichen Spaltennamen) in die Attribut-Hashes / JSONB-Strukturen des
  # neuen Rails-Modells. Keine DB-Zugriffe, keine Seiteneffekte – damit ohne
  # MariaDB in der CI testbar (siehe test/services/legacy_import/transformer_test.rb).
  #
  # Die Auflösung der globalen IDs (id_verein → club_id, id_spieler → player_id,
  # id_spielort → arena_id) erfüllt der Aufrufer über Remap-Tabellen; hier
  # werden sie als Parameter hereingereicht.
  module Transformer
    module_function

    # global_*_liga-Zeile → leagues-Attribute.
    #
    # `id_spielsystem` muss in BEIDE Felder: `table_modus` trägt den sprechenden
    # Namen, aber gerechnet wird aus `league_system_id` — League#won_points und
    # Geschwister lesen bei `legacy_league` ausschließlich daraus (1 ⇒ 3/1/2/1,
    # sonst ⇒ 2/0/0/0). Der ältere Importweg der Saisons ab 6 hat den Alt-Wert
    # genau dort abgelegt; blieb das Feld leer, fiel eine 3-Punkte-Liga still in
    # die 2-Punkte-Rechnung und verlor die Punkte für Unentschieden und
    # Verlängerung.
    #
    # `enable_scorer` steht bewusst NICHT hier, obwohl auch dieses Feld fehlte
    # (Spalten-Default false, die Scorerdaten kommen vollständig mit; ohne das
    # Flag rechnet das API die Liste zwar aus, das Frontend zeigt sie nur
    # nirgends an). Es ist keine Altdatenangabe, sondern eine
    # Anzeigeentscheidung, und `upsert` weist die Attribute von hier bei jedem
    # Re-Run auch bestehenden Ligen zu. Stünde es hier, machte ein zweiter Lauf
    # das Ausblenden bei U13 (`leagues:hide_scorer_for_youth`) wieder
    # rückgängig. Deshalb setzt der Import es als `create_only`-Vorgabe.
    def league_attrs(liga, game_operation_id:)
      kl = Vocab.klasse_attrs(liga['id_klasse'], liga['klasse_name'])
      kat = Vocab.kategorie_attrs(liga['id_kategorie'])
      spielsystem = liga['id_spielsystem'].to_i

      {
        game_operation_id:,
        season_id: Vocab.season_id(liga['id_saison']),
        name: liga['name'],
        short_name: liga['kurzname'],
        league_class_id: kl[:league_class_id],
        league_category_id: kat[:league_category_id],
        age_group: kl[:age_group],
        female: to_bool(liga['weiblich']) || kl[:female] || false,
        table_modus: Vocab::SPIELSYSTEM_TABLE_MODUS[spielsystem],
        league_system_id: (spielsystem.to_s if spielsystem.positive?),
        order_key: liga['ordnungsnr'].to_s,
        deadline: liga['stichtag'],
        legacy_league: true
      }.compact
    end

    # global_*_mannschaft-Zeile → teams-Attribute.
    def team_attrs(mannschaft, league_id:, club_id:, syndicate_club_ids: [])
      {
        league_id:,
        club_id:,
        name: mannschaft['name'],
        short_name: mannschaft['kurzname'],
        approved: to_bool(mannschaft['genehmigt']),
        syndicate: to_bool(mannschaft['sg']),
        syndicate_clubs: syndicate_club_ids
      }.compact
    end

    # global_*_spieltag-Zeile → game_days-Attribute.
    def game_day_attrs(spieltag, league_id:, arena_id:, club_id:)
      {
        league_id:,
        arena_id:,
        club_id:,
        number: spieltag['spieltag_nr'].to_i,
        date: normalized_game_day_date(spieltag['datum'])
      }.compact
    end

    # Das Spieltagsdatum ging bisher roh durch (`spieltag['datum'].to_s`),
    # obwohl `player_attrs` das Geburtsdatum längst mit `.strip[0, 10]`
    # normalisiert. Der ganze Bestand vergleicht diese Spalte als Zeichenkette:
    # Ein abweichendes Format findet weder seine Geschwister in derselben Halle
    # (`GameDay#hall_day_siblings`) noch den öffentlichen Livestream-Abruf.
    #
    # Zwei Formen, in dieser Reihenfolge:
    #   "2026-08-11T00:00:00", "2026-08-11 "  -> Präfix, wie bei geb_datum
    #   "11.08.2026", "2026-8-11"             -> über Date.parse
    #
    # Was beides nicht hergibt, bleibt unverändert stehen und läuft in die
    # Validierung von GameDay. Ein unlesbares Datum still auf nil zu setzen wäre
    # der schlechtere Tausch: Der Spieltag käme ohne Datum in die Datenbank, und
    # niemand erfährt davon.
    def normalized_game_day_date(raw)
      value = raw.to_s.strip
      return nil if value.blank?

      candidate = value[0, 10]
      return candidate if candidate.match?(GameDay::DATE_FORMAT)

      # Date.parse ist großzügig bis zur Selbstschädigung: "12" wird zum 12. des
      # LAUFENDEN Monats, "1.1.26" zu 2026-01-01. Ein erfundenes, plausibel
      # aussehendes Datum ist schlechter als ein stehen gelassener Rohwert, denn
      # es fällt danach nirgends mehr auf, während der Rohwert in die Validierung
      # von GameDay läuft und den Import laut scheitern lässt. Umgerechnet wird
      # deshalb nur, was eine vierstellige Jahreszahl mitbringt.
      return value unless value.match?(/\d{4}/)

      begin
        Date.parse(value).to_s
      rescue Date::Error
        value
      end
    end

    # global_*_begegnung-Zeile → games-Attribute (ohne JSONB; die werden über
    # build_events/build_players separat ergänzt). Altspiele gelten als
    # abgeschlossen und werden mit legacy = true entkoppelt.
    def game_attrs(begegnung, game_day_id:, home_team_id:, guest_team_id:, playoff: false)
      {
        game_day_id:,
        home_team_id:,
        guest_team_id:,
        game_number: begegnung['spielnummer'].to_s.presence,
        start_time: begegnung['uhrzeit'],
        forfait: begegnung['forfeit'].to_i,
        playoff:,
        referee1_string: begegnung['schiedsrichter'].presence,
        game_status: 'finalized',
        # Altspiele sind abgeschlossen – die Flags steuern u. a., ob das Spiel in
        # League#evaluate_table_results (Tabelle) und in der Scorerwertung zählt.
        started: true,
        ended: true,
        game_ended: true,
        legacy: true
      }.compact
    end

    # global_*_ereignis-Zeilen einer Begegnung → events-JSONB-Array im internen
    # Format (Referenz: fix_imported_game_format.rake). Tore-Spalten sind
    # KUMULATIV; das Team eines Tores wird über den Sprung im Spielstand
    # bestimmt (robuster als nur über die Trikotnummer).
    #
    # Drei Korrekturen aus #936:
    #   * `row` = Position in `zeile`-Reihenfolge. Game#result sortiert nach `row`;
    #     fehlte es, stand jedes Ereignis auf 0, und das Ergebnis hing an der
    #     zufällig erhaltenen Reihenfolge von sort_by.
    #   * Das Altsystem schrieb an Strafen oft den Stand 0:0 (1.143 Fälle), seltener
    #     einen veralteten anderen Stand (33), obwohl schon Tore gefallen waren.
    #     Game#result nimmt den Stand des letzten Ereignisses: 52 Spiele zeigten 0:0
    #     als Endergebnis, 102 falsche Drittel. Eine Strafe ändert den Stand nie,
    #     sie bekommt deshalb immer den laufenden. Ebenso eine Torzeile mit 0:0
    #     nach Toren (14 Fälle in den Dumps); sie schreibt den Stand nicht zurück.
    #   * Der laufende Stand wird nur von TOREN fortgeschrieben. Vorher setzte auch
    #     die 0:0-Strafe ihn zurück, und danach galt jeder Heimstand > 0 als Heimtor:
    #     398 Tore der falschen Mannschaft zugeordnet, die Nummer aus der leeren
    #     Heimspalte gelesen.
    def build_events(ereignis_rows)
      cur_home = 0
      cur_guest = 0

      # id_ereignis als zweiter Schlüssel: sort_by ist nicht stabil, und bei
      # gleicher `zeile` hinge `row` sonst vom Zufall ab.
      sorted = ereignis_rows.sort_by { |e| [e['zeile'].to_i, e['id_ereignis'].to_i] }
      sorted.each_with_index.map do |e, index|
        home_goals = e['tore_team1'].to_i
        guest_goals = e['tore_team2'].to_i
        penalty = e['id_strafe'].to_i.positive?
        leer_nach_toren = home_goals.zero? && guest_goals.zero? && (cur_home + cur_guest).positive?

        if penalty || leer_nach_toren
          home_goals = cur_home
          guest_goals = cur_guest
        end

        team = event_team(penalty:, row: e, home_goals:, guest_goals:, prev_home: cur_home, prev_guest: cur_guest)

        event = {
          'id' => e['id_ereignis'],
          'row' => index + 1,
          'period' => e['periode'],
          'time' => e['zeit'],
          'home_goals' => home_goals,
          'guest_goals' => guest_goals,
          'event_team' => team,
          'event_type' => penalty ? 'penalty' : 'goal'
        }

        number, assist = team == 'home' ? [e['nr_team1'], e['ass_team1']] : [e['nr_team2'], e['ass_team2']]
        number_key = team == 'home' ? 'home_number' : 'guest_number'
        assist_key = team == 'home' ? 'home_assist' : 'guest_assist'
        event[number_key] = number.to_i if number.to_i.positive?
        event[assist_key] = assist.to_i if assist.to_i.positive?

        if penalty
          event['penalty_id'] = Vocab::STRAFE_TO_PENALTY_ID[e['id_strafe'].to_i]
          event['penalty_code_id'] = e['id_strafcode'].to_i if e['id_strafcode'].to_i.positive?
        end

        unless penalty || leer_nach_toren
          cur_home = home_goals
          cur_guest = guest_goals
        end
        event
      end
    end

    # global_*_mitspieler-Zeilen einer Begegnung → players-JSONB
    # ({ 'home' => [...], 'guest' => [...] }). player_id_map bildet die alte
    # globale id_spieler auf die neue Player-ID ab; ohne Map wird die Alt-ID
    # durchgereicht (PoC). Gastspieler ohne id_spieler behalten Name/Vorname.
    def build_players(mitspieler_rows, player_id_map: nil)
      result = { 'home' => [], 'guest' => [] }

      mitspieler_rows.each do |m|
        team = m['team'].to_i == 1 ? 'home' : 'guest'
        old_pid = m['id_spieler'].to_i
        player_id = if old_pid.zero?
                      nil
                    elsif player_id_map
                      player_id_map[old_pid]
                    else
                      old_pid
                    end

        result[team] << {
          'player_id' => player_id,
          'trikot_number' => m['trikotnr'].to_i,
          'goalkeeper' => to_bool(m['torwart']),
          'captain' => to_bool(m['kapitain']),
          # Keys wie im Live-Erfassungspfad (GamesController#add_player_to_lineup),
          # damit Lesepfad/Frontend (full-name-Pipe) die Namen anzeigen.
          'player_name' => m['name'],
          'player_firstname' => m['vorname']
        }.compact
      end

      result
    end

    # global_*_betreuer-Zeilen → { 'home' => {...}, 'guest' => {...} } im Format
    # der Live-Spalten home_team_coaches/guest_team_coaches: ein Hash mit Keys
    # "coachN_string"/"coachN_signed" (vgl. GamesController). Altdaten kennen nur
    # den vollen Namen (betreuer1..5) ohne Vor-/Nachname-Split und eine
    # Unterschrift nur für betreuer1.
    def build_coaches(betreuer_rows)
      result = { 'home' => {}, 'guest' => {} }
      betreuer_rows.each do |b|
        side = b['team'].to_i == 1 ? 'home' : 'guest'
        (1..5).each do |i|
          name = b["betreuer#{i}"]
          result[side]["coach#{i}_string"] = name if name.present?
        end
        result[side]['coach1_signed'] = true if to_bool(b['betreuer1_unterschrift'])
      end
      result
    end

    # global_*_spielbericht-Zeile → Felder auf games. Schiris bleiben bewusst
    # Freitext (referee1/2_string, keine Verknüpfung zu referees). Liefert {}
    # ohne Bericht, damit der Aufrufer bedenkenlos mergen kann.
    def spielbericht_attrs(spielbericht)
      return {} if spielbericht.blank?

      {
        referee1_string: spielbericht['schiedsrichter1'].presence,
        referee2_string: spielbericht['schiedsrichter2'].presence,
        referee1_signed: to_bool(spielbericht['unterschrift_schiri1']),
        referee2_signed: to_bool(spielbericht['unterschrift_schiri2']),
        home_captain_signed: to_bool(spielbericht['unterschrift_kapitain1']),
        guest_captain_signed: to_bool(spielbericht['unterschrift_kapitain2']),
        home_timeout_string: spielbericht['timeout1'].presence,
        guest_timeout_string: spielbericht['timeout2'].presence,
        record_comment: spielbericht['kommentar'].presence,
        protest: to_bool(spielbericht['protest']),
        overtime: to_bool(spielbericht['verlaengerung'])
      }.compact
    end

    # global_*_lizenz-Zeile (+ zugehörige *_lizenzverlauf-Zeilen) → ein Eintrag
    # im players.licenses-JSONB. team_id ist die remappte Team-ID; license_id eine
    # herkunftsstabile ID (z. B. "LIC:fvd:2013_2014:42") für den idempotenten
    # Merge in player.licenses. Status-Verlauf wird chronologisch (nach timestamp)
    # in die history übernommen.
    def license_attrs(lizenz, verlauf_rows, team_id:, license_id:)
      kl = Vocab.klasse_attrs(lizenz['id_klasse'])
      kat = Vocab.kategorie_attrs(lizenz['id_kategorie'])

      history = (verlauf_rows || []).sort_by { |v| v['timestamp'].to_s }.map do |v|
        {
          'license_status_id' => Vocab::LIZENZSTATUS_TO_STATUS_ID[v['id_lizenzstatus'].to_i] || v['id_lizenzstatus'].to_i,
          'created_at' => v['timestamp'].to_s.tr(' ', 'T').presence
        }.compact
      end

      {
        'id' => license_id,
        'team_id' => team_id,
        'league_class_id' => kl[:league_class_id],
        'league_category_id' => kat[:league_category_id],
        'female' => to_bool(lizenz['weiblich']),
        'history' => history
      }.compact
    end

    # global_verein-Zeile → clubs-Attribute (für die Anlage fehlender Vereine).
    # clubs kennt keine Straße/Hausnummer auf Vereinsebene; nur Ort/PLZ werden
    # übernommen. state_association_id bleibt leer (kein Alt-Pendant).
    def club_attrs(verein)
      {
        name: verein['name'],
        short_name: verein['kurzname'].presence,
        city: verein['ort'].presence,
        postcode: verein['plz'].presence
      }.compact
    end

    # global_spielort-Zeile → arenas-Attribute (für die Anlage fehlender Spielorte).
    def arena_attrs(spielort)
      {
        name: spielort['name'],
        street: spielort['strasse'].presence,
        housenumber: spielort['hausnummer'].presence,
        postcode: spielort['plz'].presence,
        city: spielort['ort'].presence
      }.compact
    end

    # global_spieler-Zeile → players-Attribute (für die Anlage fehlender Spieler).
    # Geschlecht alt: 0=weiblich, 1=männlich → 'W'/'M' (Live-Konvention). nation_id
    # wird nicht gesetzt (kein zuverlässiges Alt-Mapping im Bundle). birthdate auf
    # 'YYYY-MM-DD' normalisiert – identisch zum PlayerResolver-Matchschlüssel, damit
    # ein frisch angelegter Spieler beim nächsten Lauf wiedergefunden wird.
    def player_attrs(spieler)
      {
        last_name: spieler['name'],
        first_name: spieler['vorname'],
        birthdate: spieler['geb_datum'].to_s.strip[0, 10].presence,
        # Nur explizite Werte mappen (0=weiblich, 1=männlich); fehlend/unbekannt → nil
        # (statt fälschlich 'W' bei leerem geschlecht).
        gender: { '0' => 'W', '1' => 'M' }[spieler['geschlecht'].to_s]
      }.compact
    end

    # ── intern ────────────────────────────────────────────────────────────────
    def event_team(penalty:, row:, home_goals:, guest_goals:, prev_home:, prev_guest:)
      unless penalty
        return 'home' if home_goals > prev_home
        return 'guest' if guest_goals > prev_guest
      end
      # Strafe oder kein Spielstand-Sprung: Team über gesetzte Trikotnummer.
      row['nr_team1'].to_i.positive? ? 'home' : 'guest'
    end

    def to_bool(val)
      val.to_i == 1
    end
  end
end
