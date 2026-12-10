class TeamsController < ApplicationController
  include IcalRenderable

  skip_before_action :authenticate_user, only: %i[show stats matches calendar]
  before_action :authenticate_public_request, only: %i[show stats matches]

  # GET /teams/1.json
  def show
    respond_to do |format|
      format.ics { render_ical(Game.by_team_id(params[:id]).with_ical_associations) }
    end
  end

  # GET /api/v2/calendar/teams/1.ics
  #
  # Bewusst ohne API-Key (siehe `authenticate_public_request` oben): Die Adresse
  # wird in ein Kalender-Programm eingetragen, und weder Google Calendar noch
  # Apple Kalender oder Outlook können einen eigenen Kopfzeilen-Wert
  # mitschicken. Mit Key-Zwang ist ein Abo technisch unmöglich.
  #
  # Vertretbar, weil ein Termin nur Begegnung, Zeit, Halle und den öffentlichen
  # Link enthält (siehe Game#ical, dort ausdrücklich `ip_class = 'PUBLIC'`) –
  # dieselben Angaben, die der Spielplan ohnehin öffentlich zeigt. Keine
  # personenbezogenen Daten, insbesondere keine Aufstellungen.
  def calendar
    render_ical(Game.by_team_id(params[:id]).with_ical_associations)
  end

  def stats
    team = Team.find(params[:id])
    team_season_id = season_id_for(team)
    return render_team_without_league(team) if team_season_id.blank?

    # All leagues this team participates in (main league + cup leagues)
    leagues = team.leagues.where(season_id: team_season_id).to_a
    primary_league = leagues.first

    # Die öffentliche Scorerliste folgt der Liga-Einstellung enable_scorer (in
    # der Altersklasse U13 und jünger per Vorgabe aus). Gefiltert wird pro
    # beitragender Liga, nicht pauschal über das Team: Spielt ein Team zusätzlich
    # in einer Liga ohne öffentliche Scorerliste (häufig bei Relegation und
    # Qualifikation, `enable_scorer` hat den Default false), bleiben die Punkte
    # aus den übrigen Ligen sichtbar, so wie sie unter `leagues/:id/scorer`
    # ohnehin öffentlich sind. Die Team-Summen unten zählen weiter alle Spiele,
    # sie sind keine personenbezogene Rangliste.
    visible_league_ids = leagues.select(&:enable_scorer).map(&:id)

    # Der teure Teil dieses Endpunkts: Er liest ALLE beendeten Spiele der Saison
    # und wertet je Spiel die Ereignis-Liste aus (Game#evaluate_scorer). Bisher
    # geschah das bei jedem Aufruf neu, obwohl das Ergebnis für alle Aufrufer
    # identisch ist und sich nur ändert, wenn ein Spielbericht abgeschlossen
    # wird. Deshalb gecacht, wie leagues/:id/scorer (dieselben Zahlen, nur je
    # Liga statt je Team) und players#stats.
    #
    # Gecacht werden ausschließlich die Zahlen. Die Spielernamen löst
    # scorer_entries weiter frisch auf, damit eine Umbenennung sofort sichtbar
    # bleibt, dieselbe Aufteilung wie in players#stats.
    #
    # Der Key trägt die Saison des Teams, sonst lieferte ein Team nach dem
    # Saisonwechsel die Werte der Vorsaison weiter. Die sichtbaren Ligen stehen
    # ebenfalls im Key: Schaltet eine Liga enable_scorer um, wirkt das damit
    # sofort und nicht erst nach Ablauf der TTL.
    scorer_stores = Rails.cache.fetch(
      "teams/#{team.id}/stats/scorer/#{team_season_id}/#{visible_league_ids.sort.join('-')}",
      expires_in: 5.minutes
    ) { collect_scorer_stores(team, team_season_id, visible_league_ids) }

    team_scorer_data = scorer_stores[:team]
    visible_scorer_data = scorer_stores[:visible]

    scorer_visible = visible_league_ids.present?
    scorer_list = scorer_visible ? scorer_entries(visible_scorer_data) : []
    totals_list = scorer_entries(team_scorer_data)

    # Recent results (last 10 ended games across all leagues, ordered by game day date)
    #
    # home_team/guest_team samt Logo-Anhängen, weil unten je Spiel
    # logo_small_url_fallback beider Mannschaften gelesen wird. Ohne den
    # Preload sind das bis zu 40 Anhang-Abfragen für diese zehn Zeilen.
    recent_games = Game.by_team_id(team.id)
                       .where(ended: true)
                       .joins(game_day: :league)
                       .where(leagues: { season_id: team_season_id })
                       .includes(game_day: :league,
                                 home_team: League::TEAM_WITH_LOGO_PRELOAD,
                                 guest_team: League::TEAM_WITH_LOGO_PRELOAD)
                       .order('game_days.date DESC')
                       .limit(10)
                       .map do |g|
      result = g.result
      {
        game_id:            g.id,
        game_number:        g.game_number,
        home_team_name:     g.home_team_name,
        home_team_logo:     g.home_team&.logo_small_url_fallback,
        guest_team_name:    g.guest_team_name,
        guest_team_logo:    g.guest_team&.logo_small_url_fallback,
        home_goals:         result&.dig(:home_goals),
        guest_goals:        result&.dig(:guest_goals),
        date:               g.game_day.date,
        league_id:          g.game_day.league.id,
        league_name:        g.game_day.league.name,
        league_short_name:  g.game_day.league.short_name
      }
    end

    # Upcoming games (next 10 across all leagues, not yet started).
    #
    # Ohne die Spiele einer entschiedenen Playoff-Serie (GameSeries, #1010):
    # Sie finden nicht mehr statt. Geladen wird deshalb mit Puffer und erst
    # nach dem Aussortieren auf zehn gekürzt.
    upcoming_candidates = Game.by_team_id(team.id)
                              .where(started: false)
                              .joins(game_day: :league)
                              .where(leagues: { season_id: team_season_id })
                              .where('game_days.date >= ?', Date.today)
                              .includes(game_day: :league,
                                        home_team: League::TEAM_WITH_LOGO_PRELOAD,
                                        guest_team: League::TEAM_WITH_LOGO_PRELOAD)
                              .order('game_days.date ASC')
                              .limit(20)
                              .to_a
    obsolete_ids = GameSeries.obsolete_game_ids(upcoming_candidates)
    upcoming_games = upcoming_candidates.reject { |g| obsolete_ids.include?(g.id) }
                                        .first(10)
                                        .map do |g|
      {
        game_id:            g.id,
        game_number:        g.game_number,
        home_team_name:     g.home_team_name,
        home_team_logo:     g.home_team&.logo_small_url_fallback,
        guest_team_name:    g.guest_team_name,
        guest_team_logo:    g.guest_team&.logo_small_url_fallback,
        date:               g.game_day.date,
        start_time:         g.start_time,
        league_id:          g.game_day.league.id,
        league_name:        g.game_day.league.name,
        league_short_name:  g.game_day.league.short_name
      }
    end

    leagues_info = leagues.map do |l|
      {
        id: l.id,
        name: l.name,
        short_name: l.short_name,
        game_operation_slug: l.game_operation.slug
      }
    end

    team_info = if primary_league
                  {
                    id: team.id,
                    name: team.name,
                    short_name: team.short_name,
                    logo_url: team.logo_url_fallback,
                    logo_small: team.logo_small_url_fallback,
                    league_id: primary_league.id,
                    league_name: primary_league.name,
                    leagues: leagues_info,
                    game_operation_id: primary_league.game_operation.id,
                    game_operation_name: primary_league.game_operation.name,
                    game_operation_short_name: primary_league.game_operation.short_name,
                    game_operation_slug: primary_league.game_operation.slug
                  }
                else
                  { id: team.id, name: team.name, short_name: team.short_name, league_name: nil, leagues: [] }
                end

    render json: {
      team:           team_info,
      scorer:         scorer_list,
      scorer_visible:,
      recent_games:,
      upcoming_games:,
      totals: {
        games:           totals_list.sum { |s| s[:games] } / [totals_list.size, 1].max, # avg
        goals:           totals_list.sum { |s| s[:goals] },
        assists:         totals_list.sum { |s| s[:assists] },
        penalty_minutes: totals_list.sum { |s| s[:penalty_minutes] }
      }
    }
  end

  # GET /api/v2/teams/:id/matches
  # Alle Spiele eines Teams über ALLE Wettbewerbe (Haupt-/Aufstiegsrunde, Playoffs,
  # Pokal …) der Saison des Teams als strukturierte JSON-Liste – im Gegensatz zum
  # iCal-Export (#show) und der gekappten Übersicht (#stats). Öffentlich (X-Api-Key).
  def matches
    team = Team.find(params[:id])
    team_season_id = season_id_for(team)
    return render_team_without_league(team) if team_season_id.blank?

    leagues = team.leagues.where(season_id: team_season_id).to_a
    leagues_info = leagues.map do |l|
      {
        id: l.id,
        name: l.name,
        short_name: l.short_name,
        game_operation_id: l.game_operation.id,
        game_operation_name: l.game_operation.name,
        game_operation_slug: l.game_operation.slug
      }
    end

    games = Game.by_team_id(team.id)
                .joins(game_day: :league)
                .where(leagues: { season_id: team_season_id })
                # club je game_day, weil schedule_item game_day.hosting_club
                # (= club.name) liest; home_team/guest_team + deren club und die
                # Logo-Anhänge beider, weil logo_url_fallback `logo.attached?`
                # prüft und bei fehlendem Team-Logo auf club.logo_url fällt
                # (siehe League::TEAM_WITH_LOGO_PRELOAD).
                .includes(game_day: %i[arena league club],
                          home_team: League::TEAM_WITH_LOGO_PRELOAD,
                          guest_team: League::TEAM_WITH_LOGO_PRELOAD)
                .order('game_days.date ASC')

    matches = games.map do |g|
      league = g.game_day.league
      # schedule_item liefert bereits Halle, Ergebnis/Status (started/ended/state),
      # notice_type und Teamnamen/-logos; hier ergänzt um IDs, Wettbewerbszuordnung
      # und einen groben, konsumentenfreundlichen Status.
      g.schedule_item.merge(
        home_team_id: g.home_team_id,
        home_team_club_id: g.home_team&.club_id,
        guest_team_id: g.guest_team_id,
        guest_team_club_id: g.guest_team&.club_id,
        league_id: league.id,
        league_name: league.name,
        league_short_name: league.short_name,
        status: match_status(g)
      )
    end

    # Dieselbe Verzögerung wie beim Liga-Spielplan: `schedule_item` enthält für
    # begonnene Spiele `result` und `result_string`, und diese Liste läuft über
    # dieselben öffentlichen Keys.
    matches = delay_live_scores(matches)

    render json: {
      team: {
        id: team.id,
        name: team.name,
        short_name: team.short_name,
        logo_url: team.logo_url_fallback,
        logo_small: team.logo_small_url_fallback
      },
      season_id: team_season_id,
      leagues: leagues_info,
      matches:
    }
  end

  # Team-Details inkl. Kontaktdaten (full_hash(true)) – nur Admin/SBK des
  # Spielbetriebs sowie VM/TM der eigenen Mannschaft.
  def admin_get_team
    if current_user
      team = Team.find(params[:id])

      if can_read_admin_team?(team)
        render json: team.full_hash(true)
      else
        render json: { message: 'Keine Berechtigung' }, status: :forbidden
      end
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  def admin_team_update
    if current_user
      create_modus = params[:id].zero?
      # check: game operation permission if create_modus
      #   has: create team for that go?
      #   else : unpermitted!
      # check: league permission unless create_modus
      #   has: update league for that league?
      #   else : unpermitted!
      l = League.find(params[:league_id])

      if create_modus && League.find(params[:league_id])&.game_operation&.user_permissions(current_user)&.include?(:create_team) # create
        if params[:team][:cup_leagues].present?
          invalid = invalid_cup_league_ids(params[:team][:cup_leagues], l.game_operation_id)
          return render json: { errors: ["Ungültige Liga-IDs: #{invalid.join(', ')}"] }, status: :unprocessable_entity if invalid.any?
        end

        tp = team_params
        team = Team.create(tp)

        # Ergebnis pruefen: Team.create gibt auch eine ungespeicherte Mannschaft
        # zurueck, und die Antwort wies sie als 201 Created mit `id: null` aus –
        # das Frontend meldete Erfolg fuer eine Mannschaft, die es nicht gibt.
        return render json: team.errors, status: :unprocessable_entity unless team.persisted?

        render json: team, status: :created
      elsif !create_modus && Team.find(params[:id])&.user_permissions(current_user)&.include?(:update_team) # update
        team = Team.find(params[:id])
        if params[:team][:cup_leagues].present?
          # Der Spielbetrieb kommt aus der eingereichten league_id, sonst aus der
          # bisherigen. Wer ein Team mit ins Leere zeigender league_id repariert,
          # schickt beides zusammen; die alte Liga taugt dann ohnehin nicht als
          # Bezug, und ohne diesen Zweig lief genau dieser Reparaturversuch in
          # einen 500er.
          go_id = League.find_by(id: params[:team][:league_id] || team.league_id)&.game_operation_id
          if go_id.nil?
            return render json: { errors: ['Mannschaft ist keiner gültigen Liga zugeordnet.'] },
                          status: :unprocessable_entity
          end

          invalid = invalid_cup_league_ids(params[:team][:cup_leagues], go_id, team.cup_leagues)
          return render json: { errors: ["Ungültige Liga-IDs: #{invalid.join(', ')}"] }, status: :unprocessable_entity if invalid.any?
        end

        # Auch der leere bzw. fehlende Fall: Genau dann werden alle Einträge
        # ausgetragen, und das ist die Richtung, die ohne Prüfung durchging.
        if params[:team].key?(:cup_leagues) && team.cup_leagues.present?
          go_id ||= League.find_by(id: params[:team][:league_id] || team.league_id)&.game_operation_id
          removals = unauthorized_cup_league_removals(params[:team][:cup_leagues], go_id, team.cup_leagues)
          if removals.any?
            return render json: { errors: ["Keine Berechtigung für Liga-IDs: #{removals.join(', ')}"] },
                          status: :forbidden
          end
        end

        if team.update(team_params)
          render json: team
        else
          render json: team.errors, status: :unprocessable_entity
        end
      else
        render json: { message: 'Keine Berechtigung' }, status: :forbidden
      end

    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  # DELETE /admin/teams/:id
  # Löscht ein Team endgültig – aber nur, wenn keine Spieler/Lizenzen und keine
  # Spiele daran hängen, damit keine Historie verloren geht.
  def destroy
    return render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized unless current_user

    team = Team.find(params[:id])

    unless team.user_permissions(current_user).include?(:delete_team)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    if Player.find_by_team_id(team.id).present?
      return render json: { message: 'Team kann nicht gelöscht werden: Es sind noch Spieler bzw. Lizenzen zugeordnet.' },
                    status: :unprocessable_entity
    end

    if Game.by_team_id(team.id).exists?
      return render json: { message: 'Team kann nicht gelöscht werden: Es existieren noch Spiele oder Ergebnisse.' },
                    status: :unprocessable_entity
    end

    if PlayerSuspension.where(team_id: team.id).exists?
      return render json: { message: 'Team kann nicht gelöscht werden: Es existieren noch Sperren, die diesem Team zugeordnet sind.' },
                    status: :unprocessable_entity
    end

    if RefereeFeedback.where(team_id: team.id).exists?
      return render json: { message: 'Team kann nicht gelöscht werden: Es existiert noch Schiedsrichter-Feedback für dieses Team.' },
                    status: :unprocessable_entity
    end

    team.destroy!
    head :no_content
  rescue ActiveRecord::InvalidForeignKey => e
    Rails.logger.info("Team##{params[:id]} destroy blocked by FK: #{e.message}")
    render json: { message: 'Team kann nicht gelöscht werden: Es existieren noch verknüpfte Einträge ' \
                            '(z.B. Spieltag-Bestätigungen).' },
           status: :unprocessable_entity
  end

  # PATCH /admin/teams/:id/info
  #
  # Name und Kürzel einer Mannschaft, vereinsseitig gepflegt. Bewusst ein
  # eigener, enger Weg statt eines Zweigs in #admin_team_update: Dort nimmt
  # `team_params` Verein, Liga und Pokal-Ligen mit, also den Spielbetrieb. Der
  # Vereinsmanager schreibt hier genau zwei Felder, und an einer Stelle, die
  # nicht versehentlich um weitere wachsen kann.
  def admin_update_info
    return render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized unless current_user

    team = Team.find(params[:id])
    permissions = team.user_permissions(current_user)

    unless permissions.include?(:update_team_info)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    if team.update(team_info_params)
      # Formgleich mit der Zeile aus ClubsController#admin_club_teams, damit die
      # Maske die Antwort ohne Lücke an die Stelle der bisherigen Zeile setzen
      # kann.
      render json: team.full_hash.merge(
        manage_logo: permissions.include?(:update_team_logo),
        manage_info: true,
        info_locked_by_season: false
      )
    else
      # `message` zusaetzlich zu `errors`: Der ErrorInterceptor des Frontends
      # wertet nur message/error aus und zeigt sonst seinen allgemeinen Satz.
      # Bei einem zu langen Kuerzel soll aber die Grenze dastehen, und ein
      # eigener Fehlerzweig in der Maske brauchte es dann doppelt.
      render json: { message: team.errors.full_messages.join(', '),
                     errors: team.errors.full_messages },
             status: :unprocessable_entity
    end
  rescue ActiveRecord::RecordNotFound
    render json: { message: 'Nicht gefunden' }, status: :not_found
  end

  # Abweichendes Logo einer Mannschaft. Ohne eigenes Logo zeigt die Mannschaft
  # überall das Logo ihres Vereins (Team#logo_url_fallback), dieser Endpunkt
  # setzt also die Ausnahme – der Regelfall bleibt das Vereinslogo.
  #
  # `:update_team_logo` und nicht `:update_team`: Der Verein pflegt sein Zeichen
  # selbst, die Spielbetriebsdaten der Mannschaft bleiben beim Verband.
  def admin_upload_logo
    if current_user
      team = Team.find(params[:id])

      unless team.user_permissions(current_user).include?(:update_team_logo)
        return render json: { message: 'Keine Berechtigung' }, status: :forbidden
      end

      unless params[:logo].present?
        return render json: { message: 'Kein Bild angefügt' }, status: :unprocessable_entity
      end

      if (error = logo_upload_error(params[:logo]))
        return render json: { message: error }, status: :unprocessable_entity
      end

      team.logo.attach(params[:logo])
      render json: { logo_url: team.logo_url, logo_small_url: team.logo_small_url }
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  # Abweichendes Logo zurücknehmen: Danach greift wieder das Vereinslogo.
  #
  # Antwort trägt deshalb die Adressen NACH dem Löschen, also die des
  # Vereinslogos (`logo_url_fallback`) – die Maske zeigt damit sofort das Bild,
  # das die Mannschaft ab jetzt überall trägt, ohne den Verein nachzuladen.
  # `logo_url` ist nach dem Purge leer und wäre als Antwort irreführend.
  def admin_delete_logo
    return render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized unless current_user

    team = Team.find(params[:id])

    unless team.user_permissions(current_user).include?(:update_team_logo)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    begin
      team.logo.purge if team.logo.attached?
      # Der Anhang ist über die Zuordnung gecacht; ohne reload liest der Fallback
      # weiter das gerade gelöschte Logo und die Maske zeigte es erneut an.
      team.reload
    rescue StandardError => e
      # Eng um den Ablage-Zugriff gelegt und nicht um die ganze Aktion: Ein
      # `rescue` am Methodenende fing auch das RecordNotFound von Team.find und
      # meldete eine unbekannte Mannschaft als 500 statt als 404.
      Rails.logger.error("Mannschaftslogo-Löschen fehlgeschlagen (Team #{team.id}): #{e.class}: #{e.message}")
      return render json: { message: 'Logo konnte nicht gelöscht werden.' }, status: :internal_server_error
    end

    render json: { logo_url: team.logo_url_fallback, logo_small_url: team.logo_small_url_fallback }
  end

  def team_params
    params.require(:team).permit(:club_id, :contact_email, :contact_person, :league_id, :name, :short_name, :syndicate,
                                 syndicate_clubs: [], cup_leagues: [])
  end

  private

  # Ausschließlich die beiden Felder aus #admin_update_info.
  def team_info_params
    params.require(:team).permit(:name, :short_name)
  end

  # Prüft die eingereichten `cup_leagues` (Pokal-/Endrundenwettbewerbe neben der
  # Hauptliga) und gibt die unzulässigen IDs zurück.
  #
  # Zulässig ist eine Liga, wenn sie
  #   1. im Spielbetrieb der Hauptliga liegt (der Regelfall, wie bisher),
  #   2. von der aufrufenden Person verwaltet werden darf (`:update_league`) –
  #      damit kann eine bundesweite SBK ihren Pokal an eine Mannschaft schreiben,
  #      deren Hauptliga in einem Landesverband liegt, ein LV-SBK aber weiterhin
  #      keine fremde Liga, oder
  #   3. schon vorher am Datensatz stand.
  #
  # Grund für 3.: Nimmt der Pokal-Spielbetrieb eine Mannschaft über
  # `LeaguesController#admin_add_existing_teams` auf, steht danach eine fremde
  # Liga in `cup_leagues`. Ohne diese Ausnahme liefe jedes spätere Speichern der
  # Mannschaft durch ihren eigenen Landesverband in einen 422 – die Maske schickt
  # das Feld unverändert mit, und der Datensatz wäre nur noch über die Konsole
  # zu ändern.
  #
  # Nicht existierende IDs sind immer unzulässig: `cup_leagues` ist ein
  # Integer-Array ohne Fremdschlüssel, eine ins Leere zeigende ID fällt sonst
  # nirgends auf.
  def invalid_cup_league_ids(submitted, home_go_id, existing = [])
    submitted_ids = Array(submitted).map(&:to_i).uniq
    existing_ids = Array(existing).map(&:to_i)
    leagues = League.where(id: submitted_ids).index_by(&:id)

    submitted_ids.reject do |id|
      league = leagues[id]
      # Zuerst die Existenz, dann der Bestandsschutz: Sonst wäre eine auf eine
      # gelöschte Liga zeigende Alt-ID für immer wieder zulässig, obwohl genau
      # solche Reste hier ausfallen sollen.
      next false if league.nil?
      next true if existing_ids.include?(id)

      league.game_operation_id == home_go_id ||
        league.user_permissions(current_user).include?(:update_league)
    end
  end

  # Wettbewerbe, die aus `cup_leagues` verschwinden würden und die der Aufrufer
  # nicht selbst verwalten darf.
  #
  # Ohne diese Prüfung wäre das Austragen ungeschützt: Das Aufnehmen und das
  # Entfernen über LeaguesController verlangen Rechte auf dem Wettbewerb, ein
  # `PUT admin/teams` mit verkürztem `cup_leagues` ging dagegen ohne jede Prüfung
  # durch – der eigene Landesverband hätte die Mannschaft aus dem fremden Pokal
  # nehmen können. Die Maske schickt vorhandene Einträge unverändert mit, sie
  # löst das also nicht aus.
  def unauthorized_cup_league_removals(submitted, home_go_id, existing)
    submitted_ids = Array(submitted).map(&:to_i)
    dropped = Array(existing).map(&:to_i) - submitted_ids
    return [] if dropped.empty?

    League.where(id: dropped).reject do |league|
      league.game_operation_id == home_go_id ||
        league.user_permissions(current_user).include?(:update_league)
    end.map(&:id)
  end

  # Die league_id eines Teams pinnt es normalerweise auf genau eine Saison
  # (Teams werden pro Saison neu importiert) – daher die Saison des Teams und
  # nicht current_season_id, das die Mannschaftsseite vergangener Saisons auf
  # die laufende Saison ziehen und dort nichts finden würde.
  #
  # team.league ist nil, wenn league_id leer ist oder auf eine gelöschte Liga
  # zeigt; dann liefern die Pokal-Ligen die Saison. Damit gilt die Aussage oben
  # für diesen Zweig gerade nicht: cup_leagues wird beim Speichern nur gegen den
  # Spielbetrieb geprüft, nie gegen die Saison, ein Team kann dort also Ligen
  # aus mehreren Saisons stehen haben. Genommen wird deshalb die jüngste.
  #
  # to_i ist noetig, weil leagues.season_id eine Textspalte ist: `.max` allein
  # sortiert lexikografisch und stellte "10" vor "9".
  #
  # Fehlt jede Liga, gibt es keine Saison und damit keine Daten (vorher 500,
  # Sentry SAISONMANAGER-1C).
  def season_id_for(team)
    team.league&.season_id || team.leagues.map(&:season_id).compact_blank.max_by(&:to_i)
  end

  # Ein Team ohne auflösbare Liga ist kein normaler 404, sondern ein kaputter
  # Datensatz. teams.league_id ist nullable, und bis #293 fehlte dort auch der
  # Fremdschlüssel; neue Waisen lässt die Datenbank seitdem nicht mehr zu, ein
  # Team ohne Liga (NULL) dagegen weiterhin. Ohne diese Meldung waere die Antwort von
  # „diese Mannschaft gibt es nicht" nicht zu unterscheiden, und der Fall fiele
  # niemandem mehr auf – der 500er war bisher das einzige Signal.
  #
  # Einmal je Team und Tag, sonst meldet jeder Seitenaufruf erneut. Genau dieses
  # Rauschen war der Anlass für den Nachbar-PR api#285.
  def render_team_without_league(team)
    if Rails.cache.write("orphan_team_reported/#{team.id}", true, unless_exist: true, expires_in: 1.day)
      Rails.logger.error(
        "orphan team: Team##{team.id} (#{team.name}), league_id=#{team.league_id.inspect}, " \
        "cup_leagues=#{team.cup_leagues.inspect}"
      )
      Sentry.capture_message("orphan team without resolvable league, team: #{team.id}") if defined?(Sentry)
    end

    render json: { success: false, message: 'Mannschaft ist keiner Liga zugeordnet.' },
           status: :not_found
  end

  SCORER_COUNTERS = %i[games goals assists penalty_2 penalty_2and2 penalty_5 penalty_10
                       penalty_ms_tech penalty_ms_full penalty_ms1 penalty_ms2 penalty_ms3].freeze

  # Addiert die Werte eines Spiels auf den Zwischenstand eines Spielers.
  # Summiert die Scorerwerte des Teams aus den beendeten Spielen der Saison,
  # einmal über alle Ligen (Team-Summen) und einmal nur über die Ligen, die ihre
  # Scorerliste öffentlich zeigen. Reine Zahlen, damit das Ergebnis cachebar
  # ist; die Namen kommen erst in scorer_entries dazu.
  #
  # Ein Spiel mit kaputten Ereignis-Daten darf die Auswertung der übrigen nicht
  # verhindern, deshalb wird je Spiel gerettet und weitergezählt.
  def collect_scorer_stores(team, team_season_id, visible_league_ids)
    team_scorer_data = {}
    visible_scorer_data = {}

    games = Game.by_team_id(team.id)
                .where(ended: true)
                .joins(game_day: :league)
                .where(leagues: { season_id: team_season_id })

    games.includes(:game_day).each do |game|
      next if game.result.nil?

      begin
        game_score = game.evaluate_scorer
        visible = visible_league_ids.include?(game.game_day.league_id)
        game_score.each do |player_id, score|
          next unless score[:team_id] == team.id

          add_scorer_score(team_scorer_data, player_id, score)
          add_scorer_score(visible_scorer_data, player_id, score) if visible
        end
      rescue StandardError => e
        Rails.logger.warn("evaluate_scorer failed for game #{game.id}: #{e.message}")
      end
    end

    { team: team_scorer_data, visible: visible_scorer_data }
  end

  def add_scorer_score(store, player_id, score)
    if store[player_id]
      SCORER_COUNTERS.each do |k|
        store[player_id][k] = (store[player_id][k] || 0) + (score[k] || 0)
      end
    else
      store[player_id] = score.dup
    end
  end

  # Baut aus dem Zwischenstand die sortierte Scorerliste inkl. Spielernamen.
  def scorer_entries(store)
    entries = store.values
    players = Player.where(id: entries.map { |s| s[:player_id] }).index_by(&:id)
    hidden = PublicPlayerNames.hidden_ids

    entries
      .sort_by { |s| [-(s[:goals] + s[:assists]), -s[:goals], -s[:games]] }
      .filter_map do |s|
        player = players[s[:player_id]]
        next if player.nil?

        first_name, last_name =
          PublicPlayerNames.mask_names(player.id, player.first_name, player.last_name, hidden)

        {
          player_id:    s[:player_id],
          first_name:,
          last_name:,
          games:        s[:games],
          goals:        s[:goals],
          assists:      s[:assists],
          scorer_points: s[:goals] + s[:assists],
          penalty_minutes: (s[:penalty_2] * 2) + (s[:penalty_2and2] * 4) +
                           (s[:penalty_5] * 5) + (s[:penalty_10] * 10) +
                           (s[:penalty_ms_tech] + s[:penalty_ms_full] +
                            s[:penalty_ms1] + s[:penalty_ms2] + s[:penalty_ms3]) * 25
        }
      end
  end

  # Grober Spielstatus für API-Konsumenten. Feinere Signale (started/ended/state,
  # notice_type, result/result_string) liefert schedule_item zusätzlich.
  def match_status(game)
    return 'cancelled' if game.notice_type == 'Canceled'
    return 'finished' if game.ended
    return 'running' if game.started

    'scheduled'
  end

  def can_read_admin_team?(team)
    ph = current_user.permission_hash
    # Kein `&.…to_i`: Fehlt die Liga, waere das Ergebnis 0, und 0 ist in den
    # Berechtigungen die Kennung fuer „alle Spielbetriebe". Der Vergleich
    # unten liefe dann gegen [0, 0] und damit versehentlich ueber die globale
    # Kennung. Heute faellt das nicht auf, weil nur global Berechtigte eine 0
    # in ph haben, aber die Zeile darf nicht von diesem Zufall abhaengen.
    go_id = team.league&.game_operation_id
    scopes = go_id.nil? ? [0] : [0, go_id]
    return true if ph[:admin].to_a.intersect?(scopes) || ph[:sbk].to_a.intersect?(scopes)
    return true if ph[:vm].present? && ph[:vm].intersect?(team.all_club_ids)

    ph[:tm].present? && ph[:tm].include?(team.id)
  end
end
