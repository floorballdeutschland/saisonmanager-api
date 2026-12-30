class PublicSecretaryController < ApplicationController
  skip_before_action :authenticate_user

  # GET /api/v2/public/secretary?token=XXX
  # Returns game day info + license lists for all games
  def show
    raw_token = params[:token]
    return render json: { message: 'Kein Token angegeben.' }, status: :bad_request unless raw_token.present?

    link = GameDaySecretaryLink.find_unexpired_by_token(raw_token)
    return render json: { message: 'Dieser Link ist ungültig oder abgelaufen.' }, status: :gone if link.nil?

    game_days = link.game_days
                    .includes(:arena, league: :game_operation)
                    .to_a
                    .sort_by { |gd| [gd.date.to_s, gd.league&.name.to_s] }

    # Wurden alle Spieltage des Links gelöscht, gibt es nichts mehr zu führen.
    # Ohne diesen Zweig käme eine 200 mit game_day: null zurück und die Seite
    # liefe in einen Fehler, statt den Link als ungültig zu melden.
    return render json: { message: 'Dieser Link ist ungültig oder abgelaufen.' }, status: :gone if game_days.empty?
    # Nach der Prüfung auf leere Spieltage: Ein Link ohne Spieltag gilt nie
    # mehr, „gilt erst ab" wäre eine falsche Zusage.
    return render_not_started(link) unless link.started?

    games = games_for(game_days)

    render json: {
      # Einzelner Spieltag für ältere Frontends, die game_days noch nicht kennen.
      game_day: game_days.first && game_day_json(game_days.first),
      game_days: game_days.map { |gd| game_day_json(gd) },
      games: games.map { |g| game_json(g) },
      license_lists: build_license_lists(games),
      valid_from: link.valid_from&.iso8601,
      expires_at: link.expires_at.iso8601,
      created_by: link.created_by&.fullname
    }
  end

  # POST /api/v2/public/secretary/redeem
  # Tauscht den abgetippten Kurzcode gegen den regulaeren Token.
  #
  # Getrennt von `show`: Der Token wird danach ueber `X-Secretary-Token` an
  # jeder Anfrage mitgefuehrt, der Code dagegen nur hier angenommen. Ein Code,
  # der ueberall gelten wuerde, waere an jedem Weg des Spielberichts zu raten;
  # hier ist es ein einzelner Endpunkt, den Rack::Attack drosselt.
  #
  # Die Antwort unterscheidet nicht zwischen unbekannt, abgelaufen und
  # zurueckgezogen -- so wenig wie `show` es beim Token tut. Aus der
  # Unterscheidung waere abzulesen, welche Codes es gibt.
  def redeem
    # Fehlendes Feld ist kein falscher Code, sondern ein kaputter Aufruf --
    # unterschieden wie in `show` beim Token. Der Einwand gegen ein Orakel weiter
    # unten gilt der Frage, welche Codes es gibt, nicht der, ob ueberhaupt eines
    # geschickt wurde.
    return render json: { message: 'Kein Code angegeben.' }, status: :bad_request if params[:code].blank?

    link, raw_token = GameDaySecretaryLink.redeem(params[:code])
    if link.nil?
      return render json: { message: 'Dieser Code ist ungültig oder abgelaufen.' }, status: :gone
    end

    # Dieselbe Pruefung wie in `show`: Sind alle Spieltage geloescht, gibt es
    # nichts mehr zu fuehren. Ohne sie nimmt `redeem` den Code an und die
    # Folgeseite meldet eine Sekunde spaeter das Gegenteil.
    if link.game_days.empty?
      return render json: { message: 'Dieser Code ist ungültig oder abgelaufen.' }, status: :gone
    end

    return render_not_started(link) unless link.started?

    render json: { token: raw_token, valid_from: link.valid_from&.iso8601, expires_at: link.expires_at.iso8601 }
  end

  private

  # Ein ausgedruckter Zettel wird gern vorab ausprobiert. „Ungültig" hieße dann,
  # sich einen neuen Code geben zu lassen, und der entwertet den gedruckten.
  # Deshalb ein eigener Status mit Datum: 403 statt 410, weil der Zugang nicht
  # weg ist, sondern noch nicht dran. Wer den Code richtig hat, erfährt damit
  # nichts, was nicht ohnehin auf dem Zettel steht.
  def render_not_started(link)
    render json: { message: link.not_started_message, valid_from: link.valid_from.iso8601 },
           status: :forbidden
  end

  # Spiele aller Spieltage des Links in der Reihenfolge, in der sie in der Halle
  # laufen. start_time ist Text (HH:MM); Spiele ohne Zeit hängen sich hinten an.
  #
  # game_day und dessen league werden mitgeladen: Sortierung und Ausgabe lesen
  # beide, und das Sekretariat lädt diese Seite am Tisch immer wieder neu.
  # Die id im Sortierschlüssel hält die Reihenfolge stabil – sort_by ist es
  # nicht, und zwei Spiele derselben Anwurfzeit sprängen sonst zwischen zwei
  # Abrufen hin und her.
  #
  # Ohne die Spiele einer entschiedenen Playoff-Serie (#1010): Sie finden nicht
  # statt, und der Code erlaubt für sie auch keine Eingaben
  # (SecretaryTokenAuthenticatable#secretary_token_permits_game?).
  def games_for(game_days)
    games = Game.where(game_day_id: game_days.map(&:id))
                .includes(:home_team, :guest_team, game_day: :league)
                .to_a
    obsolete = GameSeries.obsolete_game_ids(games)
    games.reject { |g| obsolete.include?(g.id) }
         .sort_by { |g| [g.game_day&.date.to_s, g.start_time.presence || '99:99', g.id] }
  end

  def game_day_json(game_day)
    {
      id: game_day.id,
      date: game_day.date,
      league: game_day.league&.name,
      # league_id + game_operation_slug ermöglichen im Frontend den direkten Link
      # zur Spielseite: /:association/:leagueId/spiel/:matchId. Gleiches Muster
      # wie bei den Schiri-Spieltagen.
      league_id: game_day.league&.id,
      arena: game_day.arena&.name,
      game_operation_slug: game_day.league&.game_operation&.slug
    }
  end

  def game_json(game)
    {
      id: game.id,
      game_number: game.game_number,
      start_time: game.start_time,
      home_team: game.home_team&.name,
      guest_team: game.guest_team&.name,
      game_status: game.game_status,
      # Bei mehreren Ligen in derselben Halle muss am Spiel erkennbar sein,
      # zu welchem Spieltag es gehört.
      game_day_id: game.game_day_id,
      league: game.game_day&.league&.name
    }
  end

  def build_license_lists(games)
    contexts = team_contexts(games)
    teams = Team.where(id: contexts.keys).index_by(&:id)

    # Vor dem Aufbau sortieren statt danach: Der Eintrag traegt nur den
    # zusammengesetzten Anzeigenamen, eine Sortierung darueber liefe nach
    # Vornamen.
    players_by_team = teams.keys.index_with do |team_id|
      Player.find_by_team_id(team_id).sort_by(&:license_list_sort_key)
    end
    # Eine Abfrage fuer alle Mannschaften der Halle, nicht eine je Spieler.
    # Ohne Zeitfenster in SQL: Der Link kann mehrere Spieltage mit
    # verschiedenen Daten umfassen, und massgeblich ist das Datum des
    # SPIELTAGS, nicht der Tag des Abrufs. Gefiltert wird deshalb je
    # Mannschaft mit `window_covers?`.
    suspensions = PlayerSuspension.active_by_player(players_by_team.values.flatten.map(&:id), date: nil)

    ordered_team_ids(contexts, teams).each_with_object({}) do |team_id, hash|
      team = teams[team_id]
      next unless team

      league  = contexts[team_id][:league]
      leagues = contexts[team_id][:leagues].presence || [league].compact
      date    = suspension_date(contexts[team_id][:date])

      entries = (players_by_team[team_id] || []).filter_map do |player|
        license = player.extr_license
        next unless license

        # Der Status OHNE Sperre ist die Grundlage, die Sperre kommt getrennt
        # dazu (#605): Eine Wettbewerbs- oder Ligasperre steht nicht in der
        # Lizenzhistorie, weil dieselbe Lizenz in der Liga gesperrt und im
        # Pokal erteilt sein kann. Wer nur die History liest, sieht sie nicht
        # -- am Spieltisch stand der Gesperrte deshalb als spielberechtigt.
        #
        # LicenseEffectiveStatus.base_entry wirft bei einem Historieneintrag
        # ohne Zeitstempel nicht. Frueher liess er `max_by` mit „comparison of
        # NilClass with String failed" auffliegen, und seit ein Link mehrere
        # Ligen umfasst, risse ein einziger solcher Datensatz die Lizenzlisten
        # aller Mannschaften der Halle mit.
        base_status = LicenseEffectiveStatus.base_entry(license)
        next unless base_status

        base_status_id = base_status['license_status_id'].to_i
        next unless [License::APPROVED, License::REQUESTED].include?(base_status_id)

        # Je Liga ausgewertet, nicht je Mannschaft: Tritt sie am selben Tag in
        # derselben Halle in Liga und Pokal an, steht dieselbe Lizenzliste
        # unter beiden Ueberschriften -- und eine Ligasperre gilt nur unter
        # einer von beiden.
        active = Array(suspensions[player.id]).select { |s| s.window_covers?(date) }
        suspended = leagues.select { |l| active.any? { |s| s.covers_license_in?(l, team) } }
        # Ohne Liga am Spieltag ist die Frage je Liga nicht zu beantworten.
        # Dann entscheidet die Mannschaft -- sonst faerbte ein Datenfehler eine
        # spielerweite Sperre auf „erteilt", und das ist die Richtung, in die
        # eine Lizenzliste nie irren darf.
        suspension = if leagues.any?
                       active.find { |s| suspended.any? { |l| s.covers_license_in?(l, team) } }
                     else
                       active.find { |s| s.covers_team?(team) }
                     end

        # to_i wie zwei Zeilen darueber: als String gespeicherte Status liessen
        # das Erteilungsdatum sonst leer – genau die Spalte, an der das
        # Sekretariat die Spielberechtigung abliest. Die juengste Erteilung nach
        # Zeitpunkt, nicht nach Array-Position (#725).
        approved_entry = license['history']&.select { |h| h['license_status_id'].to_i == License::APPROVED }
                                           &.max_by { |h| LicenseEffectiveStatus.sort_key(h) }

        # Spielberechtigung je Liga am Spieltag (api#892, § 6.8): wie die Sperre
        # je Überschrift; der Status selbst bleibt.
        at = GfPlayability.end_of_game_day(date)
        playability = leagues.filter_map do |l|
          result = GfPlayability.check(player, license, l, team, at:)
          result&.as_json&.merge(league_id: l.id)
        end

        {
          name: "#{player.first_name} #{player.last_name}",
          birthdate: player.birthdate,
          # `license_status` traegt die Sperre, sobald sie IRGENDEINE Liga
          # dieses Links erfasst -- auch wenn die Zeile unter zwei
          # Ueberschriften steht und nur unter einer gilt. Das ist Absicht:
          # Eine Ansicht, die `suspended_league_ids` noch nicht kennt (aeltere
          # Fassung, fremder Leser des oeffentlichen Links), liest genau dieses
          # Feld. Sie soll dann uebermarkieren und nicht „erteilt" behaupten --
          # vor dieser Aenderung fiel die Zeile bei einer Mannschafts- oder
          # spielerweiten Sperre ganz aus der Liste, „spielberechtigt" waere
          # also eine echte Verschlechterung gewesen.
          license_status: License::NAMES[suspension ? License::SUSPENDED : base_status_id],
          # Der Status OHNE Sperre, fuer die Feinentscheidung je Ueberschrift:
          # Die Liste weiss selbst nicht, unter welcher sie gerade steht, die
          # Ansicht schon.
          base_license_status: License::NAMES[base_status_id],
          suspended_league_ids: suspended.map(&:id),
          # Nur der Geltungsbereich, nicht die Begruendung -- wie im
          # Kaderdialog. Warum jemand gesperrt ist, bleibt der Verbandsansicht
          # vorbehalten.
          suspension_scope: suspension&.scope_summary,
          playability:,
          approved_at: approved_entry&.dig('created_at'),
          valid_until: license['valid_until'],
          # Bis zum Saisonwechsel gültig (api#1062), nicht bloß bis zum Datum.
          valid_until_expired: License.validity_expired?(license)
        }
      end

      hash[team_id.to_s] = {
        team_name: team.name,
        # Die Liga des Spieltags, in dem die Mannschaft an diesem Tag antritt –
        # nicht Team#league_id. Bei einem Pokalspiel in derselben Halle wäre das
        # ihre Hauptliga und damit die falsche Überschrift.
        #
        # `league_id`/`league_name` bleiben die FRÜHESTE Begegnung des Tages und
        # damit abwärtskompatibel. Maßgeblich für die Gruppierung ist aber
        # `leagues`: Tritt eine Mannschaft am selben Tag in derselben Halle in
        # zwei Ligen an (vormittags Liga, nachmittags Pokal), gehört ihre
        # Lizenzliste unter BEIDE Überschriften. Mit nur einer Liga fehlte sie
        # unter der zweiten vollständig, und das Sekretariat des zweiten Spiels
        # suchte sie dort vergeblich – in der flachen Liste vorher war sie
        # wenigstens auffindbar.
        league_id: league&.id,
        league_name: league&.name,
        leagues: leagues.map { |l| { id: l.id, name: l.name } },
        players: entries
      }
    end
  end

  # `game_days.date` ist eine Zeichenkette, keine Datumsspalte. Ohne lesbares
  # Datum bleibt der Tag des Abrufs -- die Lage von vorher, keine
  # Verschlechterung.
  def suspension_date(raw)
    Date.parse(raw.to_s)
  rescue ArgumentError, TypeError
    Date.current
  end

  # Mannschaft -> { Liga, Spieltagsdatum, alle Ligen } aus den Spielen des Links.
  # `games` kommt bereits nach Datum und Anwurf sortiert herein, die erste
  # Begegnung gibt also `:league` vor (Reihenfolge und Abwärtskompatibilität).
  #
  # `:leagues` sammelt darüber hinaus JEDE Liga, in der die Mannschaft an diesem
  # Link beteiligt ist. Ohne diese Sammlung bekäme eine Mannschaft, die
  # vormittags in der Liga und nachmittags im Pokal antritt, nur die frühere,
  # und unter der zweiten Überschrift fehlte ihre Lizenzliste ganz.
  def team_contexts(games)
    games.each_with_object({}) do |game, hash|
      game_day = game.game_day
      next unless game_day

      [game.home_team_id, game.guest_team_id].compact.each do |team_id|
        ctx = (hash[team_id] ||= { league: game_day.league, date: game_day.date.to_s, leagues: [] })
        ctx[:leagues] << game_day.league if game_day.league && ctx[:leagues].exclude?(game_day.league)
      end
    end
  end

  # Dieselbe Ordnung wie die Spieltage des Links: Datum, dann Liganame. Der
  # Mannschaftsname und die id hängen als Schlussglieder an, damit die Antwort
  # zwischen zwei Abrufen gleich bleibt.
  #
  # Ein Verlass ist das im Browser trotzdem nicht: `license_lists` ist ein
  # Objekt mit den Mannschafts-ids als Schlüssel, und JavaScript zieht
  # zahlenartige Schlüssel unabhängig von der Einfügereihenfolge nach vorn. Die
  # Ansicht ordnet deshalb selbst, anhand von league_id. Die Reihenfolge hier
  # ist für alle anderen Leser der Antwort.
  def ordered_team_ids(contexts, teams)
    contexts.keys.sort_by do |team_id|
      [contexts[team_id][:date], contexts[team_id][:league]&.name.to_s,
       teams[team_id]&.name.to_s, team_id]
    end
  end
end
