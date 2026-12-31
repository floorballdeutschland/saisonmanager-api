require 'csv'

class LeaguesController < ApplicationController
  include IcalRenderable

  # Öffentliche Actions: die Website (anonyme Sitzung), der Prerender und
  # externe Nutzer mit X-Api-Key. Alles andere verlangt eine Anmeldung, auch
  # jede künftig hinzukommende Action, solange sie hier nicht eingetragen wird.
  # Bis 12/2026 war es umgekehrt (Login nur für eine Ausnahmeliste), und
  # Verwaltungsaktionen ohne eigene Anmeldeprüfung liefen mit einer anonymen
  # Sitzung bis in `current_user.…` und endeten als 500.
  #
  # index und show: ältere Liga-Endpunkte, die externe Schlüsselinhaber
  # abrufen können; bleiben deshalb vorsichtshalber öffentlich.
  # penalties und penalty_codes liegen zwar unter user/, werden aber vom
  # Spielbericht auch über den Sekretariats-Link (ohne Anmeldung) geladen.
  PUBLIC_ACTIONS = %i[index show schedule game_day_schedule current_schedule table grouped_table final_standing
                      scorer shot_stats meta penalties penalty_codes].freeze

  # Kalender-Abos kommen ohne API-Key, weil Kalender-Programme keine eigene
  # Kopfzeile mitschicken können. Begründung an TeamsController#calendar.
  KEYLESS_ACTIONS = %i[calendar].freeze

  # Meldung, wenn die Importmaske ohne ausgewählte Datei abgeschickt wurde.
  # Als Konstante, damit der Test genau den Text prüft, den die Maske zeigt.
  FEHLENDE_IMPORTDATEI = 'Keine Importdatei erhalten. Bitte zuerst eine Datei auswählen.'.freeze

  # Meldung, wenn die hochgeladene Datei sich nicht als Arbeitsmappe öffnen
  # lässt. Bewusst getrennt von „Datei ungütig, Vorlage verwenden!" weiter
  # unten: Das meint eine lesbare Mappe mit falschem Blattnamen.
  DATEI_NICHT_LESBAR = 'Datei konnte nicht gelesen werden. Bitte die unveränderte Excel-Vorlage (.xlsx) hochladen.'.freeze

  # Spaltenüberschriften des Import-Blattes. Vorlage und Export teilen sie sich,
  # damit der Export nicht stillschweigend von dem abweicht, was
  # #admin_schedule_import_games in genau dieser Reihenfolge aus A..L liest.
  SCHEDULE_COLUMNS = ['Spieltagsnummer', 'Spielnummer', 'Gruppierung', 'Datum', 'Anpfiff', 'ID der Halle',
                      'ID des Ausrichtenden Vereins', 'ID des Heimteams', 'ID des Gastteams',
                      'angesetzte Schiris', 'Serien-Titel', 'Nummer der Serie'].freeze

  # Zusätzliche Spalten des Exports. Sie stehen bewusst rechts von
  # SCHEDULE_COLUMNS: Die ID-Spalten allein sind außerhalb des Saisonmanagers
  # nicht lesbar, und ein Klartextblock davor oder dazwischen würde die
  # Spaltenreihenfolge des Imports zerstören.
  SCHEDULE_EXPORT_COLUMNS = %w[Heimteam Gastteam Halle Ausrichter Spiel-ID].freeze

  # Formate des Spielplan-Exports. Ohne diese Liste beantwortete ein Aufruf mit
  # unbekannter oder fehlender Endung die Anfrage NICHT mit 406: `respond_to`
  # wirft ActionController::UnknownFormat, das ist ein StandardError, und der
  # globale rescue_from im ApplicationController macht daraus auf Produktion
  # einen 500er samt Sentry-Meldung. Ein Lesezeichen ohne Endung genügte dafür.
  SCHEDULE_EXPORT_FORMATS = %w[xlsx csv].freeze

  skip_before_action :authenticate_user, only: PUBLIC_ACTIONS + KEYLESS_ACTIONS
  before_action :authenticate_public_request, only: PUBLIC_ACTIONS
  before_action -> { require_api_feature!(:league_shot_stats) }, only: :shot_stats
  after_action :track_public_view,
               only: %i[schedule current_schedule game_day_schedule table grouped_table final_standing scorer],
               if: -> { response.successful? }

  # GET /leagues
  def index
    @leagues = League.all.order(season_id: :desc, game_operation_id: :asc).order('order_key::int')
    @gos = {}
    GameOperation.all.each { |go| @gos[go.id] = go }
  end

  def admin_league_index
    if current_user
      result = League.admin_user_leagues(current_user)

      render json: result
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  def admin_league_team_index
    if current_user
      league = League.find(params[:id])

      if league && admin_or_sbk_for_league?(league)
        render json: league.hash_with_teams
      else
        render json: { message: 'Keine Berechtigung' }, status: :forbidden
      end
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  def admin_league_update
    if current_user
      create_modus = params[:id].zero?
      # check: game operation permission if create_modus
      #   has: create league for that go?
      #   else : unpermitted!
      # check: league permission unless create_modus
      #   has: update league for that league?
      #   else : unpermitted!
      if create_modus && GameOperation.find(params[:game_operation_id])&.user_permissions(current_user)&.include?(:create_league) # create

        lp = league_params
        drop_license_fee_exempt_unless_permitted!(lp, params[:game_operation_id])
        if BUNDESLIGA_CLASSES.include?(lp[:league_class_id]) && !buli_permitted?(current_user)
          return render json: { message: 'Keine Berechtigung für diese Ligaklasse' }, status: :forbidden
        end

        lp[:season_id] = Setting.current_season_id
        lp[:legacy_league] = false
        # Anzeige-Namen der Klasse/Kategorie einfrieren, damit eine spätere
        # Umbenennung in Setting alte Ligen nicht rückwirkend verändert.
        lp[:league_class_name] = Setting.league_class(lp[:league_class_id]).presence if lp[:league_class_id].present?
        lp[:league_category_name] = Setting.league_category(lp[:league_category_id]).presence if lp[:league_category_id].present?
        league = League.create(lp)

        if league.persisted?
          render json: league, status: :created
        else
          render json: { message: league.errors.full_messages.join(', ') }, status: :unprocessable_entity
        end
      elsif !create_modus && League.find(params[:id])&.user_permissions(current_user)&.include?(:update_league) # update
        league = League.find(params[:id])
        lp = league_params
        drop_license_fee_exempt_unless_permitted!(lp, league.game_operation_id)
        effective_class = lp[:league_class_id] || league.league_class_id
        if BUNDESLIGA_CLASSES.include?(effective_class) && !buli_permitted?(current_user)
          return render json: { message: 'Keine Berechtigung für diese Ligaklasse' }, status: :forbidden
        end

        if league.update(lp)
          render json: league
        else
          # message-Key, damit der Frontend-ErrorInterceptor den Text durchreicht
          render json: { message: league.errors.full_messages.join(', ') }, status: :unprocessable_entity
        end
      else
        render json: { message: 'Keine Berechtigung' }, status: :forbidden
      end

    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  # DELETE /admin/leagues/:id
  # Löscht eine Liga endgültig. Alles, was echte Historie darstellt (angepfiffene
  # Spiele, Lizenzen, Sperren, Feedback, Verweise anderer Ligen), blockiert die
  # Löschung mit einer erklärenden Meldung – siehe league_delete_blocker. Ein
  # noch ungespielter Spielplan und leere Teams werden dagegen mit abgeräumt,
  # sonst wäre eine falsch angelegte oder falsch importierte Liga praktisch
  # nicht mehr entfernbar.
  def admin_league_delete
    league = League.find(params[:id])

    unless league.user_permissions(current_user).include?(:delete_league)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    if (blocker = league_delete_blocker(league))
      return render json: { message: blocker }, status: :unprocessable_entity
    end

    ActiveRecord::Base.transaction do
      delete_existing_schedule!(league)
      Team.where(league_id: league.id).find_each(&:destroy!)
      league.destroy!
    end

    Rails.logger.info("League##{league.id} (#{league.name}) gelöscht von User##{current_user.id}")
    head :no_content
  rescue ActiveRecord::InvalidForeignKey => e
    Rails.logger.info("League##{params[:id]} destroy blocked by FK: #{e.message}")
    render json: { message: 'Liga kann nicht gelöscht werden: Es existieren noch verknüpfte Einträge.' },
           status: :unprocessable_entity
  end

  def admin_game_schedule
    if current_user
      league = League.find(params[:id])

      if league && admin_or_sbk_for_league?(league)
        # :games hier bewusst NICHT preloaden – full_hash(true) lädt die Spiele
        # ohnehin neu (mit eigener .order + Team/Club-includes), der Preload
        # wäre verworfen.
        items = league.game_days.includes(:arena, :club).map do |gd|
                  gd.full_hash(true)
                end.sort_by do |gd|
                  game_day_sort_key(gd[:id], gd[:number], gd[:date], gd[:games].map { |game| game[:game_number] })
                end
        render json: items
      else
        render json: { message: 'Keine Berechtigung' }, status: :forbidden
      end
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  def admin_schedule_import_template
    if current_user
      @league = League.find(params[:id])

      if @league
        if @league.user_permissions(current_user)&.include?(:download_template)
          @arenas = Arena.active.order(:city, :name)
          @teams = @league.teams
          @clubs = @teams.map(&:all_clubs).flatten.uniq

          @columns = SCHEDULE_COLUMNS

          render xlsx: 'admin_schedule_import_template', filename: "import_template_#{@league.id}.xlsx"
        else
          render json: { message: 'Kein Zugriff' }, status: :forbidden
        end

      else
        render json: { message: 'Keine passende Liga gefunden.' }, status: :not_found
      end
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  # GET admin/leagues/:id/schedule_export.(xlsx|csv)
  #
  # Gibt den bestehenden Spielplan in derselben Spaltenfolge aus, in der ihn der
  # Import liest. Gedacht ist er für die Weiterverarbeitung außerhalb des
  # Saisonmanagers (Vereins- und Verbandsseiten, Tabellenkalkulation): deshalb
  # neben den ID-Spalten die Klartextnamen und die Spiel-ID als Rückbezug.
  #
  # Bewusst KEINE 1:1-Kopie der Importvorlage: Deren Blatt heißt "Import", trägt
  # die Liga-ID in A2 und neun Zeilen Anleitung über den Überschriften. Für ein
  # Format, das andere Systeme einlesen sollen, wäre das nur Ballast. Ein
  # Rückweg über den Import ist damit nicht vorgesehen – er wäre ohnehin nur bis
  # zum ersten Anpfiff möglich (siehe #league_schedule_started?) und ersetzt den
  # Spielplan samt Ansetzungen und Bestätigungen vollständig.
  def admin_schedule_export
    return render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized unless current_user

    @league = find_league_or_not_found
    return if @league.nil?

    unless @league.user_permissions(current_user)&.include?(:export_schedule)
      return render json: { message: 'Kein Zugriff' }, status: :forbidden
    end

    # Vor dem Laden der Zeilen: Ein unbrauchbares Format soll nicht erst den
    # ganzen Spielplan einlesen, um danach abgewiesen zu werden.
    unless SCHEDULE_EXPORT_FORMATS.include?(params[:format].to_s)
      return render json: { message: 'Nicht unterstütztes Format. Möglich sind .xlsx und .csv.' },
                    status: :not_acceptable
    end

    @columns = SCHEDULE_COLUMNS + SCHEDULE_EXPORT_COLUMNS
    @rows = schedule_export_rows(@league)
    @teams = @league.teams

    respond_to do |format|
      format.xlsx { render xlsx: 'admin_schedule_export', filename: schedule_export_filename(@league, 'xlsx') }
      format.csv do
        # Zeichensatz ausdrücklich benennen: Die Datei trägt Umlaute (Hallen-,
        # Vereins- und Schiedsrichternamen), und ohne Angabe rät der Empfänger.
        # Bewusst OHNE BOM: Der BOM hilft nur dem Doppelklick in Excel unter
        # Windows und steht dafür als unsichtbares Zeichen in der ersten
        # Überschrift, wo ihn ein einlesendes System mitliest. Für den Weg in
        # die Tabellenkalkulation gibt es die xlsx-Fassung.
        send_data schedule_export_csv(@columns, @rows),
                  filename: schedule_export_filename(@league, 'csv'),
                  type: 'text/csv; charset=utf-8'
      end
    end
  end

  def admin_schedule_import_games
    # Bewusst zwei getrennte Prüfungen: Bis 27.08.2026 hingen fehlende Anmeldung
    # und fehlende Datei in einer Bedingung, deren Else-Zweig pauschal mit 401
    # "Nicht eingeloggt." antwortete. Ein 401 ist im Frontend aber der einzige
    # Status, der abmeldet (ErrorInterceptor: logout + Weiterleitung auf /login).
    # Wer den Knopf ohne ausgewählte Datei drückte, flog also aus einer voll
    # gültigen Sitzung. Kein Randfall: In den 30 Tagen vor diesem Fix trugen auf
    # Produktion 11 von 12 Importversuchen `"file"=>""`.
    #
    # Die Anmeldung prüft seit 12/2026 `authenticate_user` (die Action steht
    # nicht in PUBLIC_ACTIONS). Die Zeile bleibt als zweite Sicherung.
    return render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized unless current_user

    if params[:file].blank?
      # Antwortform wie die übrigen Importfehler weiter unten (JSON-String in
      # `message`), damit die Maske die Meldung in ihre Fehlerliste stellt.
      # Status 422 statt 400, weil ein Pflichtparameter fehlt und nicht etwa
      # eine Datei unlesbar ist – dieselbe Lesart wie beim
      # ParameterMissing-Handler im ApplicationController.
      return render json: { message: { errors: [FEHLENDE_IMPORTDATEI], warnings: [] }.to_json },
                    status: :unprocessable_entity
    end

    errors = []
    warnings = []

    # Alles, was beim Öffnen der Datei schiefgeht, ist ein Eingabefehler und
    # keine Störung: eine verwechselte Datei (Creek prüft die Endung und wirft
    # `RuntimeError: Not a valid file format.`), eine in .xlsx umbenannte
    # Fremddatei (`Zip::Error`), ein gültiges Zip ohne Tabellenteil
    # (`Errno::ENOENT` beim Griff nach xl/workbook.xml). Ohne diesen rescue
    # landete das alles im globalen StandardError-Handler und damit als 500
    # „Server-Fehler." samt Sentry-Meldung. Für die hochladende Person las sich
    # ein verwechseltes Dateiformat damit als Serverstörung, an der sie nichts
    # ändern kann.
    #
    # Die weite Fehlerklasse ist hier Absicht und keine Nachlässigkeit: Sie
    # umschließt nur diese zwei Zeilen, in denen ausschließlich eine fremde
    # Datei verarbeitet wird. Damit ein echter Bibliotheksfehler trotzdem
    # auffindbar bleibt, geht er ins Log, nur eben nicht als Alarm.
    begin
      creek = Creek::Book.new params[:file], with_headers: false
      sheet = creek.sheets[0]
    rescue StandardError => e
      Rails.logger.warn("Spielplanimport: Datei nicht lesbar (#{e.class}: #{e.message})")
      return render json: { message: { errors: [DATEI_NICHT_LESBAR], warnings: }.to_json },
                    status: :unprocessable_entity
    end

    # Eine Arbeitsmappe ganz ohne Blätter fiele sonst erst unten bei
    # `sheet.name` auf, wieder als 500.
    if sheet.nil?
      return render json: { message: { errors: [DATEI_NICHT_LESBAR], warnings: }.to_json },
                    status: :unprocessable_entity
    end

    user_id = current_user.id

    if sheet.name == 'Import'
      league = League.find(sheet.simple_rows.to_a[1]['A'])
      if league

        if league.user_permissions(current_user)&.include?(:import_games)

          # Ein Re-Import ist erlaubt, solange noch kein Spiel begonnen/gespielt
          # wurde – der bestehende (nur geplante) Spielplan wird dann unten
          # komplett ersetzt. Sobald ein Spiel begonnen/gespielt ist, wird der
          # gesamte Import blockiert (kein Teil-Überschreiben).
          if league_schedule_started?(league)
            errors << 'Liga hat bereits begonnene oder gespielte Spiele – ein erneuter Import ist nicht mehr möglich.'
          end

          arena_ids = Arena.active.pluck(:id)
          teams = league.teams
          team_ids = teams.map(&:id)
          club_ids = teams.map(&:all_club_ids).flatten.compact.uniq

          game_days = {}
          games = {}
          used_game_numbers = []

          sheet.simple_rows.each_with_index do |row, i|
            next if i < 9
            break if row['A'].blank? || errors.present?

            game_days[row['C'].to_i] ||= {}
            games[row['C'].to_i] ||= []

            home_team_id = if row['H'].present? && team_ids.include?(row['H'].to_i)
                             row['H'].to_i
                           else
                             errors << "Zeile #{i + 1}: Heimteam nicht erkannt"
                             nil
                           end

            guest_team_id = if row['I'].present? && team_ids.include?(row['I'].to_i)
                              row['I'].to_i
                            else
                              errors << "Zeile #{i + 1}: Gastteam nicht erkannt"
                              nil
                            end

            game_number = if row['B'].present? && !used_game_numbers.include?(row['B'].to_i)
                            number = row['B'].to_i
                            used_game_numbers << number

                            number
                          else
                            errors << "Zeile #{i + 1}: Spielnummer nicht erkannt, oder doppelt verwendet"
                            nil
                          end

            parsed_start_time = if row['E'].instance_of?(Time)
                                  row['E'].strftime('%H:%M')
                                elsif row['E'].instance_of?(String) && /^[0-2]\d{1}:\d{2}$/.match(row['E'])
                                  row['E']
                                elsif row['E'].instance_of?(String) && /^[0-2]\d{1}:\d{2}:\d{2}$/.match(row['E'])
                                  row['E'][0..4]
                                else
                                  errors << "Zeile #{i + 1}: Startzeit nicht erkannt, falsches Format?"
                                  nil
                                end

            games[row['C'].to_i] << {
              home_team_id:,
              game_number:,
              guest_team_id:,
              start_time: parsed_start_time,
              nominated_referee_string: row['J'].present? ? row['J'] : '',
              series_title: import_cell_string(row['K']),
              series_number: import_cell_string(row['L']),
              created_by: user_id
            }

            next if game_days[row['C'].to_i].present?

            parsed_date = if row['D'].instance_of?(Date)
                            row['D'].to_s
                          elsif row['D'].instance_of?(Time)
                            row['D'].to_date.to_s
                          elsif row['D'].instance_of?(String)
                            begin
                              Date.parse(row['D']).to_s
                            rescue Date::Error => e
                              errors << "Zeile #{i + 1}: Fehlerhaftes Datum #{row['D'].class}, #{row['D']}"
                            end
                          else
                            errors << "Zeile #{i + 1}: Datum nicht erkannt #{row['D'].class}, #{row['D']}"
                            nil
                          end

            arena_id = if row['F'].present?
                         if arena_ids.include?(row['F'].to_i)
                           row['F'].to_i
                         else
                           errors << "Zeile #{i + 1}: Halle nicht erkannt"
                           nil
                         end
                       else
                         warnings << "Zeile #{i + 1}: Keine Halle hinterlegt"
                         nil
                       end

            club_id = if row['G'].present?
                        if club_ids.include?(row['G'].to_i)
                          row['G'].to_i
                        else
                          errors << "Zeile #{i + 1}: Ausrichter nicht erkannt"
                          nil
                        end
                      else
                        warnings << "Zeile #{i + 1}: Kein Ausrichter hinterlegt"
                        nil
                      end

            game_day_number = if row['A'].present?
                                row['A'].to_i
                              else
                                errors << "Zeile #{i + 1}: Spieltagsnummer nicht erkannt"
                                nil
                              end

            game_days[row['C'].to_i] = {
              date: parsed_date,
              number: game_day_number,
              league_id: league.id,
              arena_id:,
              club_id:,
              created_by: user_id
            }

            # test
          end
        else
          errors << 'fehlende Berechtigung'
        end
      else
        errors << 'Liga konnte nicht gefunden werden, Abbruch.'
      end
    else
      errors << 'Datei ungütig, Vorlage verwenden!'
    end

    if errors.present?
      render json: { message: { errors:, warnings: }.to_json },
             status: :bad_request
    else
      begin
        # Löschen + Neuanlegen atomar: schlägt das Neuanlegen fehl, rollt die
        # Transaktion inkl. Löschung zurück; der bisherige Spielplan bleibt
        # erhalten. Da die Parse-Fehlerprüfung oben schon durchlaufen ist,
        # wird nur bei fehlerfreiem Import gelöscht/ersetzt.
        ActiveRecord::Base.transaction do
          rebuild_schedule!(league, game_days, games)
        end

        render json: { errors:, warnings: }
      rescue ActiveRecord::RecordInvalid => e
        # Neuanlage fehlgeschlagen -> Transaktion wurde zurückgerollt, der
        # bestehende Spielplan ist unverändert. Sauberer Fehler statt 500.
        render json: { message: { errors: ["Import fehlgeschlagen, Spielplan unverändert: #{e.message}"],
                                  warnings: }.to_json },
               status: :bad_request
      end
    end
  end

  # Kopiert erteilte Lizenzen der Vorrundenteams an die eigenen Mannschaften einer
  # Fortführung. Seit api#1065 die Ausnahme: In der Regel spielt dieselbe Mannschaft
  # weiter (cup_leagues), dann gibt es nichts zu kopieren.
  #
  # Kopiert wird nur an Mannschaften mit gespeicherter Zuordnung zum Vorrundenteam.
  # Die Heuristik über Verein, Name und Kürzel liefert nur noch Vorschläge
  # (continuation_teams); ohne Zuordnung meldet die Antwort die Mannschaft unter
  # `unmapped`, statt zu raten.
  def copy_preround_licenses
    return render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized unless current_user

    league = League.find(params[:id])

    unless league.user_permissions(current_user).include?(:update_league)
      return render json: { message: 'Keine Berechtigung!' }, status: :forbidden
    end

    preround_leagues = league.preround_leagues
    if preround_leagues.empty?
      message = league.preround_league_ids.empty? ? 'Keine Vorrunden-Liga konfiguriert.' : 'Vorrunden-Liga nicht gefunden.'
      status = league.preround_league_ids.empty? ? :unprocessable_entity : :not_found
      return render json: { message: }, status:
    end

    overview = league.continuation_team_overview
    mapped = overview.select { |row| row[:form] == 'mapped' }
    unmapped = overview.select { |row| row[:form] == 'unmapped' }.map { |row| row.slice(:team_id, :name) }
    current_teams = league.teams.index_by(&:id)

    copied_count = 0

    ActiveRecord::Base.transaction do
      mapped.each do |row|
        current_team = current_teams[row[:team_id]]
        next unless current_team

        Player.find_by_team_id(row[:preround_team_id]).uniq(&:id).each do |player|
          # Basis-Status (api#891 Abschnitt 7): Eine gesperrte erteilte Lizenz
          # wird mitkopiert, die Sperre gilt dann auch für die Kopie.
          preround_license = (player.licenses || []).find do |l|
            l['team_id'].to_i == row[:preround_team_id] &&
              LicenseEffectiveStatus.base_status_id(l) == License::APPROVED
          end
          next unless preround_license
          next if (player.licenses || []).any? { |l| l['team_id'].to_i == current_team.id }

          fresh_player = Player.lock.find(player.id)
          source = fresh_player.license_by_id(Player.license_entry_id(preround_license)) || preround_license
          # Verweis auf die ursprüngliche Lizenz der Hauptrunde: Rolle,
          # Antragszeitpunkt (License.application_time, api#1062), Abrechnung.
          fresh_player.licenses = (fresh_player.licenses || []) +
                                  [fresh_player.build_license_copy(source, current_team, current_user.id)]
          copied_count += 1 if fresh_player.save
        end
      end
    end

    render json: { copied: copied_count, unmapped:,
                   same_team: overview.count { |row| row[:form] == 'same_team' } }
  end

  # GET admin/leagues/:id/continuation_teams (api#1065)
  # Je Mannschaft der Fortführung: dieselbe Mannschaft, zugeordnet, ohne Zuordnung
  # (mit Vorschlag) oder Liga ohne Quellligen. Dazu die wählbaren Vorrundenteams.
  def continuation_teams
    league = find_league_or_not_found or return
    return unless authorize_league_update!(league)

    choices = league.all_preround_teams.sort_by { |t| [t.league_id, t.name.to_s] }.map do |t|
      { team_id: t.id, name: t.name, club_id: t.club_id, league_id: t.league_id }
    end
    render json: { continuation_type: league.continuation_type, preround_league_ids: league.preround_league_ids,
                   teams: league.continuation_team_overview, choices: }
  end

  # PUT admin/leagues/:id/continuation_teams (api#1065)
  # mappings: { "<team_id>" => <preround_team_id, null oder "new"> }. Nur eigene
  # Mannschaften dieser Liga, nur Teams aus den Quellligen. "new" kennzeichnet
  # eine neue Mannschaft ohne Vorrunde (#1079): Sie zeigt dann auf sich selbst.
  def update_continuation_teams
    league = find_league_or_not_found or return
    return unless authorize_league_update!(league)

    mappings = params.require(:mappings).to_unsafe_h
    own = Team.where(league_id: league.id).index_by(&:id)
    allowed = league.all_preround_teams.map(&:id).to_set
    errors = []

    ActiveRecord::Base.transaction do
      mappings.each do |team_id, preround_id|
        team = own[team_id.to_i]
        next errors << "Mannschaft #{team_id} gehört nicht mit ihrer Hauptliga zu dieser Liga" unless team

        next team.update!(preround_team_id: team.id) if preround_id.to_s == 'new'

        pre = preround_id.presence&.to_i
        next errors << "Mannschaft #{pre} ist kein Team einer Quellliga" if pre && !allowed.include?(pre)

        team.update!(preround_team_id: pre)
      end
      raise ActiveRecord::Rollback if errors.any?
    end

    return render json: { message: errors.join('; ') }, status: :unprocessable_entity if errors.any?

    render json: { teams: league.continuation_team_overview }
  end

  # Stammdaten-Spalten, die bei der Liga-Kopie (Saisonwechsel, #69) 1:1
  # übernommen werden. Bewusst NICHT kopiert:
  #   - season_id (wird auf die aktuelle Saison gesetzt)
  #   - deadline (+1 Jahr verschoben; minimum_age und female_overage_years
  #     werden dagegen 1:1 kopiert, weil ein Alter bzw. eine Toleranz in
  #     Jahren nicht altert)
  #   - league_id_preseason (zeigt auf die Quell-Liga selbst),
  #     league_id_preround / league_id_direct_encounters (zeigen auf Ligen der
  #     Quellsaison und müssen neu gesetzt werden)
  #   - point_corrections (Team-IDs der Quellsaison als Keys)
  #   - banner_link_url (das Banner-Attachment wird nicht mitkopiert)
  #   - legacy_league / legacy_ref / created_by / updated_by
  COPYABLE_LEAGUE_ATTRIBUTES = %w[
    game_operation_id name short_name league_category_id league_class_id
    league_system_id league_type league_modus table_modus has_preround
    preround_point_modus preround_transfer_scope preround_scorer_modus female enable_scorer field_size
    periods period_length overtime_length order_key before_deadline minimum_age
    female_overage_years direct_comparison required_documents age_group parental_consent_required
    game_duration_minutes referee_feedback_enabled final_standing_tiebreak license_fee_exempt
    league_group_id group_label continuation_type division_key
    age_limit_override age_limit_override_reason
  ].freeze

  # POST /admin/leagues/:id/copy
  # Kopiert eine Liga (Stammdaten, optional Teams) in die aktuelle Saison (#69).
  # Spieltage, Spiele und Ergebnisse werden bewusst nicht kopiert.
  def admin_copy
    return render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized unless current_user

    source = find_league_or_not_found or return

    # Berechtigung wie beim Anlegen einer Liga (admin_league_update,
    # create-Zweig), gespiegelt am Verband der Quell-Liga.
    unless source.game_operation&.user_permissions(current_user)&.include?(:create_league)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    # league_class_id kann in Altbeständen/Importen un-normalisierte Werte
    # tragen (z. B. "10"); auf die kanonischen Codes abbilden, bevor damit
    # geprüft und kopiert wird. Sonst bricht save! die Kopie mit
    # "League class is not included in the list" ab (#114) – und der
    # Buli-Berechtigungscheck würde einen Legacy-Wert wie "10" (=> 1fbl)
    # fälschlich durchlassen.
    normalized_class_id = League.normalize_class_id(source.league_class_id, source.name)

    if BUNDESLIGA_CLASSES.include?(normalized_class_id) && !buli_permitted?(current_user)
      return render json: { message: 'Keine Berechtigung für diese Ligaklasse' }, status: :forbidden
    end

    # Selektive Team-Übernahme: team_ids listet genau die zu kopierenden Teams
    # (leere Liste => nur die Liga, ohne Teams). Fehlt der Parameter ganz,
    # greift der ältere include_teams-Boolean (alle Teams / keine) als
    # Rückfallebene für Altclients.
    copy_team_ids =
      if params.key?(:team_ids)
        Array(params[:team_ids]).map(&:to_i).uniq
      elsif ActiveModel::Type::Boolean.new.cast(params[:include_teams])
        Team.where(league_id: source.id).pluck(:id)
      else
        []
      end

    attrs = source.attributes.slice(*COPYABLE_LEAGUE_ATTRIBUTES)
    attrs['season_id'] = Setting.current_season_id
    attrs['deadline'] = source.deadline&.advance(years: 1)
    attrs['league_id_preseason'] = source.id
    attrs['legacy_league'] = false
    attrs['league_class_id'] = normalized_class_id
    # Anzeige-Namen wie beim Anlegen aus dem aktuellen Setting einfrieren;
    # Fallback auf die in der Quell-Liga eingefrorenen Namen.
    if normalized_class_id.present?
      attrs['league_class_name'] = Setting.league_class(normalized_class_id).presence || source.league_class_name
    end
    if source.league_category_id.present?
      attrs['league_category_name'] = Setting.league_category(source.league_category_id).presence ||
                                      source.league_category_name
    end

    new_league = League.new(attrs)
    warnings = []
    drop_continuation_type_without_sources!(new_league, warnings)

    begin
      ActiveRecord::Base.transaction do
        new_league.save!

        if copy_team_ids.any?
          # Nur direkt zugeordnete Teams (league_id) der Quell-Liga –
          # Pokal-Zuordnungen über Team#cup_leagues zeigen auf Team-Datensätze
          # anderer Ligen und werden bewusst nicht mitkopiert. TM-Zuordnungen
          # (User#teams) bleiben unangetastet und müssen neu gesetzt werden.
          # Die league_id-Bedingung verhindert zugleich, dass fremde Team-IDs
          # über den Parameter eingeschleust werden.
          Team.where(id: copy_team_ids, league_id: source.id).find_each do |team|
            Team.create!(
              league_id:       new_league.id,
              club_id:         team.club_id,
              name:            team.name,
              short_name:      copyable_team_short_name(team, warnings),
              syndicate:       team.syndicate,
              syndicate_clubs: team.syndicate_clubs,
              contact_person:  team.contact_person,
              contact_email:   team.contact_email,
              approved:        false
            )
          end
        end
      end
    rescue ActiveRecord::RecordInvalid => e
      # message-Key, damit der Frontend-ErrorInterceptor den Text durchreicht
      return render json: { message: e.record.errors.full_messages.join(', ') }, status: :unprocessable_entity
    end

    render json: new_league.as_json.merge('warnings' => warnings), status: :created
  end

  # Kürzel einer zu kopierenden Mannschaft. Altbestände tragen Kürzel über der
  # Grenze von Team::SHORT_NAME_MAX (#427); übernommen hätte eine davon die
  # ganze Liga-Kopie zurückgerollt. Solche Kürzel bleiben leer und werden als
  # Hinweis gemeldet. Bewusst nicht abgeschnitten: Aus "BW96 III" würde sonst
  # "BW96 II", also scheinbar die zweite Mannschaft.
  # Die Quellligen (Vorrunden) einer Fortführung liegen in der Vorsaison und
  # werden nicht mitkopiert. Eine Art, die Quellligen verlangt, ließe das
  # Speichern der Kopie scheitern (api#1065). Sie bleibt leer und wird als
  # Hinweis gemeldet, bis die SBK die Vorrunden der neuen Saison einträgt.
  def drop_continuation_type_without_sources!(league, warnings)
    return unless LeagueContinuation::CONTINUATION_TYPES_WITH_SOURCES.include?(league.continuation_type)
    return if league.preround_league_ids.any?

    league.continuation_type = nil
    warnings << 'Die Art der Fortführung wurde nicht übernommen. Bitte nach dem Eintragen der Vorrunden ' \
                '(Quellligen) in der Ligamaske setzen.'
  end
  private :drop_continuation_type_without_sources!

  def copyable_team_short_name(team, warnings)
    return team.short_name if team.short_name.to_s.length <= Team::SHORT_NAME_MAX

    warnings << "Mannschaft „#{team.name}“: Das Kürzel „#{team.short_name}“ ist länger als " \
                "#{Team::SHORT_NAME_MAX} Zeichen und wurde nicht übernommen. Bitte neu eintragen."
    nil
  end
  private :copyable_team_short_name

  def user_leagues_license_list_index
    if current_user
      result = League.user_leagues_license_list(current_user)

      render json: result
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  # GET /leagues/1
  def show
    league = League.find(params[:id])

    respond_to do |format|
      format.json { render json: league.full_hash(true) }
      format.ics { render_ical(games_for_calendar(league)) }
    end
  end

  # GET /api/v2/calendar/leagues/1.ics — ohne API-Key, siehe
  # TeamsController#calendar. Zur Spieleauswahl siehe games_for_calendar.
  def calendar
    render_ical(games_for_calendar(League.find(params[:id])))
  end

  # Spiele einer Liga für den Kalender.
  #
  # Bewusst nicht League#games: Das ist der Spielplan-Pfad, der Logos und
  # Ausrichter mitlädt, die ein Kalender nicht braucht, und der die Liga selbst
  # nicht vorlädt. Die dortige Sortierung nach Spielnummer entfällt ebenfalls –
  # Kalender-Programme ordnen nach Datum.
  def games_for_calendar(league)
    Game.joins(:game_day).where(game_days: { league_id: league.id }).with_ical_associations
  end
  # Nicht öffentlich: eine public-Methode im Controller wäre eine Action.
  private :games_for_calendar

  # GET /leagues/1/schedule
  def schedule
    id = params[:id]

    # Der Cache bleibt global, die Verzögerung greift erst danach: Sie hängt am
    # Abrufenden, nicht am Spielplan (siehe delay_live_scores in
    # ApplicationController). Ein je Schlüssel getrennter Cache-Eintrag wäre
    # sonst nötig.
    schedule = Rails.cache.fetch("leagues/#{id}/schedule", expires_in: 5.minutes) do
      @league = League.find(id)
      @league.schedule
    end

    # 15s sind kurz genug, dass die 30s-Live-Polls der öffentlichen Ansichten
    # frisch bleiben. Bewusst private (kein public): delay_live_scores variiert
    # die Antwort je API-Key UND je Cookie-Session (eingeloggt = realtime) –
    # ein Shared Cache/CDN dürfte diese Varianten nicht mischen. Der Browser-
    # Cache pro Nutzer reicht für das Durchklick-Ziel völlig aus.
    expires_in 15.seconds
    render json: delay_live_scores(schedule)
  end

  # GET /leagues/1/game_days/15/schedule
  def game_day_schedule
    id = params[:id]
    # to_i, damit nur normalisierte Werte in den Cache-Key fließen (und der
    # Key exakt dem entspricht, den Game#flush_league_caches löscht).
    game_day_number = params[:game_day_number].to_i

    schedule = Rails.cache.fetch("leagues/#{id}/game_day_schedule/#{game_day_number}",
                                 expires_in: 5.minutes) do
      League.find(id).game_day_schedule(game_day_number)
    end

    # delay_live_scores wie bei schedule/current_schedule: ohne den Filter
    # umging dieser Endpunkt die Ergebnis-Verzögerung für Nicht-Realtime-Keys.
    # private wie dort (Variante hängt an Key UND Cookie-Session).
    expires_in 15.seconds
    render json: delay_live_scores(schedule)
  end

  # GET /leagues/1/game_days/current/schedule
  def current_schedule
    id = params[:id]

    current_schedule = Rails.cache.fetch("leagues/#{id}/current_schedule", expires_in: 5.minutes) do
      @league = League.find(id)
      @league.current_schedule
    end

    # private wie schedule (Variante hängt an API-Key UND Cookie-Session).
    expires_in 15.seconds
    render json: delay_live_scores(current_schedule)
  end

  # GET /leagues/1/scorer
  #
  # Ohne öffentliche Scorerliste (League#enable_scorer, in U13 und jünger per
  # Vorgabe aus) kommt eine leere Liste. Bisher blendete nur das Frontend die
  # Liste aus, der Endpunkt lieferte sie jedem API-Key vollständig mit Namen,
  # und Drittanbieter zeigten so die Jugend-Scorer, die der Verband nicht
  # veröffentlicht. 200 statt 403, damit bestehende Abnehmer nicht brechen.
  def scorer
    league = League.find(params[:id])

    scorer = if league.enable_scorer
               Rails.cache.fetch("leagues/#{league.id}/scorer", expires_in: 5.minutes) { league.scorer }
             else
               []
             end

    # Scorer/Tabellen zählen nur beendete Spiele – 30s Browser-Cache macht
    # das Durchklicken (Tabelle ↔ Scorer ↔ Spielplan) requestfrei.
    expires_in 30.seconds, public: true
    render json: scorer
  end

  # GET /leagues/1/shot_stats
  #
  # Zusatzpaket `league_shot_stats` (ApiKey::FEATURES), Aufbau an
  # LeagueShotStats. Nur beendete Spiele, deshalb ohne Verzögerung.
  #
  # `players` ist nach Toren sortiert, also eine Torjägerliste mit Namen. Ohne
  # öffentliche Scorerliste (wie #scorer) bleibt sie leer; nach dem Cache, damit
  # ein Umschalten sofort wirkt. Das Paket schützt hier nicht: Die anonyme
  # Website-Sitzung erhält jedes Zusatzpaket.
  def shot_stats
    league = League.find(params[:id])
    stats = LeagueShotStats.cached(league)
    stats = stats.merge(players: []) unless league.enable_scorer

    expires_in 30.seconds
    render json: stats
  end

  # GET /leagues/1/table
  def table
    id = params[:id]

    table = Rails.cache.fetch("leagues/#{id}/table", expires_in: 5.minutes) do
      League.find(id).table
    end

    expires_in 30.seconds, public: true
    render json: table
  end

  def grouped_table
    id = params[:id]

    grouped_table = Rails.cache.fetch("leagues/#{id}/grouped_table", expires_in: 5.minutes) do
      League.find(id).grouped_table
    end

    expires_in 30.seconds, public: true
    render json: grouped_table
  end

  # Endplatzierung eines Turniers aus den Platzierungsspielen (#998), siehe
  # LeagueFinalStanding. Gecacht und invalidiert wie grouped_table
  # (Game#flush_league_caches).
  def final_standing
    id = params[:id]

    standing = Rails.cache.fetch("leagues/#{id}/final_standing", expires_in: 5.minutes) do
      League.find(id).final_standing
    end

    expires_in 30.seconds, public: true
    render json: standing
  end

  def meta
    @league = League.find(params[:id])

    render json: @league.meta_item
  end

  def additional_references
    league = League.find(params[:id])
    return render json: { message: 'Keine Berechtigung' }, status: :forbidden unless admin_or_sbk_for_league?(league)

    teams = league.teams

    # Ansetzungsmodus der Liga: der Bundesspielbetrieb bleibt immer auf der
    # Personenebene, sonst entscheiden die gestaffelten LV-Schalter
    # (StateAssociation#referee_assignment_mode).
    #
    # „National" wird ausdrücklich über GameOperation#national bestimmt, nicht
    # über einen fehlenden Landesverband: die FD-GameOperation *hat* einen
    # StateAssociation-Datensatz (für das Verbandslogo), siehe die Begründung in
    # User#permission_hash. Ein `sa.nil?` griffe für FD also nie und die Zusage
    # „für den Bundesspielbetrieb ändert sich nichts" hinge in Wahrheit an den
    # Schaltern dieses Datensatzes.
    mode = league.referee_assignment_mode
    # Schlüssel bleibt, damit ein noch nicht ausgerolltes Frontend weiterarbeitet:
    # er sagt wie bisher, ob der Spiel-Editor die Markierung anbieten soll – und
    # das tut er nur auf der Personenebene.
    referee_assignment_enabled = mode == :person

    render json: {
      arenas: Arena.active.order(:city, :name).sort_by { |a| a.city.present? ? 0 : 1 }.map(&:full_hash),
      teams: league.teams.map(&:full_hash),
      # public_hash statt full_hash: Die Spielplanverwaltung braucht Name, Logo und
      # Spielbetrieb der Vereine, nicht deren contact_email.
      clubs: teams.map(&:all_clubs).flatten.uniq.map(&:public_hash),
      referee_assignment_enabled: referee_assignment_enabled,
      referee_assignment_mode: mode,
      # Vorbelegung der Markierung für neue Spiele im Editor. Der Server setzt
      # dieselbe Voreinstellung noch einmal für Wege, die das Feld gar nicht
      # mitschicken (Spielplan-Import).
      person_level_assignment_default: league.person_level_assignment_default?
    }
  end

  def penalties
    # merge statt `v['id'] = k`: v zeigt in die Konfiguration, die Setting.current
    # zurueckgibt, und die ist seit der Anfrage-Memoisierung fuer die ganze
    # Anfrage dieselbe Instanz. Eine Aenderung an Ort und Stelle wuerde den
    # Schluessel dort hineinschreiben und das Attribut als geaendert markieren.
    penalties = Setting.current.penalties.reject do |_k, v|
                  v['disabled'].present?
                end.map { |k, v| v.merge('id' => k) }
                   .sort_by { |i| i['order'] }

    render json: penalties
  end

  def penalty_codes
    # merge statt Aenderung an Ort und Stelle, siehe #penalties.
    penalty_codes = Setting.current.penalty_codes
                           .select { |_k, v| v['active'].present? }
                           .map { |k, v| v.merge('id' => k) }

    render json: penalty_codes
  end

  def admin_import_teams
    league = find_league_or_not_found or return
    unless league.user_permissions(current_user).include?(:update_league)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    source_league = League.find_by(id: params[:source_league_id])
    return render json: { message: 'Quell-Liga nicht gefunden' }, status: :not_found unless source_league

    # Grundcheck: nur Admin oder SBK darf Daten aus beliebigen Ligen lesen.
    # Eine feinere GO-Einschränkung entfällt bewusst, da das Feature explizit
    # das Importieren aus Ligen anderer LVs (z.B. für Playoffs) ermöglicht.
    ph = current_user.permission_hash
    unless ph[:admin].present? || ph[:sbk].present?
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    top_n = params[:top_n].to_i
    ranked_team_ids = source_league.table.map { |e| e[:team_id] }
    ranked_team_ids = ranked_team_ids.first(top_n) if top_n.positive?

    existing_club_ids = league.teams.pluck(:club_id).to_set
    source_teams = Team.where(id: ranked_team_ids).index_by(&:id)

    imported = 0
    skipped  = 0
    failed   = 0

    ranked_team_ids.each do |team_id|
      source_team = source_teams[team_id]
      next unless source_team

      if existing_club_ids.include?(source_team.club_id)
        skipped += 1
        next
      end

      new_team = Team.new(
        club_id:        source_team.club_id,
        league_id:      league.id,
        name:           source_team.name,
        short_name:     source_team.short_name,
        contact_person: source_team.contact_person.presence || '',
        contact_email:  source_team.contact_email.presence || '',
        approved:       false
      )

      if new_team.save
        imported += 1
        existing_club_ids.add(source_team.club_id)
      else
        failed += 1
      end
    end

    render json: { imported: imported, skipped: skipped, failed: failed }
  end

  # Bestehende Mannschaften einem Pokal-/Endrundenwettbewerb hinzufügen, ohne sie
  # zu kopieren: Die Liga wird in `teams.cup_leagues` eingetragen, die Hauptliga
  # der Mannschaft bleibt unberührt. Damit spielt dieselbe Mannschaft mit
  # demselben Kader und denselben Lizenzen in beiden Wettbewerben – eine Lizenz
  # hängt an der Mannschaft, nicht an der Liga.
  #
  # Abgrenzung zu admin_import_teams: Der Import legt neue Mannschaften nach
  # Tabellenplatz an (getrennter Kader). Hier melden sich Mannschaften einzeln
  # zum Pokal an, und ihr bestehender Kader soll gelten.
  #
  # Geprüft wird die ZIELliga, genau wie beim Import: Wer den Wettbewerb
  # verwalten darf, darf Mannschaften aufnehmen. Die Quell-Liga darf in einem
  # fremden Spielbetrieb liegen – das ist der Zweck der Funktion.
  def admin_add_existing_teams
    league = find_league_or_not_found or return
    return unless authorize_cup_entry!(league)

    team_ids = Array(params[:team_ids]).map(&:to_i).uniq.reject(&:zero?)
    return render json: { message: 'Keine Mannschaften angegeben' }, status: :unprocessable_entity if team_ids.empty?

    teams = authorized_cup_teams(team_ids) or return

    added = 0
    skipped = 0
    failed = 0

    teams.each do |team|
      # Hauptliga ist schon dieser Wettbewerb, oder der Eintrag steht bereits:
      # nichts zu tun. Ohne diese Prüfung stünde die Liga doppelt im Array.
      if team.league_id == league.id || team.cup_leagues.to_a.include?(league.id)
        skipped += 1
        next
      end

      if team.update(cup_leagues: team.cup_leagues.to_a + [league.id])
        added += 1
      else
        # Kommt vor: `teams.club_id`/`league_id` sind nullabel, die
        # belongs_to-Pflicht greift trotzdem, und verwaiste Mannschaften gibt es
        # in den Altdaten. Ohne die Zeile im Log bliebe nur ein `failed: 1` ohne
        # jeden Grund.
        failed += 1
        Rails.logger.error(
          "admin_add_existing_teams: Mannschaft #{team.id} nicht aufgenommen: #{team.errors.full_messages.join(', ')}"
        )
      end
    end

    render json: { added: added, skipped: skipped, failed: failed }
  end

  # Eine über cup_leagues aufgenommene Mannschaft wieder aus dem Wettbewerb
  # nehmen. Bewusst kein Löschen der Mannschaft: Ihre Hauptliga, ihr Kader und
  # ihre Lizenzen gehören einem anderen Wettbewerb und dürfen von hier aus nicht
  # verschwinden. Mannschaften, deren Hauptliga diese Liga ist, lehnt der
  # Endpoint deshalb ab – die gehören in die Mannschaftsverwaltung.
  def admin_remove_existing_team
    league = find_league_or_not_found or return
    return unless authorize_cup_entry!(league)

    teams = authorized_cup_teams([params[:team_id].to_i]) or return
    team = teams.first

    if team.league_id == league.id
      return render json: { message: 'Mannschaft gehört mit ihrer Hauptliga zu diesem Wettbewerb' },
                    status: :unprocessable_entity
    end

    unless team.cup_leagues.to_a.include?(league.id)
      return render json: { message: 'Mannschaft ist diesem Wettbewerb nicht zugeordnet' },
                    status: :unprocessable_entity
    end

    if team.update(cup_leagues: team.cup_leagues.to_a - [league.id])
      render json: { removed: true }
    else
      render json: team.errors, status: :unprocessable_entity
    end
  end

  # Liga-Logo, das Erkennungszeichen des Wettbewerbs. Getrennt vom Banner
  # nebenan, weil das eine Werbefläche mit Ziellink ist.
  #
  # `square: false` wie bei allen Logos oberhalb der Vereinsebene: Ligazeichen
  # sind in der Regel querformatige Wortmarken.
  def admin_upload_logo
    league = find_league_or_not_found or return
    unless league.user_permissions(current_user).include?(:update_league)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    return render json: { message: 'Keine Berechtigung für diese Ligaklasse' }, status: :forbidden unless buli_ok?(league)

    return render json: { message: 'Kein Bild angefügt' }, status: :unprocessable_entity if params[:logo].blank?

    if (error = logo_upload_error(params[:logo], square: false, max_size: LOGO_MAX_SIZE))
      return render json: { message: error }, status: :unprocessable_entity
    end

    begin
      league.logo.attach(params[:logo])
      invalidate_league_media_caches
      render json: league.resolved_logo
    rescue StandardError => e
      Rails.logger.error("Logo-Upload fehlgeschlagen (League #{league.id}): #{e.class}: #{e.message}")
      render json: { message: 'Logo konnte nicht gespeichert werden.' }, status: :internal_server_error
    end
  end

  # Nach dem Löschen greift wieder der Rückfall auf das Verbandslogo, die Liga
  # steht also nicht ohne Zeichen da.
  def admin_delete_logo
    league = find_league_or_not_found or return
    unless league.user_permissions(current_user).include?(:update_league)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    return render json: { message: 'Keine Berechtigung für diese Ligaklasse' }, status: :forbidden unless buli_ok?(league)

    begin
      league.logo.purge
      invalidate_league_media_caches
      render json: league.resolved_logo
    rescue StandardError => e
      Rails.logger.error("Logo-Löschen fehlgeschlagen (League #{league.id}): #{e.class}: #{e.message}")
      render json: { message: 'Logo konnte nicht gelöscht werden.' }, status: :internal_server_error
    end
  end

  # Bundesligen sind gesondert geschützt: Ihr Zeichen geht bundesweit auf
  # Sendung, also gilt hier dieselbe Hürde wie beim Ändern der Liga selbst
  # (admin_league_update). Ein auf seinen Spielbetrieb beschränkter SBK darf
  # eine Bundesliga nicht umbenennen; dann darf er auch ihr Logo nicht
  # austauschen.
  def buli_ok?(league)
    !BUNDESLIGA_CLASSES.include?(league.league_class_id) || buli_permitted?(current_user)
  end
  private :buli_ok?

  # Das Liga-Logo hängt in /api/v2/init: GameOperation#short_hash gibt bis zu
  # GameOperation::TOP_LEAGUES_COUNT Ligen als top_leagues aus, und dieser Eintrag steht eine halbe Stunde.
  # Ohne das Verwerfen bliebe ein frisch hochgeladenes Zeichen so lange
  # unsichtbar. Gleiches Muster wie beim Verbandslogo
  # (Admin::StateAssociationsController).
  def invalidate_league_media_caches
    Rails.cache.delete('settings/init')
  end
  private :invalidate_league_media_caches

  def admin_upload_banner
    league = find_league_or_not_found or return
    unless league.user_permissions(current_user).include?(:update_league)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    return render json: { message: 'Kein Bild angefügt' }, status: :unprocessable_entity unless params[:banner].present?

    if (error = logo_upload_error(params[:banner], square: false, max_size: BANNER_MAX_SIZE))
      return render json: { message: error }, status: :unprocessable_entity
    end

    begin
      league.banner.attach(params[:banner])
      render json: { banner_url: league.banner_url }
    rescue StandardError => e
      Rails.logger.error("Banner-Upload fehlgeschlagen (League #{league.id}): #{e.class}: #{e.message}")
      render json: { message: 'Banner konnte nicht gespeichert werden.' }, status: :internal_server_error
    end
  end

  def admin_delete_banner
    league = find_league_or_not_found or return
    unless league.user_permissions(current_user).include?(:update_league)
      return render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    begin
      league.banner.purge
      render json: { success: true }
    rescue StandardError => e
      Rails.logger.error("Banner-Löschen fehlgeschlagen (League #{league.id}): #{e.class}: #{e.message}")
      render json: { message: 'Banner konnte nicht gelöscht werden.' }, status: :internal_server_error
    end
  end

  def find_league_or_not_found
    League.find(params[:id])
  rescue ActiveRecord::RecordNotFound
    render json: { message: 'Liga nicht gefunden' }, status: :not_found
    nil
  end
  private :find_league_or_not_found

  # Rechte zum Bearbeiten der Liga (api#1065, Zuordnung der Fortführung). Rendert
  # die Absage selbst und gibt false zurück.
  def authorize_league_update!(league)
    unless current_user
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
      return false
    end
    return true if league.user_permissions(current_user).include?(:update_league)

    render json: { message: 'Keine Berechtigung!' }, status: :forbidden
    false
  end
  private :authorize_league_update!

  BUNDESLIGA_CLASSES = %w[1fbl 2fbl].freeze

  def buli_permitted?(user)
    ph = user.permission_hash
    ph[:admin]&.include?(0) || ph[:sbk]&.include?(0)
  end

  # Aufnahme in einen Wettbewerb bzw. Entfernen daraus: Rechte auf der ZIELliga,
  # plus der Grundcheck auf eine Admin-/SBK-Rolle wie bei admin_import_teams.
  # Rendert die Antwort selbst und gibt false zurück, damit der Aufrufer
  # abbrechen kann.
  #
  # Die Zielliga allein genügt nicht: Der Eintrag ändert den Datensatz der
  # Mannschaft, und der gehört einem anderen Verband. Ohne die zweite Hürde in
  # authorized_cup_teams könnte eine LV-SBK eine fremde Mannschaft in ihre eigene
  # Liga ziehen und damit deren Kader, Lizenzen und Kontaktdaten lesen sowie über
  # Team#season_leagues die Zustimmungspflicht und die Kostenträgerschaft für
  # Expresslizenzen an sich ziehen.
  def authorize_cup_entry!(league)
    unless league.user_permissions(current_user).include?(:update_league)
      render json: { message: 'Keine Berechtigung' }, status: :forbidden
      return false
    end

    ph = current_user.permission_hash
    unless ph[:admin].present? || ph[:sbk].present?
      render json: { message: 'Keine Berechtigung' }, status: :forbidden
      return false
    end

    true
  end
  private :authorize_cup_entry!

  # Die Mannschaften zu den eingereichten IDs – aber nur, wenn der Aufrufer jede
  # einzelne auch bearbeiten darf (:update_team, also Admin/SBK ihres eigenen
  # Spielbetriebs oder bundesweit). Sonst 403 mit den beanstandeten IDs, statt
  # den Rest still durchzulassen: Ein bundesweiter Wettbewerb bekommt seine
  # Mannschaften bewusst, eine Teilmenge wäre hier ein halb ausgeführter Auftrag.
  #
  # Gibt nil zurück, wenn die Antwort schon gerendert wurde.
  def authorized_cup_teams(team_ids)
    teams = Team.where(id: team_ids).to_a
    missing = team_ids - teams.map(&:id)
    if missing.any?
      render json: { message: "Mannschaft nicht gefunden: #{missing.join(', ')}" }, status: :not_found
      return nil
    end

    forbidden = teams.reject { |t| t.user_permissions(current_user).include?(:update_team) }
    if forbidden.any?
      render json: { message: "Keine Berechtigung für Mannschaft: #{forbidden.map(&:id).join(', ')}" },
             status: :forbidden
      return nil
    end

    teams
  end
  private :authorized_cup_teams

  # Admin/SBK des Spielbetriebs der Liga (0 = global) – Scope für die reinen
  # Verwaltungs-Reads (Team-Index, Spielplan-Verwaltung).

  def admin_or_sbk_for_league?(league)
    ph = current_user.permission_hash
    go_id = league.game_operation_id.to_i
    ph[:admin].to_a.intersect?([0, go_id]) || ph[:sbk].to_a.intersect?([0, go_id])
  end

  def track_public_view
    fingerprint = [request.remote_ip, params[:controller], params[:action], params[:id]].compact.join('|')
    cache_key = "analytics:view:#{Digest::SHA256.hexdigest(fingerprint)}"
    # unless_exist macht read+write atomar: nur der erste parallele Request gewinnt das Write
    # und darf inkrementieren; alle anderen sehen das Cache-Eintragsergebnis und brechen ab.
    return unless Rails.cache.write(cache_key, true, expires_in: 30.minutes, unless_exist: true)

    DailyMetric.increment!('public_views')
  end

  def league_params
    params.require(:league).permit(:before_deadline, :deadline, :minimum_age, :female_overage_years, :female, :age_group,
                                   :age_limit_override, :age_limit_override_reason, :game_operation_id,
                                   :league_category_id, :league_class_id, :league_system_id, :name, :order_key,
                                   :short_name, :enable_scorer, :field_size, :league_modus, :league_id_preseason,
                                   :league_id_preround, :has_preround, :preround_point_modus, :preround_transfer_scope,
                                   :preround_scorer_modus, :league_id_direct_encounters,
                                   :table_modus, :direct_comparison, :periods, :period_length, :overtime_length,
                                   :game_duration_minutes, :final_standing_tiebreak,
                                   :banner_link_url, :parental_consent_required,
                                   :referee_feedback_enabled, :stream_playlist, :license_fee_exempt,
                                   :league_group_id, :group_label, :continuation_type, :division_key,
                                   required_documents: [], league_ids_preround: [], gf_6_8_league_ids: [])
  end

  # „Lizenzen kostenfrei“ (#1005) setzen nur bundesweite Admins. Von allen
  # anderen wird der Wert still verworfen, nicht abgewiesen: Das Formular
  # schickt die ganze Liga, und ein SBK soll dabei nicht scheitern, nur das eine
  # Feld nicht ändern können. Sehen kann er es ohnehin nicht (League#
  # serializable_hash, League.admin_user_leagues).
  def drop_license_fee_exempt_unless_permitted!(league_params, game_operation_id)
    league_params.delete(:license_fee_exempt) unless League.license_fee_exempt_editor?(current_user)
    # Die Liga-Kennung pflegen Admin und die SBK des Spielbetriebs der Liga
    # (api#891 Abschnitt 6).
    league_params.delete(:division_key) unless League.division_key_editor?(current_user, game_operation_id)
  end

  # Alle Spiele der Liga als flache Zeilen in der Spaltenfolge von
  # SCHEDULE_COLUMNS + SCHEDULE_EXPORT_COLUMNS.
  #
  # Sortiert wie #admin_game_schedule, beide über #game_day_sort_key.
  def schedule_export_rows(league)
    game_days = league.game_days.includes(:arena, :club, games: %i[home_team guest_team]).to_a

    ordered = game_days.sort_by do |game_day|
      game_day_sort_key(game_day.id, game_day.number, game_day.date, game_day.games.map(&:game_number))
    end

    # Die Gruppierung fasst im Import die Spiele eines Spieltags zusammen. Nach
    # außen ist sie eine laufende Nummer und nicht die GameDay-ID: Die ID sagt
    # nichts über die Reihenfolge und wäre in einer Spalte, die im Import nur
    # als Schlüssel dient, eine irreführende Einladung.
    ordered.each_with_index.flat_map do |game_day, index|
      schedule_export_games(game_day).map { |game| schedule_export_row(game_day, game, index + 1) }
    end
  end
  private :schedule_export_rows

  # Reihenfolge der Spieltage in der Spielplanverwaltung und im Export:
  # Spieltagsnummer, Datum, kleinste Spielnummer. Bis #658 las die Verwaltung
  # den dritten Schlüssel als `:number`, Game#meta_hash legt ihn aber als
  # `:game_number` ab; er war dort immer nil und zwei Spieltage mit gleicher
  # Nummer und gleichem Datum standen in beliebiger Reihenfolge.
  #
  # Sortiert wird über das GEPARSTE Datum, nicht über den Rohtext. `game_days.date`
  # ist eine Textspalte, deren ISO-Prüfung nur bei Änderungen greift (siehe
  # GameDay), im Altbestand stehen dort auch Werte wie „11.08.2026". Als Text
  # sortierte ein solcher Spieltag vor jedem ISO-Datum.
  #
  # Spiele ohne Nummer zählen für den dritten Schlüssel nicht mit: `''.to_i` ist
  # 0 und zog einen Spieltag sonst vor alle anderen. Ein Spieltag ganz ohne
  # Spielnummer steht deshalb hinter denen mit Nummer, wie NULLS LAST.
  #
  # Die ID entscheidet zuletzt, damit auch zwei Spieltage ohne nummerierte
  # Spiele bei gleicher Nummer und gleichem Datum stabil stehen statt in der
  # Reihenfolge, die Postgres gerade liefert.
  def game_day_sort_key(id, number, date, game_numbers)
    lowest = game_numbers.filter_map { |game_number| game_number.presence&.to_i }.min
    [number.to_i, game_day_sort_date(date), lowest || Float::INFINITY, id]
  end
  private :game_day_sort_key

  # Spiele eines Spieltags numerisch nach Spielnummer, Spiele ohne Nummer ans
  # Ende – dieselbe Reihenfolge wie GameDay#full_hash, aber in Ruby, weil die
  # Spiele über den Preload oben bereits geladen sind.
  def schedule_export_games(game_day)
    game_day.games.sort_by { |game| [game.game_number.present? ? 0 : 1, game.game_number.to_i] }
  end
  private :schedule_export_games

  def schedule_export_row(game_day, game, grouping)
    [
      game_day.number,
      game.game_number,
      grouping,
      schedule_export_date(game_day.date),
      game.start_time,
      game_day.arena_id,
      game_day.club_id,
      game.home_team_id,
      game.guest_team_id,
      # Rohwert, nicht public_nominated_referee_string: Dessen Hinweis
      # „Ansetzung durch Ansetzer*in" ist ein Text für die Spielplanseite und
      # kein angesetztes Gespann. In einer Datei, die andere Systeme auswerten,
      # wäre er ein Name, den es nicht gibt.
      game.nominated_referee_string,
      game.series_title,
      game.series_number,
      game.home_team&.name,
      game.guest_team&.name,
      game_day.arena&.schedule_item,
      game_day.club&.name,
      game.id
    ]
  end
  private :schedule_export_row

  # `game_days.date` ist eine Textspalte. Für die Tabellenkalkulation wird
  # daraus ein echtes Datum (sortier- und rechenbar), für die CSV weiter unten
  # wieder ISO-Text. Altbestand, der sich nicht parsen lässt, geht unverändert
  # raus: eine unlesbare Zelle ist besser als eine fehlende Zeile.
  def schedule_export_date(raw)
    return nil if raw.blank?

    Date.parse(raw.to_s)
  # ArgumentError statt Date::Error: Date.parse weist Eingaben über 128 Zeichen
  # mit einem schlichten ArgumentError ab (Date::Error ist dessen Unterklasse),
  # und über #game_day_sort_key träfe das auch die Spielplanverwaltung.
  rescue ArgumentError
    raw.to_s
  end
  private :schedule_export_date

  # Sortierschlüssel zum Datum: immer ein String, damit sich geparste und
  # unparsbare Werte überhaupt vergleichen lassen. Ein lesbares Datum wird nach
  # ISO normalisiert und sortiert damit chronologisch; was sich nicht parsen
  # lässt, behält seinen Rohtext und landet nach seiner Schreibweise – falsch
  # sortieren kann nur noch, was ohnehin keine erkennbare Datumsangabe ist.
  def game_day_sort_date(raw)
    value = schedule_export_date(raw)

    value.is_a?(Date) ? value.iso8601 : value.to_s
  end
  private :game_day_sort_date

  def schedule_export_csv(columns, rows)
    CSV.generate do |csv|
      csv << columns
      # ISO 8601 statt der deutschen Schreibweise: Die CSV ist der maschinelle
      # Weg, und 03.04. ist ohne Absprache nicht von 04.03. zu unterscheiden.
      rows.each do |row|
        csv << row.map do |value|
          value.is_a?(Date) ? value.iso8601 : schedule_export_csv_cell(value)
        end
      end
    end
  end
  private :schedule_export_csv

  # Entschärft Zellen, die eine Tabellenkalkulation als Formel läse. Betroffen
  # sind die Freitextfelder (Serien-Titel, Schiedsrichter, Team-, Hallen- und
  # Vereinsnamen); Zahlen und Datumsangaben kommen hier als Integer bzw. Date an
  # und bleiben unberührt, ein negativer Wert wird also nicht verstümmelt.
  #
  # caxlsx macht dasselbe für die xlsx-Fassung von sich aus (escape_formulas
  # steht dort per Default an). Ohne diese Stelle verhielten sich die beiden
  # Formate desselben Endpunkts unterschiedlich – und die CSV ist die Fassung,
  # die laut Changelog an Vereinsseiten weitergereicht wird.
  def schedule_export_csv_cell(value)
    return value unless value.is_a?(String) && value.match?(/\A[=+\-@\t\r]/)

    "'#{value}"
  end
  private :schedule_export_csv_cell

  def schedule_export_filename(league, extension)
    name = league.name.to_s.parameterize.presence || 'liga'

    "spielplan-#{name}-#{league.id}.#{extension}"
  end
  private :schedule_export_filename

  # True, wenn in der Liga schon ein Spiel begonnen/gespielt wurde – dann ist
  # ein (überschreibender) Spielplan-Import nicht mehr erlaubt.
  def league_schedule_started?(league)
    Game.where(game_day_id: league.game_days.select(:id)).played_or_started.exists?
  end
  private :league_schedule_started?

  # Freitext-Zelle des Spielplan-Imports (Serien-Titel, Nummer der Serie).
  # Creek liefert Zahlen als Float, aus einer "1" in der Nummern-Spalte würde
  # per to_s sonst "1.0". Leere Zellen bleiben nil statt Leerstring, damit
  # nicht befüllte optionale Spalten in schedule.json weiterhin als null
  # erscheinen und nicht mit gepflegten Werten verwechselt werden.
  def import_cell_string(value)
    return nil if value.blank?

    text = if value.is_a?(Numeric) && value.to_i == value
             value.to_i.to_s
           else
             value.to_s
           end

    text.strip.presence
  end
  private :import_cell_string

  # Löscht den bestehenden (noch ungespielten) Spielplan einer Liga: erst Spiele
  # einzeln (damit dependent: :destroy für Ansetzung/Bericht/Scan/Feedback/
  # Verfahrensvorschlag greift und die Liga-Caches per after_commit invalidiert
  # werden), dann die Spieltage inkl. deren Bestätigungen/Sekretär-Links.
  def delete_existing_schedule!(league)
    game_day_ids = league.game_days.ids
    Game.where(game_day_id: game_day_ids).find_each(&:destroy!)
    GameDay.where(id: game_day_ids).find_each(&:destroy!)
  end
  private :delete_existing_schedule!

  # Ersetzt den Spielplan: löscht den bestehenden und legt die geparsten
  # Spieltage/Spiele neu an. create! (bang), damit ein Fehlschlag über die
  # umgebende Transaktion zurückrollt. Erwartet die vom Parser aufgebauten
  # game_days-/games-Hashes; hinterlegt je Spieltag den erzeugten Record.
  def rebuild_schedule!(league, game_days, games)
    # Die Phase je Spieltagsnummer (#1007) kennt die Importvorlage nicht. Sie
    # überlebt den Neuaufbau, sonst wäre sie nach jedem Import neu zu setzen.
    stages = league.game_day_stages
    delete_existing_schedule!(league)

    game_days.each { |k, v| game_days[k][:gd] = GameDay.create!(v.merge(stage: stages[v[:number].to_i])) }

    # Verbandsoption „Standardmäßig durch Ansetzer*in" gilt auch für importierte
    # Spielpläne – einmal pro Import ermittelt, nicht je Spiel.
    person_level = Game.person_level_assignment_default_for?(league)

    games.each do |k, v|
      gd_id = game_days[k][:gd].id
      v.each do |game_hash|
        Game.create!(game_hash.merge(game_day_id: gd_id, started: false, ended: false, game_ended: false,
                                     person_level_assignment: person_level))
      end
    end
  end
  private :rebuild_schedule!

  # Grund, warum die Liga NICHT gelöscht werden darf – oder nil, wenn sie frei
  # ist. Geprüft wird alles, was echte Historie darstellt; ein reiner
  # (ungespielter) Spielplan und leere Teams sind dagegen kein Hindernis, die
  # räumt admin_league_delete mit ab.
  def league_delete_blocker(league)
    team_ids = Team.where(league_id: league.id).ids

    reason = if league_schedule_started?(league)
               'Es wurden bereits Spiele begonnen oder ausgetragen.'
             elsif Team.where("#{league.id} = ANY (cup_leagues)").where.not(league_id: league.id).exists?
               'Sie ist noch als zusätzliche Liga bei Teams anderer Ligen hinterlegt.'
             elsif games_outside_league?(league, team_ids)
               'Teams dieser Liga haben noch Spiele in anderen Ligen (z.B. als Pokalteam).'
             elsif Player.find_by_team_ids(team_ids).values.any?(&:present?)
               'Den Teams sind noch Spieler bzw. Lizenzen zugeordnet.'
             elsif PlayerSuspension.where(team_id: team_ids).exists?
               'Es existieren noch Sperren für Teams dieser Liga.'
             elsif RefereeFeedback.where(team_id: team_ids).exists?
               'Es existiert noch Schiedsrichter-Feedback für Teams dieser Liga.'
             elsif LeagueQualification.where(target_league_id: league.id).exists?
               'Andere Ligen qualifizieren noch in diese Liga.'
             elsif other_leagues_referencing?(league)
               'Andere Ligen verweisen noch auf diese Liga (Vorsaison, Vorrunde oder Direktvergleich).'
             end

    "Liga kann nicht gelöscht werden: #{reason}" if reason
  end
  private :league_delete_blocker

  # Spiele der Liga-Teams, die NICHT an einem Spieltag dieser Liga hängen (etwa
  # weil das Team über cup_leagues auch in einer Pokalliga spielt). Die würden
  # beim Mit-Löschen der Teams zu Spielen ohne Mannschaft verwaisen.
  def games_outside_league?(league, team_ids)
    return false if team_ids.empty?

    Game.where(home_team_id: team_ids)
        .or(Game.where(guest_team_id: team_ids))
        .where.not(game_day_id: league.game_days.select(:id))
        .exists?
  end
  private :games_outside_league?

  # Verweise anderer Ligen auf diese – die Spalten haben keinen FK, ein Löschen
  # würde also stillschweigend ins Leere zeigende Tabellen/Auswertungen erzeugen.
  def other_leagues_referencing?(league)
    League.where(
      'league_id_preseason = :id OR league_id_preround = :id OR league_id_direct_encounters = :id ' \
      'OR :id = ANY(league_ids_preround)',
      id: league.id
    ).exists?
  end
  private :other_leagues_referencing?
end
