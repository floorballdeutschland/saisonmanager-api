module Admin
  class RefereesController < ApplicationController
    include RefereeScoping

    before_action :authorize_referee_access!

    MAX_CSV_BYTES = 5 * 1024 * 1024
    # application/octet-stream ist dabei, weil Browser das für eine .csv real so
    # schicken (Drag-and-drop, Windows ohne registrierte Zuordnung). Ohne den
    # Eintrag wird eine einwandfreie Datei mit „Unzulässiger Datei-Typ" abgewiesen,
    # was wie ein kaputter Export aussieht. Der Inhalt wird ohnehin geparst.
    ALLOWED_CSV_CONTENT_TYPES = %w[text/csv text/plain application/vnd.ms-excel application/csv
                                   text/comma-separated-values application/octet-stream].freeze
    before_action :set_referee,
                  only: %i[show update destroy games club_stats partners merge create_user destroy_user feedbacks
                           courses]

    # Tranchengröße der Massenanlage. Bewusst klein: Der Aufruf legt höchstens so
    # viele Konten an und meldet zurück, wie viele offen bleiben — ein zweiter
    # Klick nimmt die nächste Tranche. Damit gehen je Aufruf höchstens 100
    # Willkommensmails raus (nicht insgesamt: zwei Klicks sind 200), und ein
    # Fehlgriff trifft nicht den ganzen Bestand.
    MAX_BULK_USER_CREATIONS = 100

    # Sortierbare Spalten der Verwaltungsliste. Die Schlüssel sind die Namen der
    # Spalten in der Oberfläche, nicht die der Datenbank, und zerfallen in drei
    # Klassen: eigene Spalte (`lizenznummer`, `lizenzstufe`, `gueltigkeit`),
    # über einen Join (`name` als nachname/vorname, `verein`, `landesverband`)
    # und berechnet (siehe COMPUTED_SORTS).
    #
    # Gegenstück im Frontend ist der Typ `RefereeSortColumn`
    # (src/app/_models/referee.interface.ts). Die beiden Listen müssen
    # übereinstimmen; ein hier fehlender Schlüssel antwortet mit 422.
    SORT_COLUMNS = %w[name lizenznummer lizenzstufe qualifikationen landesverband gueltigkeit verein
                      spiele].freeze
    SORT_DIRECTIONS = %w[asc desc].freeze
    # Berechnete Spalten: Die Einsatzzahl der Saison zählt season_game_counts je
    # Anfrage aus den Spielberichten, die Qualifikationen sind eine Liste je
    # Schiedsrichter. Beide werden nach dem Laden in Ruby sortiert, auf der nach
    # Namen geordneten Liste.
    COMPUTED_SORTS = %w[qualifikationen spiele].freeze

    # GET /api/v2/admin/referees
    def index
      unless valid_status_filter?
        return render json: { errors: ["Unbekannter Status-Filter: #{params[:status]}"] },
                      status: :unprocessable_entity
      end
      if (sort_errors = sort_param_errors).any?
        return render json: { errors: sort_errors }, status: :unprocessable_entity
      end

      referees = Referee.includes(club: :state_association,
                                  referee_qualifications: :referee_qualification_type,
                                  referee_taggings: :referee_tag)
      # Das Konto-Badge braucht die Verknüpfung je Zeile; ohne includes wäre das
      # eine Query pro Schiedsrichter. Nur laden, wenn es auch ausgeliefert wird.
      referees = referees.includes(:user) if can_view_contact_data?

      referees = scope_to_permitted_referees(referees)

      referees = referees.search(params[:q]) if params[:q].present?
      referees = referees.by_landesverband(params[:landesverband]) if params[:landesverband].present?
      referees = referees.by_lizenzstufe(params[:lizenzstufe]) if params[:lizenzstufe].present?
      referees = apply_license_status_filter(referees)
      if params[:tag_id].present?
        referees = referees.where(id: RefereeTagging.where(referee_tag_id: params[:tag_id]).select(:referee_id))
      end

      sort_col = params[:sort].to_s.presence || 'name'
      sort_dir = params[:sort_dir] == 'desc' ? 'DESC' : 'ASC'
      referees = order_referees(referees, sort_col, sort_dir)

      referees = referees.to_a
      counts = season_game_counts(referees)
      referees = sort_computed(referees, sort_col, sort_dir, counts) if COMPUTED_SORTS.include?(sort_col)
      contact = can_view_contact_data?
      render json: referees.map { |r| referee_json(r, season_game_count: counts[r.lizenznummer].to_i, contact:) }
    end

    # GET /api/v2/admin/referees/:id
    def show
      return forbidden_response unless can_access_referee?(@referee)

      # Wer nur über den VM-Zweig hereinkommt, bekommt die Listenfelder ohne
      # `full`: Geburtsdatum, Anschrift, E-Mail und Benutzername braucht ein
      # Verein nicht. Seine Sicht ist vm/referees/:id.
      full = can_access_referee?(@referee, include_vm: false)
      data = referee_json(@referee, full:, contact: can_view_contact_data?)
      data[:season_game_stats] = RefereeSeasonGameStats.for(@referee)
      render json: data
    end

    # GET /api/v2/admin/referees/:id/feedbacks
    # Schiri-Feedback der Vereine zu diesem Schiedsrichter. Nur für Admin,
    # FD-RSK (global) und FD-Ansetzer (global) sichtbar.
    def feedbacks
      return forbidden_response unless can_view_feedback?

      feedbacks = RefereeFeedback
                  .for_referee(@referee.id)
                  .includes(:team, game: { game_day: :league })
                  .order(created_at: :desc)

      visible = feedbacks.select(&:visible?)
      render json: {
        summary: {
          count: visible.size,
          avg_line_rating: average_rating(visible, :line_rating),
          avg_communication_rating: average_rating(visible, :communication_rating)
        },
        feedbacks: feedbacks.map { |f| feedback_json(f) }
      }
    end

    # POST /api/v2/admin/referees
    def create
      return forbidden_response unless can_create_referee?

      referee = Referee.new(safe_referee_params)
      referee.game_operation_id = assigned_game_operation_id if restricted_user? && referee.game_operation_id.blank?

      qualifications, qualification_errors = read_qualifications
      return render json: { errors: qualification_errors }, status: :unprocessable_entity if qualification_errors.any?

      if referee.save
        # Beim Anlegen geht bewusst keine Mail raus – weder zur Lizenz noch zu
        # den Qualifikationen. Der Datensatz entsteht hier gerade erst; erfahren
        # soll der Schiri von ihm über die Willkommensmail seines Kontos, nicht
        # über eine „aktualisiert"-Mail zu Daten, die er noch nie gesehen hat.
        sync_qualifications(referee, qualifications) if qualifications
        sync_tags(referee) if can_manage_tags?
        render json: referee_json(referee.reload, full: true, contact: can_view_contact_data?),
               status: :created
      else
        render json: { errors: referee.errors.full_messages }, status: :unprocessable_entity
      end
    end

    # PUT /api/v2/admin/referees/:id
    def update
      return forbidden_response unless can_access_referee?(@referee, include_vm: false)

      @referee.assign_attributes(safe_referee_params)
      license_fields_changed = (@referee.changed & %w[lizenznummer gueltigkeit lizenzstufe]).any?
      # Vor dem Speichern lesen: Wer bis jetzt keine Stufe trug, bekommt seine
      # Lizenz erteilt und nicht aktualisiert.
      first_license = @referee.lizenzstufe_was.blank?

      # Ebenfalls vor dem Speichern: Eine unbrauchbare Qualifikationszeile darf
      # den Vorgang nicht halb durchlaufen lassen (api#515).
      qualifications, qualification_errors = read_qualifications
      return render json: { errors: qualification_errors }, status: :unprocessable_entity if qualification_errors.any?

      if @referee.save
        qualification_changes = qualifications ? sync_qualifications(@referee, qualifications) : []
        sync_tags(@referee) if can_manage_tags?
        # Zwei getrennte Mails, wenn Lizenz und Qualifikation im selben Speichern
        # geändert wurden: Es sind zwei pflegbare Vorlagen mit je eigenem Betreff.
        license_mail = if license_fields_changed
                         RefereeNotification.license_update(@referee, first_license: first_license)
                       else
                         RefereeNotification::NOTHING
                       end
        qualification_mail = RefereeNotification.qualification_update(@referee, qualification_changes)

        # Ausgang mitgeben wie bei der Kontenanlage (siehe create_user): Ein
        # Fehlschlag beim Versand wirft den Vorgang bewusst nicht um, ohne diese
        # Angabe hielte die Verwaltung den Schiedsrichter aber für unterrichtet.
        render json: referee_json(@referee.reload, full: true, contact: can_view_contact_data?)
                     .merge(license_mail: license_mail, qualification_mail: qualification_mail)
      else
        render json: { errors: @referee.errors.full_messages }, status: :unprocessable_entity
      end
    end

    # DELETE /api/v2/admin/referees/:id
    def destroy
      return forbidden_response unless can_edit_full?

      blocker = deletion_blocker(@referee)
      return render json: { error: blocker }, status: :unprocessable_entity if blocker

      ActiveRecord::Base.transaction do
        # Benutzerkonten löschen ist Admin-only (wie users#destroy/destroy_user).
        # Ein FD-RSK löscht nur den Schiri-Datensatz; ein verknüpftes Konto wird
        # entkoppelt (users.referee_id ist FK-geschützt) und bleibt bestehen.
        user = @referee.user
        if user && user.id != current_user.id && current_user.permission_hash[:admin].present?
          user.destroy!
        elsif user
          user.update_column(:referee_id, nil)
        end
        @referee.destroy!
      end

      head :no_content
    rescue ActiveRecord::InvalidForeignKey => e
      # Auffangnetz für alles, was deletion_blocker nicht kennt – etwa
      # Fremdschlüssel am Benutzerkonto (Kursimporte, Schiri-Berichte). Ohne
      # dieses rescue wurde daraus eine 500, und die Maske zeigte nur
      # „Fehler beim Löschen.".
      Rails.logger.info("Referee##{@referee.id} destroy blocked by FK: #{e.message}")
      render json: { error: 'Schiedsrichter kann nicht gelöscht werden: Es existieren noch verknüpfte ' \
                            'Einträge (z.B. am Benutzerkonto).' },
             status: :unprocessable_entity
    end

    # POST /api/v2/admin/referees/:id/merge
    def merge
      return forbidden_response unless can_access_referee?(@referee, include_vm: false)

      secondary = Referee.find_by(id: params[:secondary_id])
      return render json: { message: 'Secondary-Schiedsrichter nicht gefunden.' }, status: :not_found unless secondary
      return forbidden_response unless can_access_referee?(secondary, include_vm: false)

      # Die Maske waehlt nur das Paar. Wer Master wird, entscheidet die kleinste
      # Nummer (Referee.merge_roles), deshalb meldet die Antwort den Master zurueck.
      master, secondary = Referee.merge_roles(@referee, secondary)
      secondary.merge_into!(master, current_user.id)
      render json: { message: 'Schiedsrichter erfolgreich zusammengeführt.', master_id: master.id,
                     master_lizenznummer_display: master.reload.lizenznummer_display }
    rescue ArgumentError => e
      render json: { message: e.message }, status: :unprocessable_entity
    end

    # GET /api/v2/admin/referees/:id/games
    def games
      return forbidden_response unless can_access_referee?(@referee)

      season_id = params[:season_id]
      games = @referee.games(season_id: season_id)
                      .includes(:home_team, :guest_team, game_day: :league)
                      .joins(:game_day)
                      .order('game_days.date DESC')

      render json: games.map { |g| game_summary(g) }
    end

    # GET /api/v2/admin/referees/:id/courses
    # Kurshistorie aus dem CSV-Kursimport. Nur eingereichte Zeilen: Vor dem
    # Einreichen ist die Zuordnung zum Schiri ein Vorschlag des Imports, eine
    # vom Importeur verworfene Zeile war womoeglich gar nicht diese Person.
    # Wartende und vom LV abgelehnte Zeilen bleiben mit ihrem Status drin.
    # include_vm: false wie bei partners -- Testpunkte und Ablehnungsgruende
    # sind keine Sicht auf den eigenen Verein.
    def courses
      return forbidden_response unless can_access_referee?(@referee, include_vm: false)

      results = RefereeCourseResult
                .in_history
                .includes(:referee_course)
                .where(referee_id: @referee.id)
                .order(kursstichtag: :desc, created_at: :desc)

      render json: results.map(&:history_hash)
    end

    # GET /api/v2/admin/referees/:id/partners
    # Gespann-Historie: mit wem dieser Schiri tatsächlich im Einsatz war.
    # include_vm: false, weil das anders als games/club_stats keine Sicht auf
    # den eigenen Verein ist, sondern eine Bestandsauswertung, die bewusst auch
    # Partner aus anderen Verbänden zeigt. Sie bleibt RSK/Ansetzern vorbehalten.
    def partners
      return forbidden_response unless can_access_referee?(@referee, include_vm: false)

      render json: @referee.partner_history
    end

    # GET /api/v2/admin/referees/:id/club_stats
    def club_stats
      return forbidden_response unless can_access_referee?(@referee)

      season_id = params[:season_id]

      games = @referee.games(season_id: season_id)
                      .includes(
                        game_day: :league,
                        home_team: :club,
                        guest_team: :club
                      )

      counts = Hash.new(0)
      club_names = {}

      games.each do |game|
        s = game.game_day.league&.season_id
        [game.home_team&.club, game.guest_team&.club].compact.each do |club|
          key = [club.id, s]
          counts[key] += 1
          club_names[club.id] = club.name
        end
      end

      result = counts.map do |(club_id, s), count|
        { club_id:, club_name: club_names[club_id], season_id: s, game_count: count }
      end

      result.sort_by! { |r| [-r[:game_count], r[:club_name].to_s] }

      render json: result
    end

    # GET /api/v2/admin/referees/next_lizenznummer
    def next_lizenznummer
      return forbidden_response unless can_create_referee?

      # Ueber ALLE Schiedsrichter, siehe RefereeCourseResultApplier: Eine
      # Nummer, die ein Gast belegt, waere sonst als naechste frei -- und
      # scheiterte beim Speichern an der Eindeutigkeit.
      max = Referee.maximum(:lizenznummer) || 0
      render json: { next_lizenznummer: max + 1 }
    end

    # GET /api/v2/admin/referees/incorrect_assignments
    # POST /api/v2/admin/referees/:id/create_user
    # Legt ein Schiedsrichter-Benutzerkonto an und verknüpft es mit dem Referee.
    def create_user
      return forbidden_response unless can_create_referee_login?
      return forbidden_response unless can_access_referee?(@referee)

      # Die fachlichen Vorbedingungen (Konto vorhanden, E-Mail fehlt) und der
      # Aufbau des Kontos liegen im Service, damit Einzel- und Massenanlage nicht
      # auseinanderlaufen. Das Admin-UI blockt die fehlende E-Mail zusätzlich
      # clientseitig.
      result = RefereeAccountCreator.new(@referee).call
      unless result.success?
        return render json: { error: result.error }, status: :unprocessable_entity
      end

      render json: referee_json(@referee.reload, full: true, contact: can_view_contact_data?)
                   .merge(email_sent: result.email_sent, email_unclear: result.email_unclear,
                          duplicate_email: result.duplicate_email)
    end

    # POST /api/v2/admin/referees/import_emails
    # Trägt E-Mail-Adressen aus einer CSV („Lizenznummer";„E-Mailadresse") in
    # bestehende Schiedsrichter-Profile ein — nur dort, wo noch keine steht.
    def import_emails
      return forbidden_response unless can_manage_account_tools?

      file = params[:file]
      return render(json: { error: 'CSV-Datei fehlt' }, status: :unprocessable_entity) if file.blank?

      # Ein Nicht-Datei-Parameter (String, Array) käme durch beide Prüfungen unten
      # durch — String#size gibt es, content_type nicht — und stürbe erst am
      # `read` im 500er.
      unless file.respond_to?(:read)
        return render(json: { error: 'Der Parameter "file" enthält keine Datei.' },
                      status: :unprocessable_entity)
      end

      if file.respond_to?(:size) && file.size > MAX_CSV_BYTES
        return render(json: { error: "Datei zu groß (max. #{MAX_CSV_BYTES / 1024 / 1024} MB)" },
                      status: :unprocessable_entity)
      end

      content_type = file.respond_to?(:content_type) ? file.content_type.to_s.split(';').first : nil
      if content_type.present? && ALLOWED_CSV_CONTENT_TYPES.exclude?(content_type)
        return render(json: { error: "Unzulässiger Datei-Typ (#{content_type}). Erwartet wird CSV." },
                      status: :unprocessable_entity)
      end

      import = RefereeEmailImport.new(csv_content: file.read)
      report = import.call
      return render(json: { error: import.errors.join(' ') }, status: :unprocessable_entity) if report.nil?

      render json: report
    end

    # GET /api/v2/admin/referees/missing_user_count
    # Zählt die Schiedsrichter, für die die Massenanlage ein Konto erzeugen würde.
    def missing_user_count
      return forbidden_response unless can_manage_account_tools?

      render json: { count: RefereeAccountCreator.candidates.count, batch_size: MAX_BULK_USER_CREATIONS }
    end

    # POST /api/v2/admin/referees/create_missing_users
    # Legt für Schiedsrichter mit E-Mail, aber ohne Konto, Benutzerkonten an —
    # höchstens MAX_BULK_USER_CREATIONS je Aufruf, der Rest über `remaining`.
    def create_missing_users
      return forbidden_response unless can_manage_account_tools?

      candidates = RefereeAccountCreator.candidates
      total = candidates.count
      # includes(:user): Der Service prüft je Datensatz auf ein vorhandenes Konto,
      # das wären sonst 100 Einzelqueries je Klick.
      batch = candidates.includes(:user).order(:lizenznummer).limit(MAX_BULK_USER_CREATIONS).to_a

      created = []
      failed = []
      batch.each { |referee| create_account_for(referee, created, failed) }

      # remaining zählt die Fehlgeschlagenen mit: Sie erfüllen die Bedingungen
      # weiter und tauchen beim nächsten Aufruf wieder auf. Bleibt ein Datensatz
      # dauerhaft hängen (etwa weil sein Benutzername schon belegt ist), sinkt die
      # Zahl also nicht — die Fehlerliste benennt den Grund je Datensatz.
      render json: { requested: batch.size, created: created, failed: failed,
                     remaining: total - created.size, batch_size: MAX_BULK_USER_CREATIONS }
    end

    # DELETE /api/v2/admin/referees/:id/destroy_user
    # Löscht das verknüpfte Benutzerkonto eines Schiedsrichters vollständig.
    # Bewusst Admin-only (wie users#destroy) — Anlegen darf auch der RSK,
    # das Löschen eines Benutzer-Datensatzes bleibt der Verwaltung vorbehalten.
    def destroy_user
      return forbidden_response unless current_user.permission_hash[:admin].present?

      user = @referee.user
      if user.nil?
        return render json: { error: 'Diesem Schiedsrichter ist kein Benutzerkonto zugeordnet.' },
                      status: :unprocessable_entity
      end
      if user.id == current_user.id
        return render json: { error: 'Eigenes Konto kann nicht gelöscht werden.' }, status: :forbidden
      end

      user.destroy!
      render json: referee_json(@referee.reload, full: true, contact: can_view_contact_data?)
    rescue ActiveRecord::InvalidForeignKey
      render json: { error: 'Benutzerkonto kann nicht gelöscht werden: Es existieren noch verknüpfte ' \
                            'Einträge (z.B. Spielberichte oder Dokumente).' },
             status: :unprocessable_entity
    end

    def incorrect_assignments
      return forbidden_response unless can_edit_full?

      season_id = params[:season_id] || Setting.current_season_id
      games = Referee.incorrect_assignments(season_id: season_id)

      render json: games.map { |g| game_summary(g, include_refs: true) }
    end

    private

    # Ein Datensatz je Aufruf, Fehler eingefangen: Ohne dieses rescue nimmt eine
    # Ausnahme bei Datensatz 41 (etwa RecordNotUnique, wenn parallel jemand dasselbe
    # Konto anlegt) den gesamten Report mit. Die 40 Konten davor sind dann angelegt
    # und ihre Mails unterwegs, der Admin sieht aber nur „Die Konten konnten nicht
    # angelegt werden" und hat keine Liste, wer schon ein Konto hat.
    def create_account_for(referee, created, failed)
      identity = { id: referee.id, lizenznummer: referee.lizenznummer,
                   name: "#{referee.vorname} #{referee.nachname}" }
      result = RefereeAccountCreator.new(referee, deliver_later: true).call

      if result.success?
        # email_sent mitgeben wie bei der Einzelanlage: Ein Konto, dessen
        # Willkommensmail nicht rausging, ist ohne diese Angabe nicht mehr
        # auffindbar — der Schiedsrichter kennt sein Initialpasswort nicht, und der
        # Datensatz fällt aus der Kandidatenliste heraus.
        created << identity.merge(email: referee.email, user_name: result.user.user_name,
                                  duplicate_email: result.duplicate_email,
                                  email_sent: result.email_sent)
      else
        failed << identity.merge(error: result.error)
      end
    rescue StandardError => e
      Rails.logger.error("create_missing_users: Referee #{referee.id} fehlgeschlagen: #{e.class}: #{e.message}")
      Sentry.capture_exception(e) if defined?(Sentry)
      failed << identity.merge(error: "#{e.class}: #{e.message}")
    end

    # Standard ist „alles außer Karriere beendet". Seit dem Nachimport der
    # Beendeten (rund 4.250 Datensätze) wäre die Liste sonst zur Hälfte Historie.
    #
    # Datensätze ohne Ablaufdatum bleiben hier sichtbar (not_career_ended statt
    # in_career_window): Ein frisch angelegter Schiedsrichter hat noch keine
    # Gültigkeit und wäre sonst unmittelbar nach dem Anlegen unauffindbar. Die
    # Vereins- und die öffentliche Sicht verlangen dagegen einen Lizenznachweis.
    #
    # Zwei bewusste Ausnahmen:
    #   - Wer eine Lizenznummer eingibt, sucht gezielt und muss den Beendeten
    #     finden. Ohne diesen Durchstich wäre die Prüfung einer alten Nummer
    #     genau dann blind, wenn sie gebraucht wird — der Zweck des Nachimports.
    #   - `active=true` bleibt als Alt-Parameter erhalten, solange das Frontend
    #     ihn noch schickt.
    def apply_license_status_filter(referees)
      return referees.active if params[:active] == 'true'

      case params[:status]
      when 'alle' then referees
      when 'aktiv' then referees.active
      when 'abgelaufen' then referees.lapsed
      when 'beendet' then referees.career_ended
      when 'ohne_nachweis' then referees.without_license_proof
      else license_number_query? ? referees : referees.not_career_ended
      end
    end

    # Ein unbekannter Wert fiele sonst in den Standardzweig: Wer nach „beendet"
    # filtert und sich vertippt, bekäme eine Liste ganz ohne Beendete und
    # schlösse daraus, der Nachimport sei nicht gelaufen.
    KNOWN_STATUS_FILTERS = %w[alle aktiv abgelaufen beendet ohne_nachweis].freeze

    def valid_status_filter?
      params[:status].blank? || KNOWN_STATUS_FILTERS.include?(params[:status])
    end

    def license_number_query?
      params[:q].to_s.strip.match?(/\A\d+\z/)
    end

    def career_end_cutoff
      @career_end_cutoff ||= Referee.career_end_cutoff
    end

    def set_referee
      @referee = Referee.includes(club: :state_association,
                                  referee_qualifications: :referee_qualification_type,
                                  referee_taggings: :referee_tag)
                        .find(params[:id])
    rescue ActiveRecord::RecordNotFound
      render json: { error: 'Schiedsrichter nicht gefunden' }, status: :not_found
    end

    def referee_params
      params.require(:referee).permit(
        :lizenznummer, :vorname, :nachname, :geburtsdatum, :email,
        :club_id, :game_operation_id,
        :lizenzstufe, :gueltigkeit,
        :strasse, :hausnummer, :plz, :ort, :partner_lizenznummer, :guest
      )
    end

    def restricted_referee_params
      params.require(:referee).permit(
        :vorname, :nachname, :geburtsdatum, :email,
        :strasse, :hausnummer, :plz, :ort, :partner_lizenznummer, :guest
      )
    end

    # Ein Gast ist eine Aushilfe ohne eigene Zustaendigkeit im Verband und
    # traegt deshalb keine Lizenznummer -- angezeigt wird er als "G-<id>".
    # Das Anlageformular belegt die Nummer aber mit der naechsten freien vor,
    # und beim Haken "Gast" wurde das Feld nur ausgeblendet: Der Wert blieb im
    # Formular und kam hier an. Der Gast belegte damit eine Nummer aus dem
    # laufenden Bestand, ohne in dessen MAX aufzutauchen -- die naechste
    # Neuanlage bekam dieselbe Nummer und lief in die Eindeutigkeit.
    #
    # `nil` statt nur weglassen: Wird ein bestehender Datensatz zum Gast
    # gemacht, muss seine Nummer aktiv frei werden.
    #
    # Nur im vollen Zugriff. `restricted_referee_params` laesst `:lizenznummer`
    # bewusst nicht durch, erlaubt aber `:guest` -- ueber diese Tuer duerfte
    # der Haken die Nummer nicht doch loeschen: unwiderruflich, ohne Spur, und
    # zurueck kaeme der eingeschraenkte Zugriff nicht (die Validierung verlangt
    # sie beim Abwaehlen wieder). Ein Gast mit Nummer bleibt dort also stehen
    # wie bisher; harmlos, seit die Vergabe alle Schiedsrichter mitzaehlt.
    def safe_referee_params
      return restricted_referee_params unless can_edit_full?

      attrs = referee_params
      return attrs unless guest_after_save?(attrs)

      attrs.merge(lizenznummer: nil)
    end

    def guest_after_save?(attrs)
      return ActiveModel::Type::Boolean.new.cast(attrs[:guest]).present? if attrs.key?(:guest)

      @referee&.guest?
    end

    # Liest die Zusatzqualifikationen aus der Eingabe und liefert
    # [Einträge, Fehlermeldungen]. Ohne das Feld in der Eingabe ist der erste
    # Wert nil, dann bleiben die bestehenden Qualifikationen unangetastet.
    #
    # api#515: Vorher verwarf ein `filter_map` jede unbrauchbare Zeile still.
    # Weil `sync_qualifications` mit `destroy_all` arbeitet, war die bestehende
    # Qualifikation danach weg, und die Antwort war eine 200 ohne Hinweis, ohne
    # Meldung und ohne Log-Eintrag. Seit api#514 wiegt das schwerer, denn der
    # Wegfall einer Qualifikation wird dem Schiedsrichter bewusst nicht gemeldet.
    #
    # Über die Oberfläche ist keiner dieser Fälle erreichbar: Das Formular nutzt
    # `<input type="date">` und schickt immer ein parsbares Datum. Ein direkter
    # API-Aufruf kommt hier an, und der bekommt jetzt eine 422 mit Feldnamen.
    def read_qualifications
      # Ohne das Recht zur vollen Bearbeitung bleibt das Feld wie bisher
      # unbeachtet: kein Abgleich und auch keine Fehlermeldung.
      return [nil, []] unless can_edit_full?
      return [nil, []] unless params[:referee][:qualifications]

      entries = []
      errors = []

      qualification_rows.each_with_index do |q, index|
        field = "qualifications[#{index}]"

        # Eine Zeile, die kein Objekt ist (`qualifications: ["foo"]`), lief bis
        # hierher in einen 500: `String#[]` mit einem Symbol wirft.
        unless q.respond_to?(:key?)
          errors << "#{field}: erwartet wird ein Objekt mit qualification_type_id und valid_until"
          next
        end

        type_id = q[:qualification_type_id].to_s.strip

        unless type_id.match?(/\A\d+\z/) && type_id.to_i.positive?
          errors << "#{field}.qualification_type_id: „#{q[:qualification_type_id]}“ ist keine Qualifikations-ID"
          next
        end

        # api#585: Die Gueltigkeit ist Pflicht. Der Riegel steht hier und nicht
        # erst in der Modellvalidierung: `sync_qualifications` laeuft nach
        # `@referee.save`, ein dort scheiterndes `create!` waere also eine 500
        # auf einen Schiedsrichter, dessen uebrige Felder schon geschrieben
        # sind -- genau der halb durchgelaufene Vorgang, den api#515
        # abgestellt hat. Die Modellvalidierung bleibt der Riegel fuer alles,
        # was nicht durch diesen Controller schreibt.
        if q[:valid_until].blank?
          errors << "#{field}.valid_until: Gueltigkeit ist ein Pflichtfeld"
          next
        end

        begin
          valid_until = Date.strptime(q[:valid_until].to_s, '%d.%m.%Y')
        rescue Date::Error
          errors << "#{field}.valid_until: „#{q[:valid_until]}“ ist kein Datum im Format TT.MM.JJJJ"
          next
        end

        entries << { qualification_type_id: type_id.to_i, valid_until: valid_until }
      end

      errors.concat(qualification_reference_errors(entries))
      [entries, errors]
    end

    # Die Zeilen der Eingabe. Ein Formular-Post schickt sie index-adressiert
    # (`referee[qualifications][0][…]`), und daraus macht Rails einen Hash, kein
    # Array. `Array()` liefert darauf den ganzen Wrapper als EINEN Eintrag,
    # weil ActionController::Parameters weder to_a noch to_ary kennt -- die
    # Meldung spräche dann über eine Zeile, die es so nicht gibt.
    def qualification_rows
      raw = params[:referee][:qualifications]
      return raw if raw.is_a?(Array)
      return raw.values if raw.respond_to?(:values)

      Array(raw)
    end

    # Doppelte und unbekannte Qualifikationen: Beide liefen bisher in einen 500,
    # die erste über die Uniqueness-Validierung von RefereeQualification, die
    # zweite über das erforderliche `belongs_to`. Beides ist eine Eingabe und
    # gehört als 422 beantwortet.
    def qualification_reference_errors(entries)
      errors = []

      entries.map { |e| e[:qualification_type_id] }.tally.each do |type_id, count|
        errors << "qualifications: Qualifikation #{type_id} ist #{count}-mal angegeben" if count > 1
      end

      known = RefereeQualificationType.where(id: entries.map { |e| e[:qualification_type_id] }.uniq).pluck(:id)
      (entries.map { |e| e[:qualification_type_id] }.uniq - known).each do |type_id|
        errors << "qualifications: Qualifikation #{type_id} gibt es nicht"
      end

      errors
    end

    # Setzt die Zusatzqualifikationen komplett neu und liefert die ergänzten und
    # geänderten zurück (für die Benachrichtigungsmail, siehe
    # RefereeQualificationDiff). Die Eingabe ist zu diesem Zeitpunkt geprüft,
    # siehe read_qualifications.
    def sync_qualifications(referee, incoming)
      # Vor destroy_all lesen: Danach ist jede Zeile neu und der Vergleich
      # zwischen „schon da" und „neu eingetragen" nicht mehr möglich.
      before = referee.referee_qualifications.pluck(:referee_qualification_type_id, :valid_until).to_h

      ActiveRecord::Base.transaction do
        referee.referee_qualifications.destroy_all
        incoming.each do |attrs|
          referee.referee_qualifications.create!(
            referee_qualification_type_id: attrs[:qualification_type_id],
            valid_until: attrs[:valid_until]
          )
        end
      end

      after = incoming.to_h { |attrs| [attrs[:qualification_type_id], attrs[:valid_until]] }
      RefereeQualificationDiff.changes(before: before, after: after)
    end

    # Setzt die Tag-Zuordnungen eines Schiris neu (nur die Tags, die der Nutzer
    # auch sehen/verwalten darf – ein LV-Ansetzer kann keine fremden Verbands-Tags
    # zuweisen). Wird nur aufgerufen, wenn `tag_ids` mitgeschickt wurde.
    def sync_tags(referee)
      return unless params[:referee].key?(:tag_ids)

      ids = Array(params[:referee][:tag_ids]).map(&:to_i).select(&:positive?).uniq
      allowed = assignable_tag_ids
      ids &= allowed unless allowed.nil?
      referee.referee_tag_ids = ids
    end

    def can_manage_tags?
      ph = current_user.permission_hash
      ph[:admin].present? || ph[:rsk].present? || ph[:ansetzer].present?
    end

    # IDs der zuweisbaren Tags; nil = alle erlaubt (nur Admin bzw. ein explizit
    # auf Spielbetrieb 0 gesetzter Nutzer). Ein verbandsgebundener Nutzer – auch
    # FD – darf nur die eigenen Verbands-Tags plus globale Tags zuweisen.
    def assignable_tag_ids
      return nil if current_user.permission_hash[:admin].present?

      go_ids = tag_scope_go_ids
      return nil if go_ids.empty?

      RefereeTag.for_game_operations(go_ids).pluck(:id)
    end

    def authorize_referee_access!
      ph = current_user.permission_hash
      return if ph[:admin].present?
      return if ph[:rsk].present?
      return if ph[:ansetzer].present?
      return if ph[:vm].present?

      forbidden_response
    end

    def forbidden_response
      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end

    # Benennt vor dem Löschen, was den Datensatz festhält. Die drei
    # Fremdschlüssel auf `referees` stehen in der Datenbank auf RESTRICT, im
    # Modell gibt es dazu aber kein `dependent:` – `destroy` lief deshalb
    # ungebremst hinein, und aus ActiveRecord::InvalidForeignKey wurde eine 500.
    # Die Maske zeigt in dem Fall nur „Fehler beim Löschen.", niemand konnte
    # also sehen, woran es lag (gemeldet am 22.09.2026 zur Lizenznummer 8768,
    # festgehalten von genau einem Kursergebnis).
    #
    # Nichts davon wird mitgelöscht: Kursergebnisse, Ansetzungen und Feedback
    # sind Historie, genau wie bei teams#destroy. Für den Regelfall zweier
    # Profile derselben Person zieht merge_into! die Anhänge stattdessen auf das
    # Masterprofil um; `destroy` ist für Fehlanlagen gedacht.
    #
    # Schiri-Feedback trägt keinen Fremdschlüssel und würde beim Löschen still
    # auf eine tote ID zeigen. Es steht hier trotzdem – teams#destroy sperrt aus
    # demselben Grund, und ein stiller Verlust ist schlechter als eine Absage,
    # die man lesen kann.
    def deletion_blocker(referee)
      if RefereeCourseResult.where(referee_id: referee.id).exists?
        return 'Schiedsrichter kann nicht gelöscht werden: Es existieren noch Kursergebnisse aus einem ' \
               'Lizenzkurs-Import. Zwei Profile derselben Person werden stattdessen zusammengeführt.'
      end

      if RefereeAssignment.where(referee1_id: referee.id)
                          .or(RefereeAssignment.where(referee2_id: referee.id))
                          .or(RefereeAssignment.where(coach_id: referee.id))
                          .exists?
        return 'Schiedsrichter kann nicht gelöscht werden: Es existieren noch Ansetzungen zu Spielen.'
      end

      if Referee.where(merged_into_id: referee.id).exists?
        return 'Schiedsrichter kann nicht gelöscht werden: Es wurden bereits andere Profile auf diesen ' \
               'Datensatz zusammengeführt.'
      end

      if RefereeFeedback.where(referee1_id: referee.id)
                        .or(RefereeFeedback.where(referee2_id: referee.id))
                        .exists?
        return 'Schiedsrichter kann nicht gelöscht werden: Es existiert noch Schiedsrichter-Feedback ' \
               'zu dieser Person.'
      end

      nil
    end

    # include_vm: false schließt den VM-Zweig aus – VM darf die Schiris seines
    # Vereins nur lesen (show/games/club_stats), nicht bearbeiten/mergen
    # (update/merge übergeben false).
    def can_access_referee?(referee, include_vm: true)
      ph = current_user.permission_hash
      return true if ph[:admin].present?
      return true if ph[:rsk].present? && ph[:rsk].include?(0)
      return true if ph[:ansetzer].present? && ph[:ansetzer].include?(0)

      # Rollen additiv: eine nicht passende RSK-/Ansetzer-Rolle darf den
      # VM-Zugriff auf die Schiris des eigenen Vereins nicht verdecken.
      if ph[:rsk].present? || ph[:ansetzer].present?
        go_ids = referee_scope_go_ids(ph)
        return true if lv_club_ids(go_ids).include?(referee.club_id) || go_ids.include?(referee.game_operation_id)
      end

      include_vm && ph[:vm].present? && ph[:vm].include?(referee.club_id)
    end

    # Neue Schiedsrichter anlegen darf nur, wer Vollzugriff hat (Admin oder
    # FD-RSK). Ein LV-RSK verwaltet nur bestehende Schiris (siehe can_edit_full?).
    def can_create_referee?
      can_edit_full?
    end

    # Ein Benutzerkonto für einen *bestehenden* Schiri anzulegen ist vom Anlegen
    # des Schiris getrennt und bleibt daher auch dem LV-RSK erlaubt (nicht nur
    # FD/Admin). Der Zugriff auf den konkreten Schiri wird zusätzlich über
    # can_access_referee? geprüft.
    def can_create_referee_login?
      ph = current_user.permission_hash
      ph[:admin].present? || ph[:rsk].present?
    end

    # E-Mail-Import und Massenanlage von Konten greifen in einem Zug über alle
    # Verbände hinweg — auch über die, für die der aufrufende Nutzer nicht
    # zuständig ist. Deshalb Admin-only, anders als die Einzelanlage
    # (can_create_referee_login?, dort schützt can_access_referee? den Zugriff).
    def can_manage_account_tools?
      current_user.permission_hash[:admin].present?
    end

    # Schiri-Feedback ist nur für Admin sowie die FD-Rollen (global gescopt, d. h.
    # rsk/ansetzer enthalten 0) sichtbar – nicht für LV-RSK, SBK oder VM.
    def can_view_feedback?
      ph = current_user.permission_hash
      ph[:admin].present? ||
        (ph[:rsk].present? && ph[:rsk].include?(0)) ||
        (ph[:ansetzer].present? && ph[:ansetzer].include?(0))
    end

    def average_rating(feedbacks, attribute)
      return nil if feedbacks.empty?

      (feedbacks.sum(&attribute).to_f / feedbacks.size).round(1)
    end

    def can_edit_full?
      ph = current_user.permission_hash
      ph[:admin].present? || (ph[:rsk].present? && ph[:rsk].include?(0))
    end

    # Kontaktdaten (E-Mail) in der Schiri-Liste. Deckt sich mit
    # menu_item_referee_admin: Admin, RSK und Ansetzer verwalten Schiris und
    # sehen die E-Mail ohnehin in der Detailansicht. Ein reiner Vereinsmanager
    # bekommt die Liste zwar (eigene Vereinsschiris), aber ohne Adressen.
    def can_view_contact_data?
      ph = current_user.permission_hash
      ph[:admin].present? || ph[:rsk].present? || ph[:ansetzer].present?
    end

    def restricted_user?
      !can_edit_full?
    end

    # Returns the single go_id for an LV-RSK user (used to auto-assign on create)
    def assigned_game_operation_id
      ph = current_user.permission_hash
      ph[:rsk]&.reject { |id| id.zero? }&.first
    end

    # Anzahl der Spiele in der aktuellen Saison je Lizenznummer – in EINER Query
    # (Aggregation in Ruby), um N+1-Count-Queries über die gesamte Schiri-Liste zu
    # vermeiden. Zählung analog zu Referee#games: kanonisch über die Referee-PK in
    # officiating_referee_ids (Fundament #45), plus Übergangs-Fallback über
    # referee_ids (Live-Erfassung) ODER den Lizenznummer-Präfix in referee1/2_string
    # (Freitext/Altdaten). PK-Treffer werden per pk_to_license auf denselben
    # Zähl-Schlüssel (Lizenznummer) abgebildet; pro Spiel/Schiri genau einmal.
    def season_game_counts(referees)
      season_id = Setting.current_season_id
      return {} if season_id.blank?

      liz = referees.filter_map(&:lizenznummer)
      return {} if liz.empty?

      lookup = liz.to_set
      pk_to_license = referees.each_with_object({}) { |r, h| h[r.id] = r.lizenznummer if r.lizenznummer }
      counts = Hash.new(0)

      Game.joins(game_day: :league)
          .where(leagues: { season_id: season_id })
          .pluck(:officiating_referee_ids, :referee_ids, :referee1_string, :referee2_string)
          .each do |officiating_ids, ids, str1, str2|
            matched = []
            Array(officiating_ids).each do |pk|
              license = pk_to_license[pk]
              matched << license if license
            end
            Array(ids).each { |l| matched << l if lookup.include?(l) }
            [str1, str2].each do |str|
              prefix = str.to_s[/\A\d+/]
              next unless prefix

              lz = prefix.to_i
              matched << lz if lookup.include?(lz)
            end
            matched.uniq.each { |l| counts[l] += 1 }
          end

      counts
    end

    # Unbekannte Werte werden abgewiesen und nicht auf den Namen zurückgeführt --
    # dieselbe Entscheidung wie beim Status-Filter derselben Aktion, aus demselben
    # Grund: Wer nach „Gültigkeit" sortiert und eine Namensliste bekommt, liest
    # sie als „diese Lizenzen laufen als nächste ab". Ein stiller Rückfall wäre
    # genau dann unsichtbar, wenn er auftritt -- nach einem Frontend-Deploy vor
    # dem der API. `to_s` faengt dabei `?sort[]=name` ab (params waere ein Array).
    def sort_param_errors
      errors = []
      if params[:sort].present? && SORT_COLUMNS.exclude?(params[:sort].to_s)
        errors << "Unbekannte Sortierspalte: #{params[:sort]}"
      end
      if params[:sort_dir].present? && SORT_DIRECTIONS.exclude?(params[:sort_dir].to_s)
        errors << "Unbekannte Sortierrichtung: #{params[:sort_dir]}"
      end
      errors
    end

    # Sortierung in SQL, soweit die Spalte dort steht.
    #
    # Leere Werte stehen in beiden Richtungen unten (NULLS LAST): „ohne Angabe"
    # ist kein Extremwert, sondern eine Lücke, und wer eine Spalte absteigend
    # sortiert, sucht ihr oberes Ende und nicht die Datensätze, die sie nicht
    # ausfüllen.
    #
    # Die Lizenzstufe sortiert alphabetisch nach ihrem Namen und NICHT nach
    # Rang: Die Rangfolge steht als `position` im Stufenkatalog
    # (RefereeLicenseLevel, niedrigere Position = höhere Stufe), die ist aber
    # nicht gepflegt (überall nil), und die Namen tragen sie nicht -- neben A…G
    # gibt es L1/N1. Alphabetisch ist damit das, was heute ehrlich möglich ist;
    # sobald der Katalog Positionen hat, gehört hier ein Join dorthin.
    #
    # Zweitschlüssel ist immer der Name, damit gleiche Werte eine feste
    # Reihenfolge haben und zwei Aufrufe dieselbe Liste liefern -- auch bei der
    # Lizenznummer, denn Gastschiedsrichter haben keine, und ihr NULL-Schwanz
    # kam sonst in der Reihenfolge zurück, die Postgres gerade liefert.
    def order_referees(referees, sort_col, sort_dir)
      by_name = 'referees.nachname ASC, referees.vorname ASC'
      case sort_col
      when 'lizenznummer'
        referees.order(Arel.sql("referees.lizenznummer #{sort_dir} NULLS LAST, #{by_name}"))
      when 'lizenzstufe'
        referees.order(Arel.sql("NULLIF(referees.lizenzstufe, '') #{sort_dir} NULLS LAST, #{by_name}"))
      when 'gueltigkeit'
        referees.order(Arel.sql("referees.gueltigkeit #{sort_dir} NULLS LAST, #{by_name}"))
      when 'landesverband'
        # Nach dem Kürzel, denn das steht in der Spalte „Region"; der volle Name
        # ist nur der Rückfall, wenn keines gepflegt ist (dieselbe Kette wie
        # Referee#landesverband_short_name). Sortierte die Liste nach dem vollen
        # Namen, sähe die Spalte nach dem Klick auf ihren eigenen Kopf ungeordnet
        # aus, sobald Kürzel und Name unterschiedlich einsortieren.
        referees.left_joins(club: :state_association)
                .order(Arel.sql("COALESCE(NULLIF(state_associations.short_name, ''), " \
                                "state_associations.name) #{sort_dir} NULLS LAST, #{by_name}"))
      when 'verein'
        referees.left_joins(:club).order(Arel.sql("clubs.name #{sort_dir} NULLS LAST, #{by_name}"))
      when *COMPUTED_SORTS
        referees.order(Arel.sql(by_name))
      else
        referees.order(Arel.sql("referees.nachname #{sort_dir}, referees.vorname #{sort_dir}"))
      end
    end

    # Nachsortierung der beiden berechneten Spalten. Die Liste kommt nach Namen
    # geordnet herein; der ursprüngliche Platz ist der Zweitschlüssel, weil
    # Array#sort in Ruby nicht stabil ist.
    def sort_computed(referees, sort_col, sort_dir, counts)
      desc = sort_dir == 'DESC'
      referees.each_with_index.map { |referee, i| [computed_sort_key(referee, sort_col, counts), i, referee] }
                              .sort { |a, b| compare_sort_keys(a, b, desc) }
                              .map(&:last)
    end

    def computed_sort_key(referee, sort_col, counts)
      # Ein Gastschiedsrichter hat keine Lizenznummer und damit nach dieser
      # Zählung nie Einsätze (season_game_counts schlüsselt auf ihr) -- er landet
      # bei den Nullen, nicht irgendwo. Das ist der bestehende Zustand der
      # Spalte; die Sortierung macht ihn nur sichtbar.
      return counts[referee.lizenznummer].to_i if sort_col == 'spiele'

      # Dieselben Beschriftungen wie in der Zelle (Kürzel, sonst Name); die Zelle
      # zeigt sie in derselben Reihenfolge, weil referee_json sie ebenso sortiert.
      # transliterate, damit „Überregional" bei den U steht und nicht hinter Z:
      # Ruby vergleicht Bytes, die SQL-Sortierungen daneben die Collation.
      labels = referee.referee_qualifications.filter_map { |q| qualification_label(q).presence }
      ActiveSupport::Inflector.transliterate(labels.sort.join(', ')).downcase
    end

    # Der Typ ist Pflicht (NOT NULL plus Fremdschlüssel), deshalb ohne &. -- ein
    # Datensatz ohne ihn soll auffallen und nicht als Qualifikation ohne
    # Beschriftung bei denen ohne Qualifikation landen.
    def qualification_label(qualification)
      type = qualification.referee_qualification_type
      type.short_name.presence || type.name.to_s
    end

    def compare_sort_keys(left, right, desc)
      cmp = compare_sort_values(left.first, right.first, desc)
      cmp.zero? ? left[1] <=> right[1] : cmp
    end

    # Leere Zeichenketten stehen unten, in beiden Richtungen – wie NULLIF plus
    # NULLS LAST bei der Lizenzstufe. Die 0 der Einsatzzahl ist dagegen ein
    # echter Wert und wandert mit der Richtung.
    def compare_sort_values(left, right, desc)
      left_blank = left.respond_to?(:empty?) && left.empty?
      right_blank = right.respond_to?(:empty?) && right.empty?
      return 0 if left_blank && right_blank
      return 1 if left_blank
      return -1 if right_blank

      desc ? (right <=> left) : (left <=> right)
    end

    def referee_json(referee, full: false, season_game_count: nil, contact: false)
      data = {
        id: referee.id,
        lizenznummer: referee.lizenznummer,
        lizenznummer_display: referee.lizenznummer_display,
        guest: referee.guest,
        vorname: referee.vorname,
        nachname: referee.nachname,
        club_id: referee.club_id,
        club_name: referee.club&.name,
        landesverband: referee.landesverband,
        # Kürzel für die Listenspalte „Region"; der volle Name bleibt daneben
        # stehen, weil Filter, CSV-Export und Detailansicht ihn brauchen.
        landesverband_short: referee.landesverband_short_name,
        lizenzstufe: referee.lizenzstufe,
        gueltigkeit: referee.gueltigkeit&.strftime('%d.%m.%Y'),
        active: !referee.guest? && referee.gueltigkeit.present? && referee.gueltigkeit >= Date.current,
        # active | lapsed | career_ended | unknown – trägt Badge und Status-Filter
        # der Liste. Der Stichtag wird je Request einmal berechnet, nicht je Zeile.
        license_status: referee.license_status(career_end_cutoff),
        tags: referee_tags_for(referee).map { |t| tag_summary(t) },
        tag_ids: referee_tags_for(referee).map(&:id),
        # Auch in der Liste, nicht nur unter `full`: Der Stufenfilter sucht auch
        # in den Zusatzqualifikationen, und eine Trefferliste, die den Grund des
        # Treffers verschweigt, ist nicht prüfbar. Die Verknüpfung ist im index
        # schon eingeschlossen, kostet dort also keine Query je Zeile.
        # Nach Beschriftung sortiert, nicht in Speicherreihenfolge: Die Zelle der
        # Verwaltungsliste zeigt genau diese Reihenfolge, und die Sortierung nach
        # der Spalte bildet denselben Schlüssel (computed_sort_key). Ohne das
        # sortierte die Liste nach einem String, der so nirgends auf dem Schirm
        # steht. sync_qualifications legt die Zeilen bei jeder Änderung neu an,
        # die Speicherreihenfolge ist also ohnehin die der letzten Eingabe.
        qualifications: referee.referee_qualifications
                               .sort_by { |q| qualification_label(q).downcase }
                               .map { |q| qualification_json(q) }
      }

      data[:season_game_count] = season_game_count unless season_game_count.nil?
      # Konto-Badge der Liste. Gleiche Grenze wie die Kontaktdaten: Wer die
      # Adressen der Schiris verwaltet, soll sehen, wer sich damit anmelden kann.
      # An `contact` und nicht an `full`, weil `full` die Kontaktdaten-Grenze
      # nicht zieht — ein Vereinsmanager erreicht die Detailansicht für die
      # Schiris seines Vereins. Seit #show ebenfalls `contact` durchreicht,
      # steht das Feld auch in der Detailantwort; ausgewertet wird es nur in der
      # Liste, das Detail hat dafür user_id/user_name.
      data[:has_user] = referee.user.present? if contact
      # Die Detailansicht liefert die E-Mail wie bisher immer mit; in der Liste
      # nur für Rollen mit Zugriff auf Kontaktdaten (siehe can_view_contact_data?).
      data[:email] = referee.email if contact || full
      # Telefonnummer und „kurzfristig mobil" stammen aus dem Profilabschnitt
      # „Ansetzungsinformationen". Der Hinweis am Feld selbst ist enger als die
      # Abschnittsüberschrift: „wird ausschließlich in dringenden Fällen von der
      # RSK bei der Ansetzung genutzt". Ausgeliefert wird die Nummer an Admin,
      # RSK und Ansetzer — also auch dauerhaft und nicht nur im dringenden Fall;
      # den Hinweistext an die tatsächliche Nutzung anzupassen wäre der ehrliche
      # Folgeschritt (nicht Teil dieses Vorgangs).
      #
      # An can_view_contact_data? und bewusst NICHT an `full`: Die Detailansicht
      # erreicht auch ein Vereinsmanager für die Schiedsrichter seines Vereins,
      # und der setzt nicht an.
      if contact
        data[:telefonnummer] = referee.telefonnummer
        data[:kurzfristig_mobil] = referee.kurzfristig_mobil
      end

      if full
        data.merge!(
          geburtsdatum: referee.geburtsdatum&.strftime('%d.%m.%Y'),
          game_operation_id: referee.game_operation_id,
          strasse: referee.strasse,
          hausnummer: referee.hausnummer,
          plz: referee.plz,
          ort: referee.ort,
          partner_lizenznummer: referee.partner_lizenznummer,
          user_id: referee.user&.id,
          user_name: referee.user&.user_name
        )
      end

      data
    end

    def feedback_json(feedback)
      game = feedback.game
      {
        id: feedback.id,
        game_id: feedback.game_id,
        game_number: game&.game_number,
        date: game&.game_day&.date,
        league: game&.league&.name,
        team_name: feedback.team&.name,
        referee_names: feedback.referee_names,
        line_rating: feedback.line_rating,
        line_comment: feedback.line_comment,
        communication_rating: feedback.communication_rating,
        communication_comment: feedback.communication_comment,
        general_comment: feedback.general_comment,
        status: feedback.status,
        # Abgabeweg (Konto oder Einmal-Link), bewusst ohne Namen oder Adresse der
        # abgebenden Person: Für die Einordnung einer Rückmeldung genügt der Weg,
        # verantwortlich ist ohnehin die genannte Mannschaft.
        submitted_via: feedback.submitted_via,
        created_at: feedback.created_at.iso8601
      }
    end

    # Tags aus den (per includes vorgeladenen) Taggings ableiten, damit die Liste
    # keine N+1-Query je Schiri auslöst.
    def referee_tags_for(referee)
      referee.referee_taggings.map(&:referee_tag).compact.sort_by { |t| t.name.to_s.downcase }
    end

    def tag_summary(tag)
      { id: tag.id, name: tag.name, color: tag.color }
    end

    def qualification_json(q)
      {
        id: q.id,
        qualification_type_id: q.referee_qualification_type_id,
        qualification_type_name: q.referee_qualification_type&.name,
        qualification_type_short_name: q.referee_qualification_type&.short_name,
        valid_until: q.valid_until&.strftime('%d.%m.%Y'),
        # Der Stufenfilter findet bewusst auch abgelaufene Qualifikationen: Wer
        # nach „Beobachter“ sucht, sucht den Bestand und nicht die Restlaufzeit.
        # Dann muss die Liste aber zeigen, dass ein Treffer aus dem Altbestand
        # kommt — sonst liest sich eine 2024er Qualifikation wie eine laufende.
        # Der Stichtag gehört wie bei `license_status` auf den Server und nicht
        # in den Browser, der sonst ein formatiertes Datum zurückparsen müsste.
        expired: q.valid_until.present? && q.valid_until < Date.current
      }
    end

    def game_summary(game, include_refs: false)
      data = {
        id: game.id,
        game_number: game.game_number,
        date: game.game_day.date,
        home_team: game.home_team&.name,
        guest_team: game.guest_team&.name,
        league: game.league&.name,
        # league_id + game_operation_slug ermoeglichen im Frontend den direkten
        # Link zur (oeffentlichen) Spielseite: /:association/:leagueId/spiel/:matchId.
        # Gleiche Felder wie in referee_history_controller#game_summary.
        #
        # Der Verband kommt aus der je Request geladenen Karte statt ueber
        # game.league.game_operation: #incorrect_assignments laedt seine Spiele
        # ohne Vorladen, dort waere das eine Abfrage je Zeile.
        league_id: game.league&.id,
        game_operation_slug: GameOperation.by_id[game.league&.game_operation_id]&.slug,
        season_id: game.game_day.league&.season_id,
        result: game.result_string
      }

      if include_refs
        data[:referee1] = game.referee1_string
        data[:referee2] = game.referee2_string
      end

      data
    end
  end
end
