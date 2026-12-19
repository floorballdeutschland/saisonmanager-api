module Admin
  class TransferRequestsController < ApplicationController
    # Mindestabstand zwischen zwei erneut gesendeten Bestaetigungsmails je Antrag (#916).
    RESEND_COOLDOWN = 10.minutes

    PLAYER_CONFIRMATION_ACTIONS = %i[player_approve player_reject player_confirmation_preview
                                     player_confirmation].freeze

    before_action :authenticate_user
    before_action :authorize_transfer_access!
    skip_before_action :authenticate_user, only: PLAYER_CONFIRMATION_ACTIONS
    skip_before_action :authorize_transfer_access!, only: PLAYER_CONFIRMATION_ACTIONS

    # Nur abgeschlossene Vorgaenge stehen in der Liste der eingehenden Transfers,
    # siehe #incoming.
    # Abgeschlossene Vorgaenge -- und `revoked` gehoert dazu.
    #
    # Ein Widerruf beendet eine bereits ERTEILTE Freigabe: Die Zweitmitgliedschaft
    # endet, die Lizenzen beim freigegebenen Verein werden ungueltig. Ohne
    # `revoked` fiel die Zeile aus der Liste und war damit von "hat es nie
    # gegeben" nicht zu unterscheiden -- waehrend der Verein den Spieler
    # womoeglich gerade einsetzt. Die Statusspalte weist sie aus.
    INCOMING_STATUSES = %w[approved scheduled revoked].freeze

    def index
      ph = current_user.permission_hash
      requests = if ph[:admin].present?
        TransferRequest.all
      else
        # Rollen additiv auswerten statt per elsif-Kette: wer SBK *und* VM ist,
        # verlor sonst die Antraege des eigenen Vereins, sobald dieser
        # ausserhalb des SBK-Spielbetriebs liegt.
        scopes = []
        if ph[:sbk].present?
          club_ids = ph[:sbk].include?(0) ? Club.pluck(:id) : derive_club_ids_for_go(ph[:sbk])
          scopes << TransferRequest.where(former_club_id: club_ids)
        end
        if ph[:vm].present?
          scopes << TransferRequest.for_requesting_club(ph[:vm])
          scopes << TransferRequest.for_former_club(ph[:vm])
        end
        scopes.reduce { |combined, scope| combined.or(scope) } || TransferRequest.none
      end

      # Die Namen der beteiligten Konten einmal für die ganze Liste auflösen;
      # je Antrag einzeln wäre es eine Abfrage pro Zeile. Spieler und Vereine
      # aus demselben Grund vorladen: as_json liest je Zeile player_hash und
      # zweimal club_hash, das waren bisher drei Abfragen pro Antrag. Der
      # Landesverband haengt am Verein und wird mitgeladen, sonst kaeme mit dem
      # Kuerzel je Zeile eine vierte und fuenfte Abfrage zurueck.
      records = season_scope(requests).includes(:player,
                                                requesting_club: :state_association,
                                                former_club: :state_association)
                                      .order(created_at: :desc).to_a
      actors = TransferRequest.actor_names_for(records)
      render json: records.map { |tr| tr.as_json(actors: actors) }
    end

    # Eingehende Transfers und Freigaben: Vorgaenge, die einen Verein des eigenen
    # Spielbetriebs auf der AUFNEHMENDEN Seite haben und von einem Verein
    # ausserhalb kommen.
    #
    # Bewusst eine eigene Aktion und nicht ein breiteres #index: Die Hauptliste
    # ist am abgebenden Verein festgemacht, und daran haengt die Zustaendigkeit
    # (#lv_authorized?) -- also Genehmigen, Ablehnen, Vollziehen und
    # Annullieren. Hier geht es um reine Auskunft ueber abgeschlossene
    # Vorgaenge; Handlungsrechte entstehen dabei keine, weil jede schreibende
    # Aktion weiter den abgebenden Verein prueft.
    #
    # Nur abgeschlossene Vorgaenge (siehe INCOMING_STATUSES): Ein Antrag, der
    # noch bei der abgebenden Seite liegt, ist fuer den aufnehmenden
    # Landesverband nichts, worauf er reagieren koennte -- die Ansicht wuerde
    # eine Handlungsmoeglichkeit suggerieren, die es hier nicht gibt.
    # `scheduled` steht daneben, weil der Wechsel beschlossen ist und nur das
    # Datum noch aussteht, `revoked`, weil eine zurueckgezogene Freigabe nicht
    # spurlos verschwinden darf.
    def incoming
      ph = current_user.permission_hash
      unless ph[:admin].present? || ph[:sbk].present?
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      records = season_scope(incoming_scope(ph)).includes(:player,
                                                          requesting_club: :state_association,
                                                          former_club: :state_association)
                                                .order(Arel.sql('lv_approved_at DESC NULLS LAST'),
                                                       created_at: :desc).to_a
      actors = TransferRequest.actor_names_for(records)
      render json: records.map { |tr| tr.as_json(actors: actors) }
    end

    def search_player
      ph = current_user.permission_hash
      return render json: { error: 'Nicht berechtigt' }, status: :forbidden unless ph[:vm].present? || ph[:admin].present? || ph[:sbk].present?

      first_name = params[:first_name]&.strip
      last_name  = params[:last_name]&.strip
      birthdate  = params[:birthdate]&.strip

      if first_name.blank? || last_name.blank? || birthdate.blank?
        return render json: { error: 'Vorname, Nachname und Geburtsdatum sind erforderlich' }, status: :unprocessable_entity
      end

      begin
        birthdate = Date.iso8601(birthdate)
      rescue ArgumentError
        return render json: { error: 'Geburtsdatum muss im Format JJJJ-MM-TT übergeben werden' }, status: :unprocessable_entity
      end

      # Deaktivierte Profile gehoeren in dieses Ergebnis: Die Kennzeichnung gilt fuer
      # die Liste des abgebenden Vereins, nicht fuer die Aufnahme in einen neuen
      # (siehe `Player#deactivate!`). Zusammengefuehrte Dubletten bleiben draussen.
      # `with_exact_name` ignoriert Randleerzeichen auf beiden Seiten des
      # Vergleichs: Bestandsprofile mit einem Leerzeichen am Namensende
      # (api#496) faenden sonst nie einen exakten Treffer, obwohl das Formular
      # den eigenen Suchbegriff bereits trimmt (Zeilen 35-36).
      #
      # `.first` bleibt: Bei mehreren Treffern gewinnt die niedrigste ID, also
      # das aelteste Profil. Das ist die gewollte Auflösung -- die Dubletten aus
      # api#496 sind die spaeter angelegten.
      player = Player.where(merged_into_id: nil)
                     .with_exact_name(first_name, last_name, birthdate).first

      return render json: { player: nil } unless player

      # Der abgebende Verein steht VOR der Rechtepruefung, und das ist keine
      # Stilfrage: Ohne offenen Heimat-Eintrag gibt es keinen Verein, der abgibt,
      # also auch keinen zustaendigen Landesverband, an dem sich eine
      # Zustaendigkeit messen liesse. Die Pruefung koennte daraus nur ein „nicht
      # berechtigt" machen und meldete ein Datenproblem als Rechteproblem: Die
      # zustaendige Person suchte den Fehler bei ihrer Rolle statt bei den Daten,
      # und die Meldung zeigte auf die Rollenvergabe statt auf die fehlende
      # Mitgliedschaftszeile. #create und #direct_assign antworten hier seit jeher
      # fachlich; die Suche zieht nach, sonst meldet sie einen Treffer und der
      # Antrag faellt gleich danach durch (dieselbe Regel wie beim deaktivierten
      # aufnehmenden Verein, api#512).
      #
      # Derselbe Leser wie in create/direct_assign -- sonst faellt die Suche gegen
      # den ersten offenen Heimat-Eintrag und der Antrag gleich danach gegen den
      # letzten, und die Suche weist einen Antrag ab, den create zugelassen haette.
      former_club_id = player.home_club_entry&.dig('club_id')
      return no_home_club_response unless former_club_id

      former_club = Club.find_by(id: former_club_id)
      return former_club_missing_response unless former_club

      requesting_club_id = params[:requesting_club_id].to_i
      if ph[:vm].present? && !may_act_for_club?(ph, requesting_club_id, former_club)
        return render json: { error: 'Nicht berechtigt fuer diesen Verein' }, status: :forbidden
      end

      if requesting_club_id > 0
        # Dieselbe Auskunft wie in create, sonst meldet die Suche einen Treffer und
        # der Antrag faellt gleich danach auf 422 (api#512).
        if Club.find_by(id: requesting_club_id)&.deactivated_at.present?
          return deactivated_requesting_club_response
        end

        if former_club_id == requesting_club_id
          return render json: { error: 'Spieler ist bereits in diesem Verein' }, status: :unprocessable_entity
        end
      end

      # Die Suche kennt die Antragsart noch nicht -- die Maske laesst sie erst am
      # gefundenen Spieler waehlen. Sie prueft deshalb beide und gibt das
      # Ergebnis mit: Die Maske schaltet die gesperrte Auswahl ab und nennt den
      # Grund, statt den Treffer zu verschweigen und die Absage erst in #create
      # zu bringen.
      #
      # Abgewiesen wird nur, wenn KEINE der beiden Arten mehr moeglich ist --
      # sonst nimmt die Suche einen Antrag vorweg, den #create zulassen wuerde.
      blocked = request_block_reasons(player, requesting_club_id, admin: ph[:admin].present?)
      if blocked.keys.sort == %w[release transfer]
        return render json: { error: combined_block_error(blocked) }, status: :unprocessable_entity
      end

      # Zuletzt, anders als die uebrigen Datenpruefungen: Die Erreichbarkeit
      # entscheidet nichts ueber die Zustaendigkeit, sie darf also hinter der
      # Rechtepruefung stehen -- und muss es, weil die Meldung den abgebenden
      # Verein beim Namen nennt. Vor der Rechtepruefung erfuehre die
      # Vereinsmanagerin eines fremden Vereins den Heimatverein der Person.
      if unreachable_former_club?(ph, former_club)
        return unreachable_former_club_response(former_club)
      end

      # Die Arten UND die Begruendungen: Die Maske schaltet die gesperrte Auswahl
      # ab und nennt den Grund. Ohne den Grund wuerde sie „laufender Antrag"
      # behaupten, wo die Transfersperrfrist laeuft -- zwei verschiedene
      # Sachverhalte mit verschiedenen Folgen (annullieren lassen vs. warten).
      render json: { player: player.search_hash,
                     blocked_request_types: blocked.keys,
                     blocked_request_reasons: blocked }
    end

    def show
      tr = find_transfer_request
      return unless tr

      unless transfer_visible?(tr)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      render_transfer_request(tr)
    end

    def create
      ph = current_user.permission_hash
      return render json: { error: 'Nicht berechtigt' }, status: :forbidden unless ph[:vm].present? || ph[:admin].present?

      player = Player.find_by(id: params[:player_id])
      return render json: { error: 'Spieler nicht gefunden' }, status: :not_found unless player

      return merged_player_response if player.merged_into_id.present?

      # Ohne E-Mail-Adresse kann der Spieler den Transfer später nicht bestätigen,
      # daher den Antrag gar nicht erst starten (gleiche Meldung wie in approve_club).
      unless player.email.present?
        return render json: {
          error: 'Für das Spielerprofil ist keine E-Mailadresse hinterlegt. Bitte den aktuellen Verein oder die zuständige SBK kontaktieren.'
        }, status: :unprocessable_entity
      end

      # Player#home_club_entry ist die eine Quelle: Diese Stelle las frueher den ERSTEN
      # offenen Heimat-Eintrag, waehrend Player#home_club den LETZTEN nimmt. Bei zwei
      # offenen Eintraegen meinten beide verschiedene Vereine, und der Antrag ging an den
      # falschen abgebenden Verein zur Genehmigung.
      #
      # Steht wie in #search_player vor der Rechtepruefung: Der abgebende Verein
      # entscheidet ueber die Zustaendigkeit, ohne ihn gibt es keine zu pruefen,
      # und ein Datenproblem soll nicht als Rechteproblem herauskommen.
      former_club_id = player.home_club_entry&.dig('club_id')
      return no_home_club_response unless former_club_id

      former_club = Club.find_by(id: former_club_id)
      return former_club_missing_response unless former_club

      requesting_club_id = params[:requesting_club_id].to_i
      if ph[:vm].present? && !may_act_for_club?(ph, requesting_club_id, former_club)
        return render json: { error: 'Nicht berechtigt fuer diesen Verein' }, status: :forbidden
      end

      requesting_club = Club.find_by(id: requesting_club_id)
      return render json: { error: 'Verein nicht gefunden' }, status: :not_found unless requesting_club
      return deactivated_requesting_club_response if requesting_club.deactivated_at.present?

      # Die Antragsart wird hier gelesen und nicht erst unten beim Wunschdatum:
      # Der Riegel gleich darunter greift je Art verschieden.
      request_type = params[:request_type].to_s == 'release' ? 'release' : 'transfer'

      # Ein Riegel fuer beide Sperrgruende (laufender Antrag, Transfersperrfrist),
      # damit #create und #search_player nicht auseinanderlaufen: Was die Maske
      # abschaltet, weist #create ab, und mit demselben Wortlaut.
      blocked_reason = request_block_reasons(player, requesting_club_id, admin: ph[:admin].present?)[request_type]
      if blocked_reason
        return render json: { error: blocked_reason }, status: :unprocessable_entity
      end

      if former_club_id == requesting_club_id
        return render json: { error: 'Spieler ist bereits in diesem Verein' }, status: :unprocessable_entity
      end

      # Nach den uebrigen Absagen, nicht davor: Ein laufender Antrag und „ist
      # schon in diesem Verein" sind die naeherliegenden Gruende, und wer
      # stattdessen die Auskunft ueber fehlende Stammdaten bekommt, geht wegen
      # der Stammdaten zur SBK, obwohl sein Antrag laengst laeuft. Ausserdem
      # nennt die Meldung den abgebenden Verein beim Namen, das gehoert hinter
      # die Rechtepruefung.
      if unreachable_former_club?(ph, former_club)
        return unreachable_former_club_response(former_club)
      end

      effective_date = nil
      if request_type == 'transfer' && params[:effective_date].present?
        begin
          effective_date = Date.parse(params[:effective_date].to_s)
          min_days = Setting.deadline('transfer_min_desired_days')
          if effective_date < Setting.berlin_today + min_days
            return render json: { error: "Wunschdatum muss mindestens #{min_days} Tage in der Zukunft liegen" },
                          status: :unprocessable_entity
          end
        rescue ArgumentError
          return render json: { error: 'Ungültiges Datum' }, status: :unprocessable_entity
        end
      end

      tr = TransferRequest.new(
        player_id: player.id,
        requesting_club_id: requesting_club_id,
        former_club_id: former_club_id,
        status: 'pending_club',
        created_by: current_user.id,
        season_id: Setting.current_season_id,
        effective_date:,
        request_type:
      )

      if tr.save
        TransferRequestMailer.new_request_to_former_club(tr).deliver_later
        render_transfer_request(tr, status: :created)
      else
        render json: { errors: tr.errors.full_messages }, status: :unprocessable_entity
      end
    rescue ActiveRecord::RecordNotUnique
      # Der Riegel oben und das INSERT sind nicht atomar; der eigentliche
      # Waechter sind die partiellen Unique-Indizes. Ein Doppelklick oder zwei
      # Vereinsmanager desselben Vereins gleichzeitig kamen sonst beide durch
      # die Pruefung, und der zweite bekam einen 500 statt der Absage, die es
      # hier schon gibt (wie in #direct_assign).
      render json: { error: active_request_error(request_type) }, status: :unprocessable_entity
    end

    def approve_club
      tr = find_transfer_request
      return unless tr

      unless tr.status == 'pending_club'
        return render json: { error: 'Ungültiger Status fuer diese Aktion' }, status: :unprocessable_entity
      end

      ph = current_user.permission_hash
      unless ph[:admin].present? || ph[:vm]&.include?(tr.former_club_id)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      # Auch mitten in der Kette: Sonst arbeitet der abgebende Verein einen
      # Antrag ab, der bei approve_lv garantiert abgewiesen wird, und der
      # Spieler bekommt eine Bestaetigungsmail dafuer.
      return deactivated_requesting_club_response if tr.requesting_club.deactivated_at.present?

      unless tr.player.email.present?
        return render json: {
          error: 'Für das Spielerprofil ist keine E-Mailadresse hinterlegt. Bitte den aktuellen Verein oder die zuständige SBK kontaktieren.'
        }, status: :unprocessable_entity
      end

      tr.update!(
        status: 'pending_player',
        approved_by_club_user_id: current_user.id,
        club_approved_at: Time.current
      )

      TransferRequestMailer.player_confirmation_request(tr).deliver_later

      render_transfer_request(tr)
    end

    # Bestaetigungsmail an die Person erneut senden (#916). approve_club reiht sie per
    # deliver_later ein. Scheitert der Versand endgueltig (M365-Ausfall im November 2026:
    # RetryingMailDeliveryJob ueberbrueckt mit fuenf Versuchen knapp eine Minute), steht der
    # Antrag auf „wartet auf Spieler*in", die Person hat keinen Link, und im E-Mail-Log
    # steht nichts. Bisher half nur ein Runner-Skript.
    #
    # Die Mail traegt einen NEUEN Link, der vorherige wird damit ungueltig: In der
    # Datenbank steht nur der Digest, den alten Klartext kennt niemand mehr. deliver_now
    # statt deliver_later, damit ein Fehler in der Antwort steht statt still in Sentry.
    # Berechtigt sind Admin, die zustaendige SBK (wie approve_lv) und die VM beider Vereine.
    def resend_player_confirmation
      tr = find_transfer_request
      return unless tr

      ph = current_user.permission_hash
      unless ph[:admin].present? || lv_authorized?(ph, tr) ||
             ph[:vm]&.include?(tr.former_club_id) || ph[:vm]&.include?(tr.requesting_club_id)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      error = resend_player_confirmation_error(tr)
      return render json: { error: }, status: :unprocessable_entity if error

      # Drossel je Antrag: Der Knopf ist sonst nach jeder Antwort sofort wieder frei,
      # und jeder Klick schickt der Person eine Mail.
      if tr.player_confirmation_resent_at && tr.player_confirmation_resent_at > RESEND_COOLDOWN.ago
        return render json: { error: 'Die Bestätigungsmail wurde gerade erst erneut gesendet. ' \
                                     "Bitte frühestens nach #{RESEND_COOLDOWN.in_minutes.to_i} Minuten noch einmal." },
                      status: :too_many_requests
      end

      # Der Mailer schreibt beim Rendern den Digest des neuen Links, zugestellt wird
      # erst danach. Scheitert die Zustellung, bekommt die Person keinen neuen Link;
      # dann muss der alte weiter gelten und nicht ins Leere laufen.
      previous_digest = tr.player_confirmation_token_digest
      begin
        TransferRequestMailer.player_confirmation_request(tr).deliver_now
      rescue GraphMail::AmbiguousError
        # Die Mail mit dem NEUEN Link kann angekommen sein. Der neue Digest
        # bleibt deshalb stehen, und die Drossel greift wie nach einem
        # Versand, sonst ginge mit dem nächsten Klick eine zweite Mail raus
        # und der Link der ersten wäre tot. Gemeldet hat die Delivery Method.
        # update_columns: Eine fremde Validierung darf die Drossel nicht verhindern.
        tr.update_columns(player_confirmation_resent_at: Time.current, player_confirmation_resent_by: current_user.id)
        return render json: { error: 'Unklar, ob die E-Mail angekommen ist. Bitte bei der Person nachfragen, ' \
                                     'bevor du sie erneut sendest: Ein neuer Versand macht den Link ungültig.' },
                      status: :bad_gateway
      rescue StandardError => e
        tr.update_columns(player_confirmation_token_digest: previous_digest)
        Sentry.capture_exception(e) if defined?(Sentry)
        return render json: { error: 'Die E-Mail konnte nicht versendet werden. Bitte später erneut versuchen.' },
                      status: :bad_gateway
      end

      tr.update!(player_confirmation_resent_at: Time.current, player_confirmation_resent_by: current_user.id)
      render_transfer_request(tr)
    end

    def reject_club
      tr = find_transfer_request
      return unless tr

      unless tr.status == 'pending_club'
        return render json: { error: 'Ungültiger Status fuer diese Aktion' }, status: :unprocessable_entity
      end

      ph = current_user.permission_hash
      unless ph[:admin].present? || ph[:vm]&.include?(tr.former_club_id)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      reason = params[:rejection_reason]&.strip
      if reason.blank?
        return render json: { error: 'Begruendung ist erforderlich' }, status: :unprocessable_entity
      end

      tr.update!(
        status: 'rejected_by_club',
        rejected_by: current_user.id,
        rejected_at: Time.current,
        rejection_reason: reason,
        player_confirmation_token_digest: nil
      )

      TransferRequestMailer.rejected_notification(tr).deliver_later
      render_transfer_request(tr)
    end

    def approve_lv
      tr = find_transfer_request
      return unless tr

      unless tr.status == 'pending_lv'
        return render json: { error: 'Ungültiger Status fuer diese Aktion' }, status: :unprocessable_entity
      end

      ph = current_user.permission_hash
      unless ph[:admin].present? || lv_authorized?(ph, tr)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      return merged_player_response if tr.player.merged_into_id.present?

      # Auch die Freigabe legt eine Mitgliedschaft im aufnehmenden Verein an
      # (execute_release! über add_secondary_club_membership!), der Riegel sitzt
      # deshalb vor der Verzweigung.
      return deactivated_requesting_club_response if tr.requesting_club.deactivated_at.present?

      # Vollzugsdatum: Wunschdatum, bei einem Antrag aus dem Fenster 01.05.–31.07.
      # frühestens der 01.08. (§ 7.24.a LZO, api#891).
      due = tr.request_type == 'release' ? nil : tr.binding_effective_date

      if tr.request_type == 'release'
        tr.execute_release!(current_user.id)
      elsif due.nil?
        tr.execute_transfer!(current_user.id)
      else
        tr.update!(
          status: 'scheduled',
          effective_date: due,
          approved_by_lv_user_id: current_user.id,
          lv_approved_at: Time.current
        )
        # Der einzige Genehmigungsweg, der bis hierher stumm blieb: Die beiden
        # Zweige darueber vollziehen sofort und verschicken dabei
        # `transfer_completed`, dieser plant nur -- und teilte den Termin
        # niemandem mit. Beide Vereine planen an diesem Datum ihre
        # Mannschaften.
        TransferRequestMailer.deliver_to_all_audiences(:transfer_scheduled, tr)
      end

      render_transfer_request(tr)
    end

    def revoke
      tr = find_transfer_request
      return unless tr

      unless tr.request_type == 'release'
        return render json: { error: 'Nur Freigaben koennen zurueckgezogen werden' }, status: :unprocessable_entity
      end

      unless tr.status == 'approved'
        return render json: { error: 'Ungültiger Status fuer diese Aktion' }, status: :unprocessable_entity
      end

      ph = current_user.permission_hash
      unless ph[:admin].present? || lv_authorized?(ph, tr)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      reason = params[:revocation_reason]&.strip
      if reason.blank?
        return render json: { error: 'Begruendung ist erforderlich' }, status: :unprocessable_entity
      end

      tr.revoke_release!(current_user.id, reason)
      render_transfer_request(tr)
    end

    def execute
      tr = find_transfer_request
      return unless tr

      unless tr.status == 'scheduled'
        return render json: { error: 'Ungültiger Status fuer diese Aktion' }, status: :unprocessable_entity
      end

      ph = current_user.permission_hash
      unless ph[:admin].present? || lv_authorized?(ph, tr)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      if tr.effective_date.present? && tr.effective_date > TransferRequest.today
        return render json: { error: "Transfer wird erst am #{tr.effective_date.strftime('%d.%m.%Y')} wirksam" }, status: :unprocessable_entity
      end

      return merged_player_response if tr.player.merged_into_id.present?
      return deactivated_requesting_club_response if tr.requesting_club.deactivated_at.present?

      tr.execute_transfer!(current_user.id)
      render_transfer_request(tr)
    end

    def reject_lv
      tr = find_transfer_request
      return unless tr

      unless tr.status == 'pending_lv'
        return render json: { error: 'Ungültiger Status fuer diese Aktion' }, status: :unprocessable_entity
      end

      ph = current_user.permission_hash
      unless ph[:admin].present? || lv_authorized?(ph, tr)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      reason = params[:rejection_reason]&.strip
      if reason.blank?
        return render json: { error: 'Begruendung ist erforderlich' }, status: :unprocessable_entity
      end

      tr.update!(
        status: 'rejected_by_lv',
        rejected_by: current_user.id,
        rejected_at: Time.current,
        rejection_reason: reason,
        player_confirmation_token_digest: nil
      )

      TransferRequestMailer.rejected_notification(tr).deliver_later
      render_transfer_request(tr)
    end

    def withdraw
      tr = find_transfer_request
      return unless tr

      unless %w[pending_club pending_player pending_lv].include?(tr.status)
        return render json: { error: 'Ungültiger Status fuer diese Aktion' }, status: :unprocessable_entity
      end

      ph = current_user.permission_hash
      unless ph[:admin].present? || ph[:vm]&.include?(tr.requesting_club_id)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      tr.update!(status: 'withdrawn', withdrawn_by: current_user.id, withdrawn_at: Time.current,
                 player_confirmation_token_digest: nil)
      render_transfer_request(tr)
    end

    # Die Zustimmung der Person laeuft ueber den Link in ihrer Mail, ohne
    # Anmeldung. Mail-Scanner und Link-Vorschauen rufen solche Links vorab ab;
    # ein GET darf deshalb nichts entscheiden. Er zeigt nur, POST wirkt (wie
    # beim Abholen eines API-Keys, ApiKeyApplicationsController).
    #
    # GET player_approve / player_reject: die Links aus bereits verschickten
    # Mails. Sie leiten nur noch auf die Bestaetigungsseite weiter, die die
    # Entscheidung mit einem Klick abfragt. Das Token reist dabei in der URL
    # mit (anders geht es bei einem Altlink nicht), die Seite nimmt es sofort
    # aus der Adresszeile.
    def player_approve
      redirect_to_player_confirmation_page('approve')
    end

    def player_reject
      redirect_to_player_confirmation_page('reject')
    end

    # GET /api/v2/admin/transfer_requests/player_confirmation?token=X
    # Vorschau fuer die Bestaetigungsseite: worum es geht und ob noch eine
    # Entscheidung aussteht. Bewusst knapp, ohne Geburtsdatum und Adressen.
    def player_confirmation_preview
      tr = TransferRequest.find_by_player_confirmation_token(params[:token])
      return render json: { result: 'error' }, status: :not_found unless tr

      render json: {
        state: player_confirmation_state(tr),
        request_type: tr.request_type,
        player_first_name: tr.player.first_name,
        former_club_name: tr.former_club.name,
        requesting_club_name: tr.requesting_club.name,
        effective_date: tr.effective_date&.iso8601
      }
    end

    # POST /api/v2/admin/transfer_requests/player_confirmation
    # Body: { token:, decision: 'approve' | 'reject' }. Antwortet mit dem
    # Ergebniscode, den die Bestaetigungsseite kennt (`result`).
    def player_confirmation
      decision = params[:decision].to_s
      unless decision.in?(%w[approve reject])
        return render json: { result: 'error' }, status: :unprocessable_entity
      end

      tr = TransferRequest.find_by_player_confirmation_token(params[:token])
      return render json: { result: 'error' }, status: :not_found unless tr

      decision == 'approve' ? confirm_by_player(tr) : reject_by_player(tr)
    end

    # POST /api/v2/admin/transfer_requests/direct_assign
    # SBK/Admin weist einen Spieler direkt einem anderen Verein zu (ohne den
    # mehrstufigen Genehmigungsprozess). Es entsteht ein TransferRequest
    # (direct: true), der sofort vollzogen wird und in der Liste erscheint.
    #
    # Mit `effective_date` in der Zukunft wird er stattdessen geplant (Status
    # `scheduled`, wie ein vom LV genehmigter Antrag mit Wunschdatum) und von
    # `rake transfers:execute_scheduled` am Wunschdatum vollzogen. Anders als
    # im Antrag des Vereins (#create) gilt keine Mindestfrist von 7 Tagen: Die
    # Direktzuweisung ist der Weg fuer Sonderfaelle, und der Verband setzt den
    # Termin selbst. Heute oder leer vollzieht sofort, ein vergangenes Datum
    # wird abgewiesen statt still als "sofort" gelesen.
    def direct_assign
      ph = current_user.permission_hash
      unless ph[:admin].present? || ph[:sbk].present?
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      effective_date = nil
      if params[:effective_date].present?
        begin
          effective_date = Date.iso8601(params[:effective_date].to_s)
        rescue ArgumentError
          return render json: { error: 'Ungültiges Datum' }, status: :unprocessable_entity
        end
        if effective_date < TransferRequest.today
          return render json: { error: 'Wunschdatum darf nicht in der Vergangenheit liegen' },
                        status: :unprocessable_entity
        end
        effective_date = nil if effective_date == TransferRequest.today
      end

      player = Player.find_by(id: params[:player_id])
      return render json: { error: 'Spieler nicht gefunden' }, status: :not_found unless player

      return merged_player_response if player.merged_into_id.present?

      requesting_club = Club.find_by(id: params[:requesting_club_id].to_i)
      return render json: { error: 'Verein nicht gefunden' }, status: :not_found unless requesting_club

      return deactivated_requesting_club_response if requesting_club.deactivated_at.present?

      # Player#home_club_entry ist die eine Quelle: Diese Stelle las frueher den ERSTEN
      # offenen Heimat-Eintrag, waehrend Player#home_club den LETZTEN nimmt. Bei zwei
      # offenen Eintraegen meinten beide verschiedene Vereine, und der Antrag ging an den
      # falschen abgebenden Verein zur Genehmigung.
      former_club_id = player.home_club_entry&.dig('club_id')
      return no_home_club_response unless former_club_id

      former_club = Club.find_by(id: former_club_id)
      return former_club_missing_response unless former_club

      if former_club_id == requesting_club.id
        return render json: { error: 'Spieler ist bereits in diesem Verein' }, status: :unprocessable_entity
      end

      unless sbk_may_assign?(ph, former_club)
        return render json: { error: 'Nicht berechtigt (abgebender Verein liegt außerhalb des eigenen Landesverbands).' },
                      status: :forbidden
      end

      # Nur laufende TRANSFERS sperren die Direktzuweisung: Sie ist selbst ein
      # Transfer. Laufende Freigaben stehen ihr nicht entgegen, sie enden mit dem
      # Vollzug (TransferRequest#annul_pending_releases!).
      if TransferRequest.active_transfers.where(player_id: player.id).exists?
        return render json: { error: 'Für diesen Spieler ist bereits ein Transfer aktiv. Bitte zuerst annullieren.' },
                      status: :unprocessable_entity
      end

      if effective_date
        tr = TransferRequest.create!(
          player_id: player.id,
          requesting_club_id: requesting_club.id,
          former_club_id: former_club_id,
          status: 'scheduled',
          direct: true,
          created_by: current_user.id,
          approved_by_lv_user_id: current_user.id,
          lv_approved_at: Time.current,
          season_id: Setting.current_season_id,
          effective_date:,
          request_type: 'transfer'
        )
        # Wie approve_lv beim Planen: Beide Vereine planen an diesem Datum ihre
        # Mannschaften und erfuehren den Termin sonst erst mit dem Vollzug.
        TransferRequestMailer.deliver_to_all_audiences(:transfer_scheduled, tr)
        return render_transfer_request(tr, status: :created)
      end

      tr = nil
      # create! und execute_transfer! atomar klammern: andernfalls bleibt die
      # committete pending_lv-Zeile stehen, wenn execute_transfer! danach noch
      # scheitert, und blockiert via active-Guard jeden Retry.
      TransferRequest.transaction do
        tr = TransferRequest.create!(
          player_id: player.id,
          requesting_club_id: requesting_club.id,
          former_club_id: former_club_id,
          status: 'pending_lv',
          direct: true,
          created_by: current_user.id,
          season_id: Setting.current_season_id,
          request_type: 'transfer'
        )
        tr.execute_transfer!(current_user.id)
      end

      render_transfer_request(tr, status: :created)
    rescue ActiveRecord::RecordNotUnique
      render json: { error: 'Für diesen Spieler ist bereits ein Transfer aktiv. Bitte zuerst annullieren.' },
             status: :unprocessable_entity
    rescue ActiveRecord::RecordInvalid => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # PATCH /api/v2/admin/transfer_requests/:id/cancel
    # SBK/Admin annulliert einen laufenden (noch nicht abgeschlossenen) Transfer.
    def cancel
      tr = find_transfer_request
      return unless tr

      unless %w[pending_club pending_player pending_lv scheduled].include?(tr.status)
        return render json: { error: 'Nur laufende Transfers können annulliert werden' }, status: :unprocessable_entity
      end

      ph = current_user.permission_hash
      unless ph[:admin].present? || lv_authorized?(ph, tr)
        return render json: { error: 'Nicht berechtigt' }, status: :forbidden
      end

      tr.update!(status: 'withdrawn', withdrawn_by: current_user.id, withdrawn_at: Time.current,
                 player_confirmation_token_digest: nil)
      render_transfer_request(tr)
    end

    private

    def redirect_to_player_confirmation_page(decision)
      base_url = "#{FrontendUrl.base}/transfer-bestaetigung"
      token = params[:token]
      unless token.is_a?(String) && token.present?
        return redirect_to "#{base_url}?result=error", allow_other_host: true
      end

      redirect_to TransferRequest.player_confirmation_url(token, decision), allow_other_host: true
    end

    def player_confirmation_state(transfer_request)
      case transfer_request.status
      when 'pending_player' then 'pending'
      when 'pending_lv', 'scheduled', 'approved' then 'already_approved'
      when 'rejected_by_player' then 'already_rejected'
      else 'error'
      end
    end

    # Status unter der Zeilensperre lesen UND schreiben, wie #expire! und
    # .end_for_deactivated_club: Der Antrag hat inzwischen vier fremde
    # Schreiber (Fristablauf, Vereinsdeaktivierung, Annullierung durch die
    # SBK und seit den parallelen Freigaben auch der Vollzug eines Transfers,
    # TransferRequest#annul_pending_releases!). Ohne die Sperre schrieb dieser
    # Aufruf `pending_lv` in eine gerade annullierte Zeile zurueck -- der
    # Vorgang waere wieder aktiv, trueg aber `withdrawn_at`, kein Konto und
    # keinen Token mehr.
    def confirm_by_player(transfer_request)
      status_before, updated = decide_by_player(transfer_request) do
        transfer_request.update!(status: 'pending_lv', player_approved_at: Time.current)
      end

      unless updated
        result = status_before.in?(%w[pending_lv scheduled approved]) ? 'already_approved' : 'error'
        return render json: { result: }, status: :conflict
      end

      TransferRequestMailer.pending_lv_notification(transfer_request).deliver_later
      TransferRequestMailer.deliver_to_all_audiences(:clubs_informed_lv_pending, transfer_request)
      render json: { result: 'approved' }
    end

    # Dieselbe Sperre wie in #confirm_by_player, aus demselben Grund.
    def reject_by_player(transfer_request)
      status_before, updated = decide_by_player(transfer_request) do
        transfer_request.update!(status: 'rejected_by_player', player_rejected_at: Time.current,
                                 player_confirmation_token_digest: nil)
      end

      unless updated
        result = status_before == 'rejected_by_player' ? 'already_rejected' : 'error'
        return render json: { result: }, status: :conflict
      end

      TransferRequestMailer.player_rejected_clubs_notification(transfer_request).deliver_later
      render json: { result: 'rejected' }
    end

    # Fuehrt den Block nur aus, wenn der Antrag unter der Sperre noch auf die
    # Person wartet. Liefert den Status davor und ob geschrieben wurde.
    def decide_by_player(transfer_request)
      TransferRequest.transaction do
        transfer_request.lock!
        status_before = transfer_request.status
        next [status_before, false] unless status_before == 'pending_player'

        yield
        [status_before, true]
      end
    end

    # Welche Antragsarten sind fuer diesen Spieler gerade gesperrt?
    #
    # Transfer: hoechstens einer je Spieler. Ein Spieler wechselt nicht in zwei
    # Vereine, und der zweite Antrag entwertete die Lizenzen des ersten.
    #
    # Freigabe: hoechstens eine je Spieler UND Zielverein. Mehrere Freigaben auf
    # verschiedene Vereine sind der Regelfall und dieser Riegel deshalb kein
    # Verbot, sondern nur die Absage an das Duplikat -- ein zweiter Antrag auf
    # denselben Verein liefe folgenlos auf "approved", weil
    # add_secondary_club_membership! die bestehende Mitgliedschaft erkennt.
    #
    # Ueber Kreuz sperrt nichts: Ein laufender Transfer haelt eine Freigabe
    # nicht auf und umgekehrt. Wird der Transfer vollzogen, enden die offenen
    # Freigaben mit ihm (TransferRequest#annul_pending_releases!) -- das ist der
    # Grund, warum sie hier durchgelassen werden koennen.
    #
    # Ohne aufnehmenden Verein (Suche mit requesting_club_id 0) ist die
    # Freigabe-Regel nicht auswertbar, sie gilt dann als offen: Die Absage
    # gehoert an die Stelle, die den Verein kennt, und das ist #create.
    def request_block_reasons(player, requesting_club_id, admin: false)
      active = TransferRequest.active.where(player_id: player.id)
      reasons = {}

      if active.where(request_type: 'transfer').exists?
        reasons['transfer'] = active_request_error('transfer')
      elsif (lock_reason = transfer_lock_reason(player))
        reasons['transfer'] = lock_reason
      elsif !admin && (period_reason = transfer_period_reason)
        reasons['transfer'] = period_reason
      end

      if requesting_club_id.to_i.positive? &&
         active.where(request_type: 'release', requesting_club_id: requesting_club_id).exists?
        reasons['release'] = active_request_error('release')
      end

      reasons
    end

    # Transferperiode (SPO § 2, api#1062): Transferanträge nur vom 01.05. bis 15.01.,
    # geprüft als Sperrfenster nach Kalenderdatum in deutscher Zeit. Freigaben sind
    # ausgenommen, die Direktzuweisung ist ein eigener Weg, und der Admin darf
    # übergehen (der Aufrufer reicht `admin:` durch).
    def transfer_period_reason
      return nil unless Setting.transfer_period_closed?

      start_md = Setting.deadline('transfer_period_start').split('-').reverse.join('.')
      "Die Transferperiode endet am #{Setting.deadline_label('transfer_period_end')}. " \
        "Ein Transferantrag ist erst wieder ab dem #{start_md}. möglich. Freigaben sind weiterhin möglich."
    end

    # Transfersperrfrist: nach einem erfolgreich abgeschlossenen Transfer ist
    # für den Spieler TransferRequest.lock_period lang kein neuer Transferantrag
    # möglich. Maßgeblich ist der tatsächliche Abschlusszeitpunkt
    # (Transfer.created_at), nicht das LV-Genehmigungsdatum – relevant bei
    # geplanten Transfers mit Wunschdatum. Freigaben sind nicht betroffen.
    #
    # Steht in `request_block_reasons` und nicht mehr allein in #create: Die
    # Maske fragte sonst einen Spieler ab, bekam „nichts gesperrt" und brachte
    # die Absage erst nach dem Ausfüllen -- genau das, was die Auskunft der
    # Suche vermeiden soll.
    def transfer_lock_reason(player)
      last_transfer = Transfer.where(player_id: player.id)
                              .where('created_at > ?', TransferRequest.lock_period.ago)
                              .order(created_at: :desc)
                              .first
      return nil unless last_transfer

      lock_until = last_transfer.created_at + TransferRequest.lock_period
      "Für diesen Spieler wurde am #{last_transfer.created_at.strftime('%d.%m.%Y')} ein Transfer " \
        "abgeschlossen. Ein neuer Transferantrag ist erst ab dem #{lock_until.strftime('%d.%m.%Y')} " \
        "möglich (Transfersperrfrist von #{Setting.deadline('transfer_lock_weeks')} Wochen)."
    end

    # Der Wortlaut des Transferfalls bleibt unveraendert: Er steht so in der
    # Maske und in den Tests, die die Reihenfolge der Absagen festhalten.
    # Beide Gruende in einem Satzpaar, wenn gar nichts mehr geht. Die
    # Einzelmeldungen enden nicht einheitlich auf einen Punkt (die
    # Sperrfrist-Auskunft tut es, die Riegel-Meldungen nicht), deshalb wird er
    # hier vereinheitlicht statt doppelt gesetzt.
    def combined_block_error(reasons)
      reasons.values.map { |reason| "#{reason.sub(/[.\s]*\z/, '')}." }.join(' ')
    end

    def active_request_error(request_type)
      if request_type == 'release'
        'Fuer diesen Spieler ist bereits ein Freigabeantrag fuer diesen Verein aktiv'
      else
        'Fuer diesen Spieler ist bereits ein Transferantrag aktiv'
      end
    end

    # Nicht `deactivated_at`: Eine Deaktivierung ist die Kennzeichnung des
    # abgebenden Vereins und kein Transferhindernis. Eine zusammengefuehrte
    # Dublette dagegen ist durch den Master ersetzt.
    #
    # Geprüft nicht nur beim Anlegen, sondern auch beim Genehmigen und
    # Vollziehen (api#486): Der Merge kann mitten im Verfahren passieren, und
    # seit `clear_deactivation` die Kennzeichnung stehen lässt, entwertete
    # `execute_transfer!` sonst die Lizenzen des abgebenden Vereins und schriebe
    # eine Zugehörigkeit, die niemand mehr zu sehen bekommt.
    def merged_player_response
      render json: { error: 'Dieses Profil wurde mit einem anderen zusammengeführt und kann nicht transferiert werden' },
             status: :unprocessable_entity
    end

    # Der abgebende Verein darf deaktiviert sein (ein aufgelöster Verein gibt
    # seine Spieler ja gerade ab), der aufnehmende nicht: Er soll keine neuen
    # Mitglieder mehr bekommen. Die Auswahlmaske bietet ihn nicht an, ein
    # direkter Aufruf käme sonst aber durch.
    #
    # Geprüft an jedem Schritt, weil der mehrstufige Prozess über Tage läuft und
    # die Deaktivierung dazwischen fallen kann (api#512): bei der Suche und beim
    # Anlegen, damit der Antrag gar nicht erst entsteht, bei der Vereinsfreigabe,
    # damit niemand einen aussichtslosen Antrag abarbeitet, und beim Genehmigen
    # und Vollziehen, damit sie in jedem Fall greift. Die Direktzuweisung nutzt
    # dieselbe Meldung, damit es eine Begründung bleibt.
    #
    # Nicht geprüft wird in #player_confirmation: Der Spieler bestätigt dort
    # über einen Mail-Link ohne Anmeldung. Der Riegel bei #approve_lv greift
    # danach.
    #
    # Bewusst hier und nicht in TransferRequest#execute_transfer!: Ein `raise`
    # dort wäre die eine Quelle, ließe #approve_lv und #execute aber in einen
    # 500 laufen, weil nur #direct_assign ein `rescue ActiveRecord::RecordInvalid`
    # hat.
    def deactivated_requesting_club_response
      render json: { error: 'Der aufnehmende Verein ist deaktiviert' }, status: :unprocessable_entity
    end

    # Kein offener Heimat-Eintrag heisst: kein abgebender Verein, kein Transfer.
    # Ein Datenproblem, kein Rechteproblem, der Wortlaut zeigt deshalb auf die
    # Mitgliedschaft und nicht auf die Rolle. Suche, Antrag und Direktzuweisung
    # teilen ihn sich, damit die drei Schritte nicht verschiedene Gruende fuer
    # denselben Zustand nennen.
    def no_home_club_response
      render json: { error: 'Spieler hat keinen aktiven Heimverein' }, status: :unprocessable_entity
    end

    # Der Heimat-Eintrag zeigt auf einen Verein, den es nicht mehr gibt. Ebenfalls
    # ein Datenfehler, und ebenfalls in allen drei Schritten derselbe.
    def former_club_missing_response
      render json: { error: 'Abgebender Verein nicht gefunden' }, status: :not_found
    end

    # Der abgebende Verein hat weder Postfach noch Vereinsmanager (api#581): Die
    # erste Mail des Verfahrens (`new_request_to_former_club`) hat keinen
    # Empfaenger und bricht still ab, und `approve_club`/`reject_club` verlangen
    # die VM-Rolle dieses Vereins. Der Antrag bliebe in `pending_club` liegen,
    # liefe erst nach `EXPIRE_AFTER_DAYS` auf `expired` und sperrte bis dahin
    # jeden weiteren Antrag derselben Art (seit der Aufteilung des Unique-Index:
    # Transfers untereinander, Freigaben je Zielverein). Dieselbe Art
    # gestrandeter Antrag wie beim deaktivierten aufnehmenden Verein (api#512,
    # api#528).
    #
    # Ein Datenproblem, kein Rechteproblem: Der Wortlaut zeigt deshalb auf die
    # fehlenden Stammdaten und nennt den Verein beim Namen, damit die
    # beantragende Person weiss, wen die SBK zu ergaenzen hat.
    #
    # Nicht in #direct_assign geprueft: Die Direktzuweisung durch den Verband
    # kennt keinen `pending_club`-Schritt, sie braucht den abgebenden Verein
    # also nicht zum Handeln. Sie ist damit der Weg, der auch fuer einen Verein
    # ohne gepflegte Stammdaten bleibt.

    # Trifft der Riegel diesen Aufrufer? Nur den, der den `pending_club`-Schritt
    # tatsaechlich braucht.
    #
    # Admin und SBK brauchen ihn nicht: Der Admin genehmigt in `approve_club`
    # selbst (dort steht `ph[:admin].present? || ph[:vm]&.include?`), die SBK
    # kann den Antrag annullieren und ueber `#direct_assign` ganz ohne
    # abgebenden Verein zuweisen. Fuer beide ist ein solcher Antrag also kein
    # gestrandeter, und die Absage nahm ihnen genau den Ausweg, auf den die
    # Meldung die Vereinsmanagerin verweist: `#search_player` ist der einzige
    # Weg, auf dem die Direktzuweisungs-Maske ihren Spieler findet
    # (transfer-request-direct.component.ts bricht ohne `foundPlayer` ab), die
    # Rueckfallebene waere damit selbst gesperrt gewesen.
    #
    # Uebrig bleibt der reine Vereinsmanager, und fuer ihn ist der Antrag von
    # der ersten Sekunde an aussichtslos.
    def unreachable_former_club?(permission_hash, former_club)
      return false if permission_hash[:admin].present? || permission_hash[:sbk].present?

      !former_club.reachable_for_requests?
    end

    def unreachable_former_club_response(former_club)
      render json: {
        error: "Für den abgebenden Verein #{former_club.name} ist weder eine Vereins-E-Mailadresse " \
               'hinterlegt noch ein Vereinsmanager benannt. Der Verein kann den Antrag daher nicht ' \
               'bearbeiten. Bitte die zuständige SBK kontaktieren.'
      }, status: :unprocessable_entity
    end

    # Darf der Nutzer für diesen Verein handeln? `club_id` ist an beiden
    # Aufrufstellen der AUFNEHMENDE Verein, `former_club` der abgebende.
    #
    # Die Rollen werden additiv ausgewertet, weil sie verschiedene Fragen
    # beantworten:
    #
    # Für den VM zählt der aufnehmende Verein, und die Bindung an den eigenen
    # ist richtig: Ein Vereinsmanager beantragt nur für sich selbst.
    #
    # Für die SBK gilt daneben die Regel des gesamten Transferverfahrens --
    # zuständig ist der Landesverband des ABGEBENDEN Vereins (api#220,
    # `#sbk_may_assign?`, `#lv_authorized?`). Ohne diesen Zweig prüfte der
    # SBK-Zweig dieselbe `club_id` wie der VM-Zweig, also den aufnehmenden
    # Verein und damit die falsche Seite: Eine SBK, die zusätzlich VM eines
    # Vereins ist, kam für einen Spieler ihres eigenen Spielbetriebs nicht bis
    # zur Direktzuweisung, sobald der aufnehmende Verein in einem anderen
    # Landesverband lag, obwohl `#direct_assign` sie zugelassen hätte. Genau
    # diese Lücke riss api#220 auf, als es `#direct_assign` auf den abgebenden
    # Verein umstellte; der Hinweis aus api#213 („SBK + VM kam so nie bis zum
    # Direkt-Transfer") beschrieb den Stand davor, als `#direct_assign` noch
    # beide Vereine prüfte.
    #
    # Wer neben der VM-Rolle Admin oder SBK ist, wird also nach der stärkeren
    # Rolle beurteilt und nicht von der eigenen schwächeren ausgesperrt.
    #
    # Eine SBK OHNE VM-Rolle erreicht diese Methode gar nicht: An beiden
    # Aufrufstellen steht `ph[:vm].present?` davor. In `#search_player` heißt
    # das, dass für sie überhaupt keine Vereinsbindung greift; in `#create`,
    # dass sie schon an der Rollenprüfung am Methodenanfang scheitert (ein
    # regulärer Antrag kommt vom aufnehmenden Verein, nicht vom Verband).
    #
    # Der bisherige Zweig über den aufnehmenden Verein bleibt daneben stehen:
    # Eine SBK, die einen Verein ihres Spielbetriebs aufnehmen lässt, soll
    # einen Antrag weiterhin für ihn stellen können, auch wenn der Spieler von
    # außerhalb kommt.
    #
    # `former_club` ist Pflicht und nie nil: Beide Aufrufstellen lösen ihn vor
    # der Prüfung auf und beantworten einen fehlenden Heimatverein fachlich
    # (`#no_home_club_response`). Ein Vorgabewert würde eine künftige dritte
    # Aufrufstelle still auf den alten, falschen Zweig zurückfallen lassen.
    def may_act_for_club?(ph, club_id, former_club)
      return true if ph[:admin].present?
      return true if ph[:vm].present? && ph[:vm].include?(club_id)
      return false if ph[:sbk].blank?
      return true if ph[:sbk].include?(0)
      return true if sbk_may_assign?(ph, former_club)

      club = Club.find_by(id: club_id)
      club.present? && ph[:sbk].include?(club.main_game_operation_id)
    end

    # Für die Freigabe zählt wie bei #lv_authorized? nur der Landesverband des
    # abgebenden Vereins (der verliert das Mitglied und muss zustimmen); der
    # aufnehmende Verein kann in jedem anderen Landesverband liegen. Global
    # gescopte SBK (FD) und Admin dürfen ohnehin verbandsübergreifend.
    def sbk_may_assign?(ph, former_club)
      return true if ph[:admin].present?
      return false unless ph[:sbk].present?
      return true if ph[:sbk].include?(0)

      ph[:sbk].include?(former_club.main_game_operation_id)
    end

    def authorize_transfer_access!
      ph = current_user.permission_hash
      return if ph[:admin].present? || ph[:sbk].present? || ph[:vm].present?

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end

    # Einzelabruf spiegelt exakt die Sichtbarkeit aus #index: Admin sieht alles,
    # SBK die Anträge der Vereine im eigenen Spielbetrieb, VM nur Anträge des
    # eigenen (abgebenden oder aufnehmenden) Vereins.
    def transfer_visible?(tr)
      ph = current_user.permission_hash
      return true if ph[:admin].present?

      if ph[:sbk].present?
        return true if ph[:sbk].include?(0)
        return true if derive_club_ids_for_go(ph[:sbk]).include?(tr.former_club_id)
      end

      if ph[:vm].present?
        return true if ph[:vm].include?(tr.requesting_club_id) || ph[:vm].include?(tr.former_club_id)
      end

      false
    end

    # Jede Antwort, die einen einzelnen Vorgang zurueckgibt, traegt am
    # vollzogenen Transfer die Anschriften beider Vereine
    # (TransferRequest#club_address_hashes).
    #
    # Ein gemeinsamer Helfer und nicht nur in `show`: `approve_lv` und `execute`
    # geben den Vorgang zurueck, NACHDEM sie ihn auf `approved` gesetzt haben,
    # und die Detailansicht uebernimmt diese Antwort als neuen Stand. Trug sie
    # die Anschriften nicht, verschwand der Block genau in dem Moment, fuer den
    # er gebaut ist -- der Verband genehmigt, die Rechnung ist faellig, und die
    # Anschrift kam erst nach einem Neuladen von Hand.
    #
    # Kein eigenes Rechte-Gate: Wer den Vorgang sehen oder bewegen darf, ist der
    # zustaendige Landesverband, ein Admin oder ein Vereinsmanager einer der
    # beiden beteiligten Vereine -- genau der Kreis, der die Rechnung stellt
    # oder bekommt.
    def render_transfer_request(transfer_request, status: :ok)
      payload = transfer_request.as_json
      anschriften = transfer_request.club_address_hashes
      payload[:club_addresses] = anschriften if anschriften

      render json: payload, status: status
    end

    # Beide Listen zeigen standardmaessig nur die laufende Saison.
    #
    # Ohne den Filter wuchsen sie unbegrenzt: Weder #index noch #incoming kannte
    # einen Saisonbezug, und der Saisonwechsel fasst `transfer_requests` nicht an
    # (er schreibt nur `current_season_id` in die Einstellungen). Nach dem ersten
    # Wechsel waeren die Vorgaenge der Vorsaison einfach stehen geblieben und die
    # neuen obendrauf -- auf Produktion sind das heute schon 442 Zeilen in einer
    # einzigen Saison.
    #
    # `all_seasons=true` liefert weiterhin alles, und nichts wird geloescht. Das
    # ist keine Bequemlichkeit, sondern Bedingung: Der Landesverband stellt seine
    # Gebuehren fuer erteilte Freigaben am Saisonende, und der Beleg dafuer ist
    # der Vorgang. Wer die Vorsaison abrechnet, braucht sie vollstaendig.
    #
    # `season_id` ist hier eine echte Integer-Spalte -- anders als
    # `leagues.season_id`, das als `character varying` vergleicht und bei einem
    # Bereichsfilter still zu viel trifft.
    def season_scope(scope)
      return scope if ActiveModel::Type::Boolean.new.cast(params[:all_seasons])

      # Offene Vorgaenge bleiben IMMER sichtbar, auch aus einer frueheren
      # Saison. Der Filter zielt auf den wachsenden Altbestand, und der besteht
      # aus abgeschlossenen Vorgaengen -- ein offener will noch etwas von
      # jemandem.
      #
      # `scheduled` ist der Grund, warum das kein Feinschliff ist: Ein Transfer
      # mit Wirksamkeitsdatum wird vom Landesverband genehmigt und wartet dann,
      # `season_id` steht seit der Anlage fest, und `effective_date` hat keine
      # Obergrenze. Faellt so eine Zeile beim Saisonwechsel aus der Liste, ist
      # der "Vollziehen"-Knopf nur noch ueber eine URL erreichbar, auf die
      # nichts verlinkt -- der Wechsel findet nie statt, und `expirable` faengt
      # `scheduled` ausdruecklich nicht ab. Dasselbe gilt fuer die
      # pending-Status, deren Frist an einem Cron haengt, der eingetragen sein
      # muss.
      #
      # Ohne gepflegte Saison waere `.to_i` eine 0 und der Filter liesse nichts
      # uebrig -- eine leere Liste mit 200, die wie "keine Vorgaenge" aussieht.
      # Dann lieber ungefiltert und gemeldet: Zu viel zu zeigen ist hier der
      # harmlosere Fehler.
      saison = Setting.current_season_id.to_i
      if saison.zero?
        Sentry.capture_message('transfer_requests: current_season_id ist nicht gepflegt') if defined?(Sentry)
        return scope
      end

      laufend = scope.where(season_id: saison)
      laufend.or(scope.where(status: TransferRequest::ACTIVE_STATUSES))
    end

    # Bewusster Versatz, den dieser Filter NICHT aufloest: Er misst
    # `season_id`, die bei der Anlage gestempelt und nie fortgeschrieben wird.
    # Die Gebuehrenabrechnung der Landesverbaende misst dagegen
    # `lv_approved_at` (siehe die CSV-Ausfuhr im Frontend).
    #
    # Ein Antrag, der vor dem Saisonwechsel gestellt und danach genehmigt wird,
    # traegt deshalb die alte `season_id` bei neuem Genehmigungsdatum -- er
    # steht im Beleg der Vorsaison, die womoeglich schon abgerechnet ist. Das
    # Fenster ist eng: `TransferRequest.expirable` annulliert liegengebliebene
    # Antraege nach EXPIRE_AFTER_DAYS (14), und die CSV traegt das
    # Genehmigungsdatum je Zeile -- wer abrechnet, sieht den Ausreisser.
    #
    # Nicht ueber `lv_approved_at` gefiltert, weil es dafuer eine Zuordnung
    # Datum -> Saison braeuchte, die es im System nicht gibt: Saisons haben
    # weder Start- noch Enddatum, `Setting.current_season_id` ist ein
    # umgelegter Schalter.

    def resend_player_confirmation_error(transfer_request)
      return 'Der Antrag wartet nicht auf die Zustimmung der Person.' unless transfer_request.status == 'pending_player'
      return 'Für den Antrag gibt es keinen Bestätigungslink.' if transfer_request.player_confirmation_token_digest.blank?
      return 'Für das Spielerprofil ist keine E-Mailadresse hinterlegt.' if transfer_request.player.email.blank?
      # Erneutes Senden verlaengert die Frist nicht. Nach Ablauf entwertet der naechste
      # Lauf von transfers:expire den Link -- die Person bekaeme einen toten Link.
      if transfer_request.created_at < TransferRequest.expire_after.ago
        return 'Der Antrag ist abgelaufen. Bitte einen neuen Antrag stellen.'
      end

      nil
    end

    def find_transfer_request
      tr = TransferRequest.find_by(id: params[:id])
      render json: { error: 'Nicht gefunden' }, status: :not_found unless tr
      tr
    end

    def lv_authorized?(ph, tr)
      return false unless ph[:sbk].present?
      return true if ph[:sbk].include?(0)

      ph[:sbk].include?(tr.former_club.main_game_operation_id)
    end

    # Global gescopte SBK (FD) und Admin haben kein „ausserhalb": Ihr
    # Vereinsbestand ist der gesamte Bestand, ein Ausschluss der eigenen Vereine
    # liesse die Liste immer leer. Sie erhalten daher alle vollzogenen
    # Vorgaenge -- dieselben Daten, die ihnen #index ohnehin zeigt, nur auf die
    # abgeschlossenen eingegrenzt.
    def incoming_scope(ph)
      completed = TransferRequest.where(status: INCOMING_STATUSES)
      return completed if ph[:admin].present? || ph[:sbk].to_a.include?(0)

      club_ids = derive_club_ids_for_go(ph[:sbk])
      warn_unresolvable_scope(ph[:sbk]) if club_ids.empty?

      completed.where(requesting_club_id: club_ids).where.not(former_club_id: club_ids)
    end

    # Ein leerer Vereinsbestand macht aus der Abfrage ein `1=0`, und die Antwort
    # ist eine leere Liste mit 200. Fuer einen jungen Landesverband ohne eigene
    # Vereine ist das richtig, fuer einen Rechte-Eintrag auf einen geloeschten
    # Spielbetrieb ist es ein Defekt -- und beides sah bisher gleich aus,
    # dauerhaft und ohne eine Zeile irgendwo.
    #
    # Keine Fehlermeldung an den Benutzer: Der legitime Fall ist nicht
    # unterscheidbar, solange der Spielbetrieb existiert. Unterscheidbar ist der
    # andere -- eine ID, zu der es keinen Spielbetrieb gibt -- und genau der
    # wird benannt.
    def warn_unresolvable_scope(go_ids)
      unbekannt = Array(go_ids).map(&:to_i).reject(&:zero?) - GameOperation.where(id: go_ids).pluck(:id)
      return if unbekannt.empty?

      # Cache-Riegel und Sentry wie in TeamsController#render_team_without_league:
      # Eine Logzeile allein geht auf STDOUT des Containers und ist damit
      # gleichzeitig laut (bei jedem Seitenaufruf erneut) und unauffindbar.
      # `breadcrumbs_logger` macht aus einem `logger.warn` KEIN Sentry-Event --
      # nur eine Wegmarke an einem Event, das es hier gar nicht gibt.
      return unless Rails.cache.write("transfer_incoming_scope_unresolvable/#{current_user.id}",
                                      true, unless_exist: true, expires_in: 1.day)

      meldung = "transfer_requests#incoming: Konto #{current_user.id} verweist auf " \
                "Spielbetrieb(e) #{unbekannt.inspect}, die es nicht gibt -- die Liste bleibt deshalb leer."
      Rails.logger.error(meldung)
      Sentry.capture_message(meldung) if defined?(Sentry)
    end

    def derive_club_ids_for_go(go_ids)
      Club.home_clubs_of(go_ids).pluck(:id)
    end
  end
end
