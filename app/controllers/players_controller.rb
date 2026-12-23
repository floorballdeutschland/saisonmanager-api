class PlayersController < ApplicationController
  include LicenseRequestContinuation
  include GfRoleCorrectionActions
  include LicenseDeadlineChecks
  include LicenseScopeAnnotation
  include PlayerReleaseRecording
  include LicenseDocumentPresentation
  include LicenseAccessScope
  include LicenseReactivationRequest
  include CsvUploadValidation
  include ClubListAccess
  include PlayerMasterDataAccess

  skip_before_action :authenticate_user, only: %i[transfers_public stats]
  before_action :authenticate_public_request, only: %i[transfers_public stats]

  def admin_players_index
    if current_user
      result = Player.admin_user_players(current_user, params[:club_id].to_i) || []

      render json: result
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  def user_get_nations
    result = []

    Setting.current.nations.each do |k, v|
      item = {
        id: k,
        name: v['name'],
        eu: v['eu'],
        short_name: v['short_name']
      }

      result << item
    end

    render json: result
  end

  def global_search
    if current_user
      ph = user_permission_hash
      unless ph[:admin].present? || ph[:sbk].present?
        return render json: { message: 'Keine Berechtigung' }, status: :forbidden
      end

      q = params[:q].to_s.strip
      return render json: [] if q.length < 2

      term = "%#{q}%"
      # Nicht `Player.active`: Die Deaktivierung ist eine Kennzeichnung fuer die
      # Vereins- und Mannschaftsansichten (siehe `Player#deactivate!`) und darf ein
      # Profil nicht aus der Suche der SBK nehmen. Genau daran scheiterte der
      # Vereinsaustritt — der aufnehmende Verein fand die Person nicht mehr.
      # Ausgeschlossen bleiben zusammengefuehrte Dubletten: die sind durch den Master
      # ersetzt (api#92) und dort liegen Spiele und Lizenzen.
      players = Player.where(merged_into_id: nil).where(
        'last_name ILIKE :q OR first_name ILIKE :q OR concat(first_name, \' \', last_name) ILIKE :q OR concat(last_name, \', \', first_name) ILIKE :q',
        q: term
      ).order(:last_name, :first_name).limit(20)

      # Jeder Treffer sagt, ob diese Stelle ihn auch oeffnen darf: Die Suche geht
      # ueber den gesamten Bestand, das Profil dahinter nicht. Siehe
      # #search_scope_hint.
      render json: players.map { |p| p.search_hash.merge(search_scope_hint(p)) }
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  def admin_player
    if current_user
      result = Player.find(params[:id])
      unless can_manage_player?(result)
        return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
      end

      # Standardmäßig nur die aktuelle Saison; mit all_licenses=true die
      # vollständige, saisonübergreifende Lizenzhistorie (Spielerprofil).
      only_current = params[:all_licenses].to_s != 'true'
      hash = result.full_hash(true, only_current, true)
      resolve_club_actor_names!(hash)
      annotate_license_scopes!(hash)
      annotate_gf_flags!(hash, result)
      # Ob DIESES Konto DIESES Profil deaktivieren darf. Aus derselben Quelle
      # wie die Prüfung beim Schreiben, denn die Rollenliste im Browser
      # (`player_deactivate`) kann die Frage nicht beantworten: Sie gilt global,
      # während die Freigabe an Teammanager*innen am einzelnen Verein hängt.
      # Ein globales Flag zeigte einem Teammanager die Knöpfe entweder in jedem
      # Verein oder in keinem, und beides wäre falsch. Vorbild: `manage_players`
      # in vm/clubs_and_teams.
      hash[:can_deactivate] = can_toggle_deactivation?(result)
      hash[:can_hide_public_last_name] = can_hide_public_last_name?
      render json: hash
    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  def request_license
    team = Team.find(params[:team_id])
    league = team.league

    # Ohne auflösbare Liga gibt es weder Altersgrenze noch Saison und
    # Ligaklasse für die Lizenz. league wird unten mehrfach ohne Schutz
    # dereferenziert; das ergab denselben 500er wie auf der Mannschaftsseite
    # (Sentry SAISONMANAGER-1C). teams.league_id ist nullable; der Fremdschlüssel
    # aus #293 schließt nur den Verweis ins Leere, nicht die fehlende Liga.
    #
    # Vor der Rechteprüfung: Der Spielbetriebs-Scope der SBK-Rolle wird aus
    # genau dieser Liga abgeleitet. Stünde die Prüfung danach, bekäme die
    # zuständige SBK für ein Team ohne Liga eine Rechte-Absage statt dieser
    # zutreffenden Meldung.
    if league.nil?
      return render json: { message: 'Mannschaft ist keiner Liga zugeordnet.' }, status: :unprocessable_entity
    end

    ph = current_user.permission_hash
    allowed = may_manage_team?(ph, team)

    return render json: { message: 'Keine Berechtigung für dieses Team!' }, status: :forbidden unless allowed

    guardian_email   = params[:guardian_email].is_a?(String) ? params[:guardian_email].presence : nil
    minor_consent_at = params[:minor_consent_at].is_a?(String) ? params[:minor_consent_at].presence : nil

    if guardian_email && !URI::MailTo::EMAIL_REGEXP.match?(guardian_email)
      return render json: { message: 'Ungültige E-Mail-Adresse der gesetzlichen Vertretung.' },
                    status: :unprocessable_entity
    end

    # Maßgeblich ist der LV des Spielbetriebs der Liga, nicht der des Vereins:
    # Zuständig für den Spielbetrieb einer Liga ist allein deren Verband. Erlaubnis
    # und Zeitfenster müssen aus derselben Liga stammen (League#express_license_possible?).
    #
    # Die konkrete Liga festhalten, nicht nur ein Ja/Nein: `team.leagues` umfasst
    # neben der Hauptliga auch Pokal-Ligen (Team#all_league_ids), deren Spielbetrieb
    # einem anderen Verband gehören kann. Der Antrag muss an die SBK genau des
    # Verbands gehen, der die Expresslizenz erlaubt – sonst erlaubt sie Verband A
    # und die Mail landet bei Verband B.
    #
    # Team#express_license_league statt eines eigenen `find`: Das Antragsformular
    # (ClubsController#team_licenses_hash) nennt dieselbe Liga, und ein `find` über
    # `team.leagues` würde hier dem default_scope von League folgen und damit
    # womöglich eine andere wählen als die, die der Verein im Formular gesehen hat.
    express_league = nil
    express_league = team.express_license_league if params[:express] == true || params[:express] == 'true'
    express_requested = express_league.present?

    # § 6.2 / § 6.3 / § 4.2 LZO und Antrag in einer Fortführung (api#891):
    # Absage, oder bei bestehender Lizenz am Vorrundenteam nur Kopie bzw.
    # Vormerkung. Sonst entsteht der Antrag am Vorrundenteam und wird nach der
    # Erteilung kopiert (copy_target).
    return if license_request_refused?(ph, team, express_requested)

    team, league, copy_target = license_request_target(team)

    result = :ok
    player = nil
    blocking_suspension = nil

    ActiveRecord::Base.transaction do
      player = Player.lock.find(params[:id])
      player.licenses ||= []

      # Die player_id kommt aus der URL: ohne diese Prüfung kann ein TM jeden
      # beliebigen Spieler des Gesamtbestands in sein eigenes Team lizenzieren.
      # Admins bleiben ausgenommen, damit Korrekturen an Altdaten möglich sind.
      if ph[:admin].blank? && !player_in_team_clubs?(player, team)
        result = :not_in_club
        raise ActiveRecord::Rollback
      end

      if player.application_blocked?
        result = :blocked
        raise ActiveRecord::Rollback
      end

      # Deckt jeden Geltungsbereich ab: die Sperre auf diese Mannschaft, die auf
      # ihre Liga und die auf den Wettbewerb, in dem die Liga liegt (#604).
      blocking_suspension = player.suspension_for_team(team.id)
      if blocking_suspension.present?
        result = :team_suspended
        raise ActiveRecord::Rollback
      end

      active_statuses = License::ACTIVE_STATUSES.map(&:to_s).to_set
      if player.licenses.any? do |l|
           next false unless l['team_id'].to_i == team.id && l['season_id'].to_s == league.season_id.to_s

           # Basisstatus: Auch eine gesperrte Lizenz fuer dieses Team zaehlt als
           # vorhanden. Erreichbar ist das bei einer vorgemerkten Team-Sperre:
           # write_suspended_status! stempelt den Sperr-Eintrag sofort, die
           # Sperre gilt aber erst ab valid_from, suspension_for_team oben
           # greift also noch nicht. Mit dem aktuellen Status liesse sich dann
           # ein zweiter Antrag ohne Sperr-Eintrag stellen und die Sperre per
           # Doppellizenz umgehen (#725).
           active_statuses.include?(LicenseEffectiveStatus.base_status_id(l).to_s)
         end
        result = :duplicate
        raise ActiveRecord::Rollback
      end

      unless league.age_eligible?(player.birthdate, player.gender)
        result = :age_ineligible
        raise ActiveRecord::Rollback
      end

      # Zweite, vom Stichtag unabhaengige Altersregel (League#minimum_age_met?):
      # tagesgenau ab dem Geburtstag statt zu einem festen Datum.
      unless league.minimum_age_met?(player.birthdate)
        result = :below_minimum_age
        raise ActiveRecord::Rollback
      end

      # Gleiche Mannschaft und Saison wie eine Lizenz „ungültig wg. Transfer":
      # keine neue Lizenz, sondern deren Reaktivierung (reactivation_request).
      # Ohne Rollback bei einer Absage: reactivation_request schreibt nur im
      # Erfolgsfall, sonst liegt nichts in der Datenbank.
      reactivated = player.reactivatable_license_for(team.id, league.season_id)
      if reactivated
        next result = reactivation_request(player, reactivated, team, ph, express_requested,
                                           guardian_email, minor_consent_at)
      end

      new_license = {
        id: Digest::UUID.uuid_v4,
        team_id: team.id,
        season_id: league.season_id,
        league_class_id: league.league_class_id,
        express: express_requested,
        history: [{
          license_status_id: License::REQUESTED,
          created_by: current_user.id,
          created_at: Time.now
        }]
      }
      new_license.merge!(copy_target_attributes(copy_target))
      new_license[:guardian_email]   = guardian_email   if guardian_email
      new_license[:minor_consent_at] = minor_consent_at if minor_consent_at
      # Die Sperr-Checks oben können via Lazy-Ablauf ein reload auslösen — Liste erneut absichern.
      player.licenses ||= []
      player.licenses << new_license

      result = :save_failed unless player.save
    end

    case result
    when :not_in_club
      render json: { message: 'Der Spieler hat keine laufende Mitgliedschaft im Verein dieses Teams. ' \
                              'Eine Lizenz kann nur für Vereinsmitglieder beantragt werden.' },
             status: :unprocessable_entity
    when :blocked
      render json: { message: 'Für diesen Spieler besteht eine aktive Sperre. Es können keine Lizenzen beantragt werden.' },
             status: :unprocessable_entity
    when :team_suspended
      # Der Geltungsbereich gehört in die Meldung: Bei einer Wettbewerbssperre
      # ist nicht diese eine Lizenz gesperrt, sondern der ganze Wettbewerb, und
      # ohne die Angabe sähe der Verein nur eine Absage ohne Grund.
      scope = blocking_suspension&.scope_summary
      message = if scope.present?
                  "Für diesen Spieler besteht eine Sperre (#{scope}). Ein neuer Antrag ist erst nach Ablauf der Sperre möglich."
                else
                  'Die Lizenz dieses Spielers für dieses Team ist gesperrt. Ein neuer Antrag ist erst nach Ablauf der Sperre möglich.'
                end
      render json: { message: }, status: :unprocessable_entity
    when :duplicate
      render json: { message: 'Der Spieler hat schon einen Lizenzantrag für dieses Team' },
             status: :unprocessable_entity
    when :age_ineligible
      render json: { message: "Der Spieler erfüllt die Altersvoraussetzung dieser Liga nicht (spielberechtigt: #{league.age_requirement_text})." },
             status: :unprocessable_entity
    when :below_minimum_age
      render json: { message: "Der Spieler erfüllt das Mindestalter dieser Liga nicht (mindestens #{league.minimum_age} Jahre am Tag der Beantragung)." },
             status: :unprocessable_entity
    when :not_returned
      render json: { message: 'Der Spieler war für diese Mannschaft schon lizenziert, die Lizenz ist durch einen Transfer ' \
                              'ungültig geworden. Reaktivieren lässt sie sich erst, wenn der neue Stammverein die ' \
                              'Freigabe erteilt hat.' },
             status: :unprocessable_entity
    when :reactivation_express
      render json: { message: 'Dieser Antrag reaktiviert eine durch Transfer ungültig gewordene Lizenz und ist kostenfrei. ' \
                              'Als Expresslizenz lässt er sich nicht stellen.' },
             status: :unprocessable_entity
    when :save_failed
      render json: { message: player.errors }, status: :unprocessable_entity
    when :ok
      # express_league, nicht league: die Erlaubnis kann aus einer Pokal-Liga
      # stammen, deren Verband dann auch den Antrag erhält.
      PlayerMailer.express_license_requested(player, team, express_league).deliver_later if express_league
      # Art. 13 DSGVO: Die gesetzliche Vertretung erfährt von der Verarbeitung,
      # sobald der Verein ihre Adresse angibt. Maßgeblich ist die Liga, die die
      # Zustimmung verlangt, und das muss nicht team.league sein: `team.leagues`
      # umfasst auch Pokal-Ligen eines anderen Verbands, und genau die kann das
      # Flag tragen (gleiche Begründung wie bei der Expresslizenz). Sonst nennte
      # die Mail eine Liga ohne Zustimmungspflicht und ließe an deren SBK
      # antworten. Verlangt keine Liga des Teams die Zustimmung, geht nichts
      # heraus: Das Antragsformular fragt die Adresse dann gar nicht erst ab.
      #
      # Team#parental_consent_league statt eines eigenen `find`: Das Formular
      # (ClubsController#team_licenses_hash) nennt dieselbe Liga, und über den
      # default_scope von League würde ein zweites `find` hier eine andere wählen.
      consent_league = team.parental_consent_league
      if guardian_email && consent_league
        PlayerMailer.guardian_privacy_info(player, team, consent_league, guardian_email).deliver_later
      end
      render json: { success: true }
    else
      # Erfolg ist bewusst `when :ok`, nicht der else-Zweig: Ein künftig
      # ergänztes Abbruch-Symbol ohne eigenen Zweig würde sonst als Erfolg
      # gemeldet und löste sogar die Expresslizenz-Mail für eine Lizenz aus,
      # die die Transaktion gerade zurückgerollt hat.
      Sentry.capture_message("request_license: unbehandeltes Ergebnis #{result.inspect}") if defined?(Sentry)
      render json: { message: 'Der Lizenzantrag konnte nicht verarbeitet werden.' },
             status: :internal_server_error
    end
  end

  def handle_license_request
    player = Player.find(params[:id])
    ph = current_user.permission_hash

    # Ueber den INDEX und nicht ueber die id: Ein Profil kann dieselbe Lizenz-id
    # mehrfach tragen (dokumentierter Altbestand nach Zusammenfuehrungen, weil
    # _merge_licenses nur bei gleichem team_id UND season_id zusammenfasst).
    # Geprueft wurde bisher der erste Treffer, geschrieben hat das map! weiter
    # unten dagegen JEDEN -- eine Loeschung traf damit womoeglich eine zweite,
    # abgerechnete Lizenz einer alten Saison, die License.deletable? gerade
    # ausschliesst.
    license_index = player.licenses.index { |lic| lic['id'] == params[:license_id] }
    license = license_index && player.licenses[license_index]

    if (ph[:admin].present? || sbk_can_access_license?(ph, license)) && player.present?
      # Beide Prüfungen antworten, statt still durchzulaufen. Bis hierher endete
      # eine unbekannte Lizenz-id und ein nicht vorgesehener Zielstatus in einem
      # `map!`, das nichts fand oder nichts tat, und der Endpunkt meldete
      # trotzdem `success: true`. Die Oberfläche zeigte dann eine Bestätigung für
      # einen Statuswechsel, den es nie gab.
      return render json: { message: 'Lizenz nicht gefunden.' }, status: :not_found if license.blank?

      unless License::HANDLED_STATUSES.include?(params[:license_status_id].to_i)
        return render json: { message: 'Dieser Lizenzstatus lässt sich hier nicht setzen.' },
                      status: :unprocessable_entity
      end

      if params[:license_status_id].to_i == License::APPROVED && player.application_blocked?
        return render json: { message: 'Für diesen Spieler besteht eine aktive Sperre. Lizenzen können nicht erteilt werden.' },
                      status: :unprocessable_entity
      end

      # Die Regeln je Zielstatus stehen im Modell (License.change_blocked_reason):
      # Pflicht-Begruendung und Saison-/Statusgrenze beim Loeschen, dieselbe
      # Pruefung beim Zuruecksetzen einer erteilten Lizenz auf `beantragt`.
      # Kostenfrei ablehnen (License::FREE_REJECTION_KEY) ist eine
      # Geldentscheidung und vorerst dem Admin vorbehalten. Nur ein
      # ausdrueckliches Ja nimmt die Gebuehr weg: `true` (JSON) oder "true"
      # (Formular). Der Typ-Caster laese jeden unbekannten Text als Ja.
      free_of_charge = [true, 'true'].include?(params[:free_of_charge])
      return render json: { message: 'Kostenfrei ablehnen darf nur ein Admin.' }, status: :forbidden if
        free_of_charge && ph[:admin].blank?

      blocked = License.change_blocked_reason(license, params[:license_status_id].to_i, params[:reason],
                                              free_of_charge:)
      return render json: { message: blocked }, status: :unprocessable_entity if blocked

      # Erst-/Zweitlizenz bei der Genehmigung (api#891): Pflicht, wenn die zweite
      # Ligalizenz im Wettbewerb erteilt wird, abgewiesen bei der ersten. Geprüft
      # in GfRoleAssignment#on_approve nach dem Statuswechsel. Zurücksetzen und
      # Reaktivieren einer Lizenz in einer Kombination nur durch die zuständige
      # SBK oder Admin.
      gf_role = params[:gf_role].presence
      gf = GfRoleAssignment.new(player, user: current_user, ph:, swap_form_received_on: params[:swap_form_received_on])
      gf_blocked = gf.transition_blocked_reason(license, params[:license_status_id].to_i)
      return render json: { message: gf_blocked }, status: :unprocessable_entity if gf_blocked

      # Expresszuschlag bei der Genehmigung streichen (#740). `express` entsteht
      # einmalig beim Antrag (request_license) und wurde danach nie wieder
      # geschrieben: Ein wegen fehlender Unterlagen abgelehnter Expressantrag
      # blieb auch dann eine Expresslizenz, wenn der Verband ihn spaeter als
      # gewoehnliche Lizenz erteilt. Abgerechnet wird aber genau dieses Flag
      # (Admin::LicensesController#index und die CSV-Ausfuhr der Lizenzliste).
      #
      # Nur die Richtung "Zuschlag weg" ist vorgesehen. Ein nachtraegliches
      # Hochstufen bliebe ohne Gegenstueck, denn die Expressbearbeitung loest
      # schon der Antrag aus (PlayerMailer#express_license_requested an die SBK).
      #
      # Und nur zusammen mit der Genehmigung: Die Streichung haengt an deren
      # History-Eintrag. Eine bereits erteilte Lizenz bekaeme hier keinen
      # Eintrag mehr (derselbe Status schreibt keinen zweiten), der Zuschlag
      # fiele also lautlos weg statt belegbar -- deshalb eine Absage.
      waive_express = false
      unless params[:express].nil?
        # Ueber den Typ-Caster und nicht ueber `== true || == 'true'`: Der Wert
        # entscheidet hier ueber Geld, und die Kurzform macht aus JEDEM nicht
        # erkannten Wert (1, "1", "on") ein Streichen. In request_license ist
        # dasselbe Idiom harmlos, weil "unbekannt" dort kein Express bedeutet;
        # hier kehrt sich die Bedeutung um und im Zweifel faellt eine Gebuehr weg.
        #
        # Der Caster kennt eine feste Liste von Nein-Werten und liest alles
        # andere als Ja. Die Streichung braucht also ein ausdrueckliches Nein,
        # und ein unklarer Wert landet auf der umkehrbaren Seite -- zurueck geht
        # es nicht, Absage 2 unten sperrt das Hochstufen. Leer ist als einziges
        # weder Ja noch Nein und wird abgewiesen statt ausgelegt.
        express_param = ActiveModel::Type::Boolean.new.cast(params[:express])

        if express_param.nil?
          return render json: { message: 'Der Wert für den Expresszuschlag ist nicht auswertbar.' },
                        status: :unprocessable_entity
        end

        if params[:license_status_id].to_i != License::APPROVED
          return render json: { message: 'Der Expresszuschlag lässt sich nur beim Erteilen der Lizenz ändern.' },
                        status: :unprocessable_entity
        end

        if express_param && license['express'].blank?
          return render json: { message: 'Eine Lizenz lässt sich nachträglich nicht zur Expresslizenz machen.' },
                        status: :unprocessable_entity
        end

        # Ueber den ganzen Verlauf statt ueber den aktuellen Status: Eine einmal
        # erteilte Lizenz ist abgerechnet, samt Zuschlag. Das deckt die
        # gesperrte erteilte Lizenz (juengster Eintrag ist die Sperre) ebenso
        # ab wie die Reaktivierung nach Transfer, die denselben Eintrag ein
        # zweites Mal genehmigt, und die zurueckgesetzte Lizenz.
        if !express_param && License.ever_approved?(license)
          return render json: { message: 'Diese Lizenz war bereits erteilt. Der Expresszuschlag lässt sich dabei nicht mehr streichen.' },
                        status: :unprocessable_entity
        end

        waive_express = !express_param
      end

      saved = false
      gf_error = nil
      approved_team_id = nil
      Player.transaction do
        # Sperre (api#891): Zwei gleichzeitige Entscheidungen dürfen sich nicht
        # überschreiben, und beide sähen sonst „einzige Ligalizenz“.
        player.lock!
        license_index = player.licenses.index { |lic| lic['id'] == params[:license_id] }
        unless license_index
          gf_error = 'Lizenz nicht gefunden.'
          raise ActiveRecord::Rollback
        end

        player.licenses.map!.with_index do |lic, idx|
          # Über License.current_status_id statt über `history.sort_by.last`: Der
          # Leser kommt mit einer leeren oder fehlenden History zurecht. Vorher
          # stand dort ein `nil['license_status_id']`, also ein 500 für jede Lizenz
          # ohne Verlauf. Auf Produktiv gibt es zwei davon.
          #
          # Der Zielstatus ist oben geprüft, hier bleibt nur die Frage, ob sich
          # überhaupt etwas ändert: Derselbe Status noch einmal gesetzt (etwa ein
          # Doppelklick oder eine veraltete Zeile in der Liste) schreibt keinen
          # zweiten Eintrag und ist kein Fehler.
          if idx == license_index &&
             License.current_status_id(lic) != params[:license_status_id].to_i
            entry = license_request_entry(free_of_charge, License.current_status_id(lic))
            (lic['history'] ||= []) << entry
            # Das Gueltigkeitsdatum stammt aus der Genehmigung, die mit dem
            # Zuruecksetzen zurueckgenommen wird. Bliebe es stehen, meldete die
            # Lizenzliste des Spielsekretariats (PublicSecretaryController) fuer
            # einen offenen Antrag weiter ein "gueltig bis", und die
            # Lizenzuebersicht faerbte die Zeile nach einem Datum, das zu keinem
            # erteilten Status mehr gehoert.
            lic['valid_until'] = nil if params[:license_status_id].to_i == License::REQUESTED
            if params[:license_status_id].to_i == License::APPROVED
              approved_team_id = lic['team_id']
              lic['valid_until'] = params[:valid_until].presence || default_license_valid_until(lic['season_id']).iso8601
              # Das Flag umschreiben und die Entscheidung am selben Eintrag
              # festhalten: Die Abrechnung liest nur das Flag (und
              # License.free_rejection?), ein halbes Jahr
              # spaeter belegt aber allein die Markierung, wer den Zuschlag
              # gestrichen hat.
              if waive_express && lic['express'].present?
                lic['express'] = false
                entry[License::EXPRESS_WAIVED_KEY] = true
              end
            end
          end

          lic
        end

        if approved_team_id
          approved = player.licenses[license_index]
          gf_error = GfLicenseLimits.new(player).approval_blocked_reason(approved) if ph[:admin].blank?
          gf_error ||= gf.on_approve(approved, gf_role)
          player.materialize_license_copies(approved, current_user.id) unless gf_error
          raise ActiveRecord::Rollback if gf_error
        elsif gf_role
          gf_error = 'Eine Erst-/Zweitlizenz lässt sich nur beim Erteilen festlegen.'
          raise ActiveRecord::Rollback
        end
        saved = player.save
        raise ActiveRecord::Rollback unless saved
      end
      return render json: { message: gf_error }, status: :unprocessable_entity if gf_error

      if saved
        if approved_team_id && player.email.present?
          team = Team.find_by(id: approved_team_id)
          PlayerMailer.license_approved(player, team).deliver_later if team
        end
        render json: { success: true, warnings: approved_team_id ? gf_quota_warnings(player, params[:license_id]) : [] }
      else
        render json: { message: player.errors }, status: :unprocessable_entity
      end
    else
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end
  end

  # Erstzuordnung oder Tausch der Erst-/Zweitlizenz (api#891 Abschnitt 3). Nur an
  # erteilten Lizenzen im Ligenwettbewerb GF-Erwachsene, nur mit zwei erteilten
  # Ligalizenzen. Ein Tausch vertauscht die Rollen im festen Paar: einmal je
  # Saison, bis zur Tauschfrist, durch die zuständige SBK; Admin darf alles.
  def set_gf_license_role
    return correct_gf_license_role if ActiveModel::Type::Boolean.new.cast(params[:correction])

    player = Player.find(params[:id])
    ph = current_user.permission_hash

    license = player.license_by_id(params[:license_id])
    return render json: { message: 'Lizenz nicht gefunden.' }, status: :not_found unless license

    unless ph[:admin].present? || gf_role_license_access?(ph, player, license)
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    error = nil
    saved = false
    Player.transaction do
      player.lock!
      license = player.license_by_id(params[:license_id])
      error = GfRoleAssignment.new(player, user: current_user, ph:, swap_form_received_on: params[:swap_form_received_on])
                              .change_role(license, params[:gf_role])
      raise ActiveRecord::Rollback if error

      saved = player.save
      raise ActiveRecord::Rollback unless saved
    end
    return render json: { message: error }, status: :unprocessable_entity if error

    if saved
      render json: { success: true, warnings: gf_quota_warnings(player, params[:license_id]) }
    else
      render json: { message: player.errors }, status: :unprocessable_entity
    end
  end

  # Nur Admins: fix_player_licenses! behaelt je Mannschaft den ersten Eintrag und
  # verwirft spaetere ohne Blick auf Status und Historie. Ein falscher Aufruf
  # loescht damit still eine genehmigte Lizenz.
  def handle_license_doublication
    unless user_permission_hash[:admin].present?
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    player = Player.find(params[:id])
    player.fix_player_licenses!
    render json: { success: true }
  end

  def admin_licenses
    league = League.find(params[:id])
    ph = current_user.permission_hash
    unless ph[:admin].present? || sbk_can_access_leagues?(ph, [league])
      return render json: { message: 'Keine Berechtigung!' }, status: :forbidden
    end

    result = league.licenses(true)

    all_player_ids = result.flat_map { |t| t[:players].map { |p| p[:id] } }.uniq
    if all_player_ids.present?
      # Dokumente gelten pro Spieler (saisonübergreifend); altersabhängige
      # Dokumentarten werden zum Datum der Lizenzbeantragung aufgelöst.
      docs_by_key = license_documents_by_player_and_type(all_player_ids)
      league_keys = league_required_document_keys(league)
      catalog = document_type_catalog(league_keys + ['parental_consent'])
      result.each do |team_data|
        team_data[:players].each do |player_data|
          player_id = player_data[:id]
          required_keys = DocumentType.required_keys(
            league_keys,
            birthdate: player_data[:birthdate],
            requested_at: license_requested_at(player_data.dig(:team_license, :license)),
            catalog: catalog
          )
          player_data[:team_license][:required_documents] = required_keys
          player_data[:team_license][:documents] =
            document_map_for(player_id, league.season_id, docs_by_key, required_keys, catalog)
        end
      end
    end

    render json: result
  end

  def user_licenses_temp
    # hole spieler
    league = League.find(params[:id])

    ph = current_user.permission_hash

    # get playing clubs, including sg
    teams = league.teams
    club_ids = teams.map(&:all_club_ids).flatten.compact.uniq
    # get hosting clubs
    all_club_ids = [club_ids, league.game_days.map(&:club_id)].flatten.compact.uniq

    # Rollen additiv: sonst blockiert eine nicht passende VM-Rolle den
    # TM-Zweig, obwohl der Nutzer über sein Team berechtigt wäre.
    allowed = ph[:admin].present? || sbk_can_access_leagues?(ph, [league]) ||
              # vm: permission for one of those clubs?
              (ph[:vm].present? && ph[:vm].intersection(all_club_ids).present?) ||
              # tm: get clubs for league teams of given team, permission for one of those?
              (ph[:tm].present? && ph[:tm].intersection(teams.map(&:id)).present?)

    if allowed
      render json: user_license_list(league.licenses(true))
    else
      render json: { message: 'Keine Berechtigung!' }, status: :forbidden
    end
  end

  def withdraw_license_request
    player = Player.find(params[:id])

    player.licenses.each { |l| l['id'] ||= l.delete('_id') }
    found_license = player.licenses.find { |l| l['id'] == params[:license_id] }
    return render json: { message: 'Lizenz nicht gefunden.' }, status: :not_found unless found_license

    team = Team.find(found_license['team_id'])
    ph = current_user.permission_hash
    allowed = may_manage_team?(ph, team)
    return render json: { message: 'Keine Berechtigung für dieses Team!' }, status: :forbidden unless allowed

    last_status_id = LicenseEffectiveStatus.current_status_id(found_license)
    unless last_status_id == License::REQUESTED
      return render json: { message: 'Nur beantragte Lizenzen können zurückgezogen werden.' },
                    status: :unprocessable_entity
    end

    # Vor der Karenzzeit: Die loeschte den ganzen Eintrag, und bei einer
    # Reaktivierung ist das die frueher erteilte Lizenz.
    if License.pending_reactivation?(found_license)
      player.withdraw_reactivation!(found_license, current_user.id)
      return render json: { success: true } if player.save

      return render json: { message: player.errors }, status: :unprocessable_entity
    end

    last_requested = License.grace_period_anchor(found_license['history'])

    if last_requested && (Time.now - last_requested['created_at'].to_time) < License.grace_period
      player.licenses.reject! { |l| l['id'] == params[:license_id] }
      if player.save
        render json: { success: true, grace_period_deletion: true }
      else
        render json: { message: player.errors }, status: :unprocessable_entity
      end
    else
      meta_user_license_change(License::WITHDRAWN)
    end
  end

  def reenable_license_request
    # Eine Lizenz „ungültig wg. Transfer" stellt der Verein nicht wieder ein,
    # er reaktiviert sie mit einem neuen Antrag (request_license). Sonst waere
    # das ein Weg an dessen Pruefungen vorbei: Der abgebende Verein koennte die
    # Lizenz direkt nach dem Wegtransfer wieder auf `beantragt` setzen, ohne
    # Freigabe zurueck. Die Maske bietet den Knopf nur fuer abgelehnt und
    # zurueckgezogen an; die Schnittstelle hatte bisher keine Vorbedingung.
    player = Player.find(params[:id])
    # `_id`: Altbestand, den meta_user_license_change erst beim Schreiben umbenennt.
    license = Array(player.licenses).find { |l| l.is_a?(Hash) && params[:license_id].in?([l['id'], l['_id']]) }
    if license && License.current_status_id(license) == License::TRANSFER
      return render json: { message: 'Eine Lizenz „ungültig wg. Transfer“ lässt sich nur mit einem neuen Antrag ' \
                                     'für die Mannschaft reaktivieren.' },
                    status: :unprocessable_entity
    end

    # Wiedereinstellen als Expresslizenz. Ein zurückgezogener Antrag bleibt nach
    # der Karenzzeit als Eintrag stehen; der Verein kann ihn danach nur noch
    # wieder einstellen, nicht neu beantragen (request_license meldet eine
    # Dublette, die Maske führt den Spieler nicht mehr unter „Neue Lizenz“).
    # Wer beim ersten Antrag den Express-Haken vergessen und deshalb
    # zurückgezogen hat, kam ohne diesen Weg nicht mehr zur Expresslizenz.
    return if license && license_request_closed?(Team.find_by(id: license['team_id']), current_user.permission_hash, express: ActiveModel::Type::Boolean.new.cast(params[:express]), license: license.merge('_licenses' => player.licenses))

    express_league = (reenable_express_league(player, license) if ActiveModel::Type::Boolean.new.cast(params[:express]))
    return if performed?

    meta_user_license_change(License::REQUESTED, express_league:)
  end

  def meta_user_license_change(status, express_league: nil)
    # hole spieler
    player = Player.find(params[:id])

    found_license = nil
    player.licenses.map! do |license|
      if license['_id'].present?
        license['id'] = license['_id']
        license['_id'] = nil
      end
      if license['id'] == params[:license_id]
        found_license = license

        entry = {
          license_status_id: status,
          created_by: current_user.id,
          created_at: Time.now
        }
        # Der einzige Weg hierher mit `beantragt` ist reenable_license_request,
        # also das Wiedereinstellen einer Lizenz, die es schon gibt: Der Verein
        # hat für sie längst einmal beantragt, und genau dieser erste Antrag
        # hatte seine Karenzzeit. Ein zweites Gratis-Fenster gäbe es sonst für
        # jede Wiedereinstellung, und das Zurückziehen darin löscht die Lizenz
        # ersatzlos – samt der Ablehnung, die sie kostenpflichtig macht.
        #
        # Die erste Beantragung läuft nicht hier durch, sondern über
        # request_license, und bleibt unmarkiert. Siehe
        # License.grace_period_anchor.
        if status == License::REQUESTED
          entry[License::REVOKED_REJECTION_KEY] = true
          # Erneut beantragt: zählt als Antrag, für die Fristen gilt aber die
          # erste Beantragung (Festlegung 23.12.2026, License.application_time).
          entry[License::REAPPLIED_KEY] = true
        end
        if express_league
          license['express'] = true
          entry[License::EXPRESS_REQUESTED_KEY] = true
        end
        license['history'] << entry
      end

      license
    end

    # prüfe ob user lizenz für team beantragen darf
    team = Team.find(found_license['team_id'])

    ph = current_user.permission_hash
    allowed = may_manage_team?(ph, team)

    if allowed
      if player.save
        # express_league, nicht team.league: wie in request_license kann die
        # Erlaubnis aus einer Pokal-Liga stammen, deren SBK dann den Antrag erhält.
        PlayerMailer.express_license_requested(player, team, express_league).deliver_later if express_league
        render json: { success: true }
      else
        render json: { message: player.errors }, status: :unprocessable_entity
      end
    else
      render json: { message: 'Keine Berechtigung für dieses Team!' }, status: :forbidden
    end
  end

  def admin_player_update
    if current_user
      # to_i, weil `zero?` sonst bei fehlendem id (nil) und bei "0" als String
      # mit einem 500er abbricht. Ohne id ist die Anlage gemeint.
      create_modus = params[:id].to_i.zero?
      club = Club.find(params[:club_id])
      # check: game operation permission if create_modus
      #   has: create team for that go?
      #   else : unpermitted!
      # check: league permission unless create_modus
      #   has: update league for that league?
      #   else : unpermitted!
      if create_modus && club&.user_permissions(current_user)&.include?(:create_player) # create

        # Dieselbe Regel wie beim Zusatzverein und bei der Direktzuweisung: Ein
        # deaktivierter Verein nimmt keine Spieler mehr auf. Hier wiegt sie
        # schwerer, denn die Anlage schreibt eine HEIMAT-Zugehörigkeit, und
        # `user_permissions` vergibt :create_player unabhängig vom Zustand des
        # Vereins -- der Vereinsmanager eines aufgelösten Vereins legte also
        # weiter Profile in ihm an.
        if club.deactivated_at.present?
          return render json: { message: 'Der Verein ist deaktiviert und kann keine Spieler aufnehmen.' },
                        status: :unprocessable_entity
        end

        if params['first_name'].blank? || params['last_name'].blank? || params['birthdate'].blank?
          return render json: { message: 'Vorname, Nachname und Geburtsdatum sind erforderlich.' }, status: :unprocessable_entity
        end

        begin
          birthdate = params['birthdate'].to_date
        rescue ArgumentError, TypeError
          return render json: { message: 'Ungültiges Geburtsdatum.' }, status: :unprocessable_entity
        end

        first_name = "%#{params['first_name'].to_s.downcase.strip}%"
        last_name = "%#{params['last_name'].to_s.downcase.strip}%"
        existing_player = Player.where('first_name ILIKE ? AND last_name ILIKE ? AND birthdate = ?', first_name,
                                       last_name, birthdate).limit(1).first

        if existing_player.present?
          render json: { message: duplicate_player_message(existing_player, params[:club_id].to_i) },
                 status: :unprocessable_entity
        else
          pp = player_params
          player = Player.new(pp)
          player.clubs = [{
            club_id: params[:club_id].to_i,
            home_club: true,
            created_at: Time.now,
            created_by: current_user.id
          }]
          player.created_by = current_user.id

          # Der Rückgabewert wurde bisher verworfen und die Antwort war auch
          # dann 201, wenn eine Validierung griff: Die Oberfläche meldete
          # „Spieler erfolgreich hinzugefügt" und leitete weiter, angelegt war
          # nichts. Sichtbar wurde das über die E-Mail-Adresse, die das
          # Formular vor dem Absenden nicht prüft.
          if player.save
            render json: player, status: :created
          else
            render json: { message: player.errors.full_messages.to_sentence }, status: :unprocessable_entity
          end
        end
      elsif !create_modus && club&.user_permissions(current_user)&.include?(:update_player) # update
        # update
        player = Player.find(params[:id])
        # IDOR-Schutz: Die :update_player-Berechtigung wird gegen params[:club_id]
        # geprüft – der Spieler muss auch tatsächlich diesem Verein angehören,
        # sonst ließe sich über einen beliebigen eigenen Verein jeder Spieler
        # überschreiben.
        #
        # HEIMATzugehörigkeit, nicht irgendeine: Geprüft wurde bisher jeder
        # Eintrag, ein Zweitspielrecht also mit. Stammdaten pflegt aber der
        # zuständige Verband (siehe Club#user_permissions zu :update_player), und
        # zuständig ist der des Heimatvereins – wer eine Freigabe erhalten hat,
        # stellt den Spieler auf, er verwaltet ihn nicht. Sonst ist jede Freigabe
        # ein Generalschlüssel auf Name, Geburtsdatum und E-Mail-Adresse.
        #
        # Geprüft wird nur das Merkmal, nicht zusätzlich die Gültigkeit. Zu
        # schließen ist die Lücke, die eine ZWEITzugehörigkeit aufreißt; wer bei
        # einer abgelaufenen Heimatzugehörigkeit noch zuständig ist, ist eine
        # eigene Frage und für den Lesezugriff längst entschieden (api#389,
        # siehe `sbk_can_access_player?`). Eine Gültigkeitsprüfung nähme hier
        # zusätzlich die Profile mit, die vor api#472 deaktiviert wurden: Damals
        # schloss `Player#deactivate!` auch die Heimatzugehörigkeit, und was
        # davon nicht durch `reactivate!` oder
        # `players:reopen_memberships_after_deactivation` wieder offen ist, wäre
        # danach für seinen Verband unbearbeitbar.
        #
        # Dieselbe Methode wie im CSV-Nachtrag (#master_data_writable_ids): Die
        # beiden Schreibwege auf dieselben Stammdaten duerfen nicht
        # auseinanderlaufen.
        unless home_club_membership?(player, params[:club_id])
          return render json: { message: 'Spieler gehört nicht zu diesem Verein.' }, status: :forbidden
        end

        player.updated_by = current_user.id
        if player.update(player_params)
          render json: player
        else
          render json: player.errors, status: :unprocessable_entity
        end
      elsif create_modus
        # Das Anlegen liegt beim Vereinsmanager (Club#user_permissions). Die
        # Vereinssicht blendet den Knopf ab, ein noch offener Tab oder ein
        # direkter Aufruf landet hier.
        #
        # Der Rollenhinweis nur, wenn die Anlage auch gemeint war: `create_modus`
        # gilt oben ebenso für eine mitgeschickte, aber unlesbare id („abc" wird
        # zu 0). Gemeint ist dann eine Änderung, und der Hinweis schickte die
        # Fehlersuche in die Anlage statt an die id.
        anlage_gemeint = params[:id].blank? || params[:id].to_s.strip == '0'
        render json: { message: anlage_gemeint ? creation_denied_message(club) : 'Keine Berechtigung' },
               status: :forbidden
      else
        render json: { message: 'Keine Berechtigung' }, status: :forbidden
      end

    else
      render json: { message: 'Nicht eingeloggt.' }, status: :unauthorized
    end
  end

  def add_additional_club
    # hole spieler
    player = Player.find(params[:id])
    club = Club.find(params[:club_id])

    ph = current_user.permission_hash

    # Nur Bedingung (a) aus sbk_may_move_player?, also die Zustaendigkeit fuer den
    # SPIELER -- der Zielverein darf in jedem anderen Landesverband liegen.
    #
    # api#417 hat beide Schreibwege gemeinsam begrenzt und dabei den Unterschied
    # zwischen ihnen eingezogen: Der Transfer schreibt einen Eintrag mit
    # `home_club: true` und verschafft der handelnden Stelle damit Zustaendigkeit
    # fuer das Profil; genau davor schuetzt dort die Bedingung ueber den
    # Zielverein. Eine Freigabe schreibt `home_club: false`. Der abgebende Verband
    # behaelt das Mitglied, es entsteht keine neue Zustaendigkeit, und der Weg
    # taugt deshalb auch nicht dazu, sich welche zu verschaffen.
    #
    # Damit gilt hier dieselbe Regel wie im Antragsweg, wo eine Freigabe
    # ausschliesslich am abgebenden Verband haengt
    # (Admin::TransferRequestsController#sbk_may_assign?, #lv_authorized?): Wer
    # den Spieler hat, darf ihn ueberall hin freigeben. Der Transfer unten bleibt
    # unveraendert -- ein Vereinswechsel ueber Spielbetriebe hinweg gehoert in den
    # Transferantrag oder zur bundesweiten Rolle.
    if ph[:admin].present? || sbk_can_access_player?(ph, player)

      # Gleiche Regel wie bei der Direktzuweisung (api#511): Ein deaktivierter
      # Verein nimmt keine Spieler mehr auf, auch nicht als Zweitverein. Die
      # Auswahlmaske bietet ihn nicht mehr an (fe#318), ein direkter Aufruf käme
      # sonst aber durch.
      if club.deactivated_at.present?
        return render json: { message: 'Der aufnehmende Verein ist deaktiviert' }, status: :unprocessable_entity
      end

      # if player and club present, we check if the club.id is already in the players clubs hash
      if player.present? &&
         club.present?

        if !player.clubs.select do |c|
              ende = Player.effective_valid_until(c)
              ende.nil? || ende.to_date > Date.today
            end.map do |c|
             c['club_id']
           end.include?(club.id)
          # Bis zum Saisonwechsel, formal bis 31.07. (SPO § 2, api#1062), wie im
          # Antragsweg.
          club_entry = {
            club_id: club.id,
            home_club: false,
            created_by: current_user.id,
            valid_set_by: current_user.id,
            created_at: Time.now
          }.merge(TransferRequest.secondary_club_validity.symbolize_keys)
          # Der abgebende Verein wird VOR dem Anhängen gelesen: `home_club_entry`
          # liefe sonst über den frisch angehängten Eintrag mit, der noch
          # Symbol-Schlüssel trägt und dabei als „keine Heimat" durchginge.
          former_club_id = player.home_club_entry&.dig('club_id')

          # add club to clubs array
          player.clubs << club_entry

          if save_with_release_record(player, club, former_club_id)
            render json: { success: true }
          else
            render json: { message: player.errors }, status: :unprocessable_entity
          end
        else
          render json: { message: 'Spieler bereits in dem Verein vorhanden' }, status: :unprocessable_entity
        end
      else
        render json: { message: 'Verein oder Spieler nicht gefunden' }, status: :unprocessable_entity
      end
    else
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end
  end

  def remove_additional_club
    # hole spieler
    player = Player.find(params[:id])
    club = Club.find(params[:club_id])

    ph = current_user.permission_hash

    # Dieselbe Zustaendigkeit wie beim Erteilen, und dieselbe wie beim Widerruf im
    # Antragsweg (Admin::TransferRequestsController#revoke ueber #lv_authorized?):
    # der Verband des abgebenden Vereins. Geprueft wurde hier bisher nur, OB eine
    # Spielbetriebsrolle vorliegt -- jede Landes-SBK konnte damit jede Freigabe
    # jedes Profils im Bundesgebiet beenden, auch die eines Verbands, mit dem sie
    # nichts zu tun hat.
    if ph[:admin].present? || sbk_can_access_player?(ph, player)

      # if player and club present, we check if the club.id is already in the players clubs hash
      if player.present? &&
         club.present?

        # Gesammelt werden die Eintraege SELBST und nicht bloss ein Ja/Nein:
        # Erstens kann dieser Aufruf folgenlos bleiben (die Bedingung unten
        # vergleicht auch das mitgeschickte `valid_until`), und ein folgenloser
        # Aufruf darf keinen Vorgang widerrufen. Zweitens braucht der Widerruf
        # den Zeitpunkt der Erteilung, um den richtigen Vorgang zu treffen --
        # ohne ihn koennte er die Freigabe einer vergangenen Saison erwischen.
        beendete = []

        player.clubs.map! do |c|
          # additional club == ! home
          # entry only for given club
          # valid_until should always be present in this case, check to avoid errors and only check for current entries
          if !c['home_club'] &&
             c['club_id'] == club.id &&
             c['valid_until'].present? && Player.membership_running?(c) && c['valid_until'] == params[:valid_until]
            # Vor dem Ueberschreiben lesen: `created_at` bleibt zwar stehen, aber
            # der Eintrag wird hier veraendert und soll unveraendert weitergereicht
            # werden, was tatsaechlich erteilt wurde.
            beendete << c['created_at']
            c['valid_until'] = Time.now
            c['valid_set_by'] = current_user.id
          end

          c
        end

        if save_with_release_revocation(player, club, beendete)
          render json: { success: true }
        else
          render json: { message: player.errors }, status: :unprocessable_entity
        end
      else
        render json: { message: 'Verein oder Spieler nicht gefunden' }, status: :unprocessable_entity
      end
    else
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end
  end

  def transfer
    # hole spieler
    player = Player.find(params[:id])
    club = Club.find(params[:club_id])

    ph = current_user.permission_hash

    if ph[:admin].present? || sbk_may_move_player?(ph, player, club)

      # if player and club present, we check if the club.id is already in the players clubs hash
      if player.present? &&
         club.present?

        if !player.clubs.select do |c|
              ende = Player.effective_valid_until(c)
              ende.nil? || ende.to_date > Date.today
            end.map do |c|
             c['club_id']
           end.include?(club.id)

          current_teams = club.current_teams
          current_licenses = (player.current_licenses || []).reject do |l|
                               [License::TRANSFER, License::IGNORED].include?(LicenseEffectiveStatus.current_status_id(l))
                             end.map { |l| l['team_id'] }

          # check for licenses for that club
          if current_licenses.empty?

            old_club_id = nil

            player.clubs.map! do |c|
              # if it's a current entry for the home_club
              if c['valid_until'].nil? && c['home_club']
                c['valid_until'] = Time.now
                c['valid_set_by'] = current_user.id

                old_club_id = c['club_id']
              end

              c
            end

            new_club_entry = {
              club_id: club.id,
              home_club: true,
              created_by: current_user.id,
              created_at: Time.now
            }

            # add club to clubs array
            player.clubs << new_club_entry

            if old_club_id.present?
              transfer = Transfer.new({
                                        created_by: current_user.id,
                                        former_club_id: old_club_id,
                                        new_club_id: club.id,
                                        player_id: player.id,
                                        season_id: Setting.current_season_id
                                      })

              success = false

              # Wer aufgenommen wird, ist im neuen Verein aktiv – siehe
              # Player#clear_deactivation.
              player.clear_deactivation

              Player.transaction do
                transfer.save!
                player.save!

                success = true
              end

              if success
                render json: { success: true }
              else
                render json: { message: player.errors }, status: :unprocessable_entity
              end
            else
              render json: { message: 'Konnte alten Verein nicht finden. Abbruch.' },
                     status: :unprocessable_entity
            end
          else
            render json: { message: "Spieler hat für diesen Verein eine Lizenz (Team: #{current_licenses.join ','})" },
                   status: :unprocessable_entity
          end

        else
          render json: { message: 'Spieler bereits in dem Verein vorhanden' }, status: :unprocessable_entity
        end
      else
        render json: { message: 'Verein oder Spieler nicht gefunden' }, status: :unprocessable_entity
      end
    else
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end
  end

  def stats
    player = Player.find(params[:id])
    setting = Setting.current
    seasons_map = setting.seasons.each_with_object({}) { |(k, v), h| h[k.to_i] = v['name'] }
    current_season_id = Setting.current_season_id.to_i

    # Abgeschlossene Saisons sind unveränderlich → lange TTL. Der Key trägt
    # die aktuelle Saison, damit beim Saisonwechsel die bis dahin laufende
    # Saison automatisch in den Langzeit-Cache nachrückt. Die laufende Saison
    # ändert sich mit jedem abgeschlossenen Spielbericht → kurze TTL.
    closed_seasons = Rails.cache.fetch("players/#{player.id}/stats/closed/#{current_season_id}", expires_in: 1.week) do
      stats_by_season(player.id, current_season_id, current_season: false)
    end
    current_season = Rails.cache.fetch("players/#{player.id}/stats/current/#{current_season_id}",
                                       expires_in: 15.minutes) do
      stats_by_season(player.id, current_season_id, current_season: true)
    end

    by_season = closed_seasons.merge(current_season)

    # Anzeige-Namen (Liga/Verband/Team) werden NICHT gecacht, sondern frisch
    # aufgelöst — analog zu season_name. So bleiben Umbenennungen sofort
    # sichtbar, obwohl die (numerischen) Aggregate lange gecacht sind.
    league_ids = by_season.values.flat_map(&:keys).uniq
    leagues_by_id = League.where(id: league_ids).includes(:game_operation).index_by(&:id)
    team_ids = by_season.values.flat_map { |leagues| leagues.values.map { |e| e[:team_id] } }.compact.uniq
    team_names = Team.where(id: team_ids).pluck(:id, :name).to_h

    seasons = by_season
              .sort_by { |season_id, _| -season_id }
              .map do |season_id, leagues|
      sorted = leagues.values.sort_by { |e| -e[:games] }
      league_entries = sorted.map { |entry| entry_with_names(entry, leagues_by_id, team_names) }
      {
        season_id:,
        season_name: seasons_map[season_id] || season_id.to_s,
        leagues:     league_entries
      }
    end

    # Tore, Vorlagen und Schnitt nur aus Ligen mit Scorerliste (entry_with_names).
    total_games = seasons.sum { |s| s[:leagues].sum { |l| l[:games] } }
    scorer_leagues = seasons.flat_map { |s| s[:leagues] }.reject { |l| l[:goals].nil? }
    scorer_games, total_goals, total_assists = %i[games goals assists].map { |k| scorer_leagues.sum { |l| l[k] } }

    # Bewusst ohne birthdate und gender: Der Endpunkt ist per X-Api-Key
    # erreichbar und die Spieler-ID frei durchzählbar, ein Geburtsdatum je Name
    # wäre damit für den gesamten Spielerbestand abrufbar. Die öffentliche
    # Spielerseite zeigt beides ohnehin nicht an.
    # Der Endpunkt ist die oeffentliche Spielerseite; ein anonymisiertes Profil
    # traegt hier den Platzhalter. Die Zahlen bleiben, sie sind ohne den Namen
    # keiner Person mehr zuzuordnen.
    public_first_name, public_last_name =
      PublicPlayerNames.mask_names(player.id, player.first_name, player.last_name)

    render json: {
      player: {
        id:             player.id,
        first_name:     public_first_name,
        last_name:      public_last_name,
        deactivated_at: player.deactivated_at,
        is_adult:       player.public_adult?
      },
      seasons:,
      totals: {
        games:          total_games,
        goals:          total_goals,
        assists:        total_assists,
        scorer_points:  total_goals + total_assists,
        scorer_per_game: scorer_games > 0 ? ((total_goals + total_assists).to_f / scorer_games).round(2) : 0,
        last_season:    seasons.first&.dig(:season_name)
      }
    }
  end

  def transfers_public
    result = Rails.cache.fetch('transfers', expires_in: 30.minutes) do
      Transfer.includes(:former_club, :new_club, :player).where(season_id: Setting.current_season_id).map(&:as_json)
    end

    render json: result
  end

  # POST /admin/players/:id/deactivate
  def merge
    master = Player.find_by(id: params[:id])
    return render json: { message: 'Master-Spieler nicht gefunden.' }, status: :not_found unless master

    secondary = Player.find_by(id: params[:secondary_id])
    return render json: { message: 'Secondary-Spieler nicht gefunden.' }, status: :not_found unless secondary

    ph = current_user.permission_hash
    unless ph[:admin].present? || (sbk_can_access_player?(ph, master) && sbk_can_access_player?(ph, secondary))
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    secondary.merge_into!(master, current_user.id)
    render json: { message: 'Spieler erfolgreich zusammengeführt.', master_id: master.id }
  rescue ArgumentError => e
    render json: { message: e.message }, status: :unprocessable_entity
  end

  def deactivate
    player = Player.find_by(id: params[:id])
    return render json: { message: 'Spieler nicht gefunden.' }, status: :not_found unless player
    return render json: { message: 'Spieler ist bereits deaktiviert.' }, status: :unprocessable_entity if player.deactivated_at.present?
    unless can_deactivate_player?(player)
      return render json: { message: deactivation_denied_message(player) }, status: :forbidden
    end

    reason = sanitize_deactivation_reason(params[:reason])
    return render json: { message: 'Ungültiger Deaktivierungsgrund.' }, status: :unprocessable_entity if reason == :invalid

    player.deactivate!(current_user.id, reason: reason)
    render json: deactivation_toggle_hash(player)
  end

  def reactivate
    player = Player.find_by(id: params[:id])
    return render json: { message: 'Spieler nicht gefunden.' }, status: :not_found unless player
    return render json: { message: 'Spieler ist nicht deaktiviert.' }, status: :unprocessable_entity if player.deactivated_at.nil?

    # Wer deaktivieren darf, muss zurücknehmen können: deactivate! stempelt auch
    # die Heimat-Zugehörigkeit, weshalb die reguläre Prüfung ab dem Tag danach
    # nein sagt (siehe sbk_can_undo_deactivation?).
    ph = current_user.permission_hash
    unless can_deactivate_player?(player) || sbk_can_undo_deactivation?(ph, player)
      return render json: { message: deactivation_denied_message(player) }, status: :forbidden
    end

    # Eine zusammengefuehrte Dublette ist nur deshalb deaktiviert, weil merge_into!
    # sie ersetzt hat; Spiele und Lizenzen liegen beim Master. Reaktiviert waere sie
    # wieder ein zweites Profil derselben Person.
    if player.merged_into_id.present?
      return render json: { message: 'Dieses Profil wurde mit einem anderen zusammengeführt und kann nicht reaktiviert werden.' },
                    status: :unprocessable_entity
    end

    player.reactivate!
    render json: deactivation_toggle_hash(player)
  end

  # POST /admin/players/:id/hide_public_last_name
  #
  # Nimmt den Namen aus der oeffentlichen Spiel- und Statistikausgabe. Antrag
  # nach Art. 17/21 DSGVO einer Person, die nicht mehr am Spielbetrieb
  # teilnimmt; was dabei bleibt und warum, steht in PublicPlayerNames.
  def hide_public_last_name
    player = Player.find_by(id: params[:id])
    return render json: { message: 'Spieler nicht gefunden.' }, status: :not_found unless player
    unless can_hide_public_last_name?
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end
    if player.public_last_name_hidden?
      return render json: { message: 'Dieses Profil ist bereits anonymisiert.' }, status: :unprocessable_entity
    end

    reason = params[:reason].to_s.strip
    if reason.length > PUBLIC_LAST_NAME_REASON_LIMIT
      return render json: { message: "Der Vermerk darf hoechstens #{PUBLIC_LAST_NAME_REASON_LIMIT} Zeichen lang sein." },
                    status: :unprocessable_entity
    end

    player.hide_public_last_name!(current_user.id, reason: reason)
    render json: public_last_name_toggle_hash(player)
  end

  # POST /admin/players/:id/show_public_last_name
  def show_public_last_name
    player = Player.find_by(id: params[:id])
    return render json: { message: 'Spieler nicht gefunden.' }, status: :not_found unless player
    unless can_hide_public_last_name?
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end
    unless player.public_last_name_hidden?
      return render json: { message: 'Dieses Profil ist nicht anonymisiert.' }, status: :unprocessable_entity
    end

    player.show_public_last_name!(current_user.id)
    render json: public_last_name_toggle_hash(player)
  end

  def vm_players_index
    club = resolve_vm_club
    return if performed?

    # Ueber Club#players: abgelaufene Freigaben bleiben draussen (der fruehere Roh-Query
    # clubs @> {club_id} ignorierte valid_until und zeigte sie weiterhin an).
    # Deaktivierte kommen mit, damit sie in der VM-Spielerliste hinter dem Schalter
    # sichtbar und von dort reaktivierbar bleiben.
    players = club.players(include_deactivated: true)
    leagues_by_team = Team.joins(:league)
                          .where(leagues: { season_id: Setting.current_season_id })
                          .pluck(:id, 'leagues.id', 'leagues.short_name', 'leagues.name')
                          .to_h { |team_id, league_id, short_name, name| [team_id, { id: league_id, short_name: short_name.presence || name }] }

    render json: players.map { |p|
      base = p.meta_hash
      # Die E-Mail-Adresse gehoert in diese Liste, weil sie hier gepflegt wird:
      # Der Endpunkt daneben (update_email) schreibt sie, und die Vereinssicht
      # soll auf einen Blick zeigen, bei wem sie noch fehlt. Ohne sie musste der
      # Verein jedes Profil einzeln oeffnen, um das herauszufinden.
      #
      # Bewusst hier und nicht in Player#meta_hash: Der Hash speist auch
      # Ansichten, die die Adresse nichts angeht (der Kader-Dialog im
      # Spielbericht ueber ClubsController#team_licenses_hash, die
      # Vereinsspielerliste ueber Player.admin_user_players).
      #
      # An can_manage_player? gebunden, also an dasselbe Recht wie das Profil,
      # das die Adresse ohnehin nennt (full_hash) und aendern laesst
      # (update_email). Fuer VM und TM ist das dieselbe Menge wie die Liste
      # selbst: Beide Seiten entscheiden ueber membership_grants_access?. Fuer
      # die SBK nicht -- die Liste haengt am Verein
      # (derive_club_ids_for_go, Club#players nimmt jede gueltige
      # Zugehoerigkeit), sbk_can_access_player? dagegen am Heimatverein der
      # Person. Eine Zweitmitgliedschaft im eigenen Verein bei Heimatverein in
      # einem fremden Verband steht damit in der Liste, ihr Profil antwortet
      # aber mit 403. Ohne diese Bindung waere die Spalte fuer genau diese
      # Zeilen neue Offenlegung gewesen, erreichbar ueber keinen anderen Weg.
      #
      # Kein N+1: sbk_can_access_player? schlaegt den Heimatverein nach, aber
      # die Personen einer Vereinsliste teilen sich eine Handvoll davon, und der
      # Query-Cache des Requests fasst die wiederholte Abfrage zusammen. Admin,
      # VM und TM entscheiden ohne jede Abfrage.
      base[:email] = p.email if can_manage_player?(p)
      # Die Nationalitaet gehoert zu den Stammdaten, die der CSV-Export dieser
      # Liste ausgibt und der Import nachtraegt. Ungated wie Geburtsdatum und
      # Geschlecht daneben: Wer die Liste des Vereins sehen darf, sieht diese
      # Angabe im Profil ohnehin (full_hash). Nur die E-Mail-Adresse haengt an
      # einem eigenen Recht, siehe darueber.
      base[:nation_id] = p.nation_id
      base[:nation_string] = p.nation_string
      # Je Mannschaft nur die massgebliche Lizenz (Player#license_for_team):
      # Neben einer neuen Lizenz steht nach Transfer und Freigabe zurueck noch
      # die alte „ungültig wg. Transfer". Sie ist frueher erteilt und sortierte
      # unten nach vorn, die Liste zeigte dann ihren Status statt des aktuellen.
      current_lics = (p.licenses || []).filter_map { |l| l.is_a?(Hash) && l['team_id'].to_i }
                                       .uniq.select { |tid| leagues_by_team.key?(tid) }
                                       .map { |tid| p.license_for_team(tid) }
      if current_lics.present?
        # Ein Eintrag pro Liga-Lizenz der laufenden Saison, höchste Liga zuerst;
        # der erste Eintrag speist die bestehenden current_license_status-Felder.
        sorted = current_lics.sort_by { |l| [League.class_rank(l['league_class_id']), License.approval_time(l)] }
        entries = sorted.filter_map do |l|
          status_id = LicenseEffectiveStatus.current_entry(l)&.dig('license_status_id')&.to_i
          next unless status_id && License::NAMES.key?(status_id)

          league = leagues_by_team[l['team_id'].to_i]
          { license_status_id: status_id, license_status: License::NAMES[status_id],
            league_id: league[:id], league_short_name: league[:short_name] }
        end
        entries.uniq! { |e| [e[:league_id], e[:license_status_id]] }
        if entries.present?
          base[:current_licenses] = entries
          base[:current_license_status_id] = entries.first[:license_status_id]
          base[:current_license_status] = entries.first[:license_status]
        end
      end
      base
    }
  end

  def update_email
    player = Player.find_by(id: params[:id])
    return render json: { message: 'Spieler nicht gefunden.' }, status: :not_found unless player
    return render json: { message: 'Keine Berechtigung.' }, status: :forbidden unless can_manage_player?(player)

    email = params[:email].is_a?(String) ? params[:email].presence : nil
    if email && !URI::MailTo::EMAIL_REGEXP.match?(email)
      return render json: { message: 'Ungültige E-Mail-Adresse.' }, status: :unprocessable_entity
    end

    if player.update(email: email)
      render json: { id: player.id, email: player.email }
    else
      render json: { message: player.errors.full_messages.to_sentence }, status: :unprocessable_entity
    end
  end

  # POST /admin/vm/players/import (club_id, file)
  #
  # Traegt fehlende Stammdaten aus einer CSV im Format des Listen-Exports nach.
  # Geschrieben wird nur, wo im Profil noch nichts steht — die Regel und ihre
  # Begruendung stehen in PlayerMasterDataImport.
  #
  # Der Zugang haengt an derselben Pruefung wie die Liste selbst
  # (resolve_vm_club), die Schreibrechte je Feld an denselben Rechten wie die
  # Maske daneben: die Adresse an can_manage_player? (wie #update_email), die
  # uebrigen Stammdaten an `update_player` PLUS Heimatzugehoerigkeit (wie
  # #admin_player_update, siehe #master_data_writable_ids). Beides je Profil und
  # nicht einmal fuer den ganzen Lauf — der Bestand eines Vereins enthaelt auch
  # Zweitmitgliedschaften und Freigaben. Fuer VM und TM ist das dieselbe
  # Aufteilung wie in der Maske daneben: Adresse ja, Geburtsdatum,
  # Geschlecht und Nationalitaet nur ueber den Aenderungsantrag. Der Report
  # benennt jedes uebersprungene Feld mit Grund, statt es stillschweigend zu
  # verwerfen — sonst sieht eine gepflegte Spalte aus wie ein verlorener Upload.
  def vm_import
    club = resolve_vm_club
    return if performed?

    file = params[:file]
    upload_error = csv_upload_error(file)
    return render(json: { message: upload_error }, status: :unprocessable_entity) if upload_error

    players = club.players(include_deactivated: true)
    import = PlayerMasterDataImport.new(
      csv_content: file.read,
      players: players,
      email_writable_ids: players.select { |p| can_manage_player?(p) }.map(&:id),
      master_data_writable_ids: master_data_writable_ids(club, players),
      actor_id: current_user.id
    )
    report = import.call
    return render(json: { message: import.errors.join(' ') }, status: :unprocessable_entity) if report.nil?

    render json: report
  end

  private

  # Prüft das Wiedereinstellen als Expresslizenz und liefert die Liga, deren SBK
  # den Antrag erhält (dieselbe Auswahl wie request_license, siehe
  # Team#express_license_league). Rendert eine Absage selbst; der Aufrufer
  # fragt `performed?`. Die Rechteprüfung zuerst, sonst verrieten die übrigen
  # Absagen, ob ein fremdes Team gerade Expresslizenzen anbietet.
  def reenable_express_league(player, license)
    return render json: { message: 'Lizenz nicht gefunden.' }, status: :not_found if license.blank?

    team = Team.find_by(id: license['team_id'])
    unless team && may_manage_team?(current_user.permission_hash, team)
      return render json: { message: 'Keine Berechtigung für dieses Team!' }, status: :forbidden
    end

    express_league = team.express_license_league
    refusal = License.express_reenable_refusal(license, player:, team:) ||
              (express_league ? nil : 'Für diese Mannschaft ist derzeit keine Expresslizenz möglich.')
    return render json: { message: refusal }, status: :unprocessable_entity if refusal

    express_league
  end

  # Die Lizenzliste einer Liga sehen alle Vereine und Teams der Liga, also
  # auch die Kader der Gegner. Bis api#906 bekam jede Zeile den vollen
  # Player#full_hash der Spielerverwaltung: Geburtsdatum, E-Mail, Vereins-
  # historie, Deaktivierungs- und Namensverbergungsgrund, die ganze Lizenz-
  # historie samt Bearbeitern und Begruendungen, dazu die Begruendung einer
  # Sperre. Hier steht deshalb eine feste Liste genau der Felder, die
  # license-user-league-detail liest; alles andere faellt weg, auch was
  # build_license_items kuenftig ergaenzt. Admin und SBK haben fuer die volle
  # Sicht admin/leagues/:id/licenses.
  def user_license_list(teams, today: Time.find_zone('Europe/Berlin').today)
    teams.map do |team|
      team.merge(players: team[:players].map { |player| user_license_list_player(player, today) })
    end
  end

  def user_license_list_player(player, today)
    team_license = player.fetch(:team_license)
    {
      id: player[:id],
      first_name: player[:first_name],
      last_name: player[:last_name],
      adult_on: adult_on(player[:birthdate], today),
      team_license: {
        license: { gf_role: team_license[:license]['gf_role'] },
        last_status_id: team_license[:last_status_id],
        last_status_code: team_license[:last_status_code],
        approved_at: team_license[:approved_at],
        requested_at: team_license[:requested_at],
        released_at: team_license[:released_at],
        suspension: team_license[:suspension]&.slice(:scope_summary, :valid_until, :games_total, :remaining_games)
      }
    }
  end

  # Fuer das Minderjaehrigen-Symbol am gewaehlten Spieltag statt des
  # Geburtsdatums: der 18. Geburtstag. Mitgeliefert, solange er hoechstens ein
  # Jahr zurueckliegt, damit auch ein vergangener Spieltag der laufenden Saison
  # richtig markiert wird; aeltere Volljaehrige liefern kein Datum. `nil` heisst
  # also "seit ueber einem Jahr volljaehrig oder Geburtsdatum unbekannt", beides
  # ohne Symbol, wie bisher die currentAge-Pipe ohne Geburtsdatum.
  def adult_on(birthdate, today)
    return nil if birthdate.blank?

    eighteenth = birthdate.to_date.advance(years: 18)
    # Am 29.02. Geborene: advance landet im Nicht-Schaltjahr auf dem 28.02., die
    # Altersrechnung im Frontend (currentAge) zaehlt erst ab dem 01.03.
    eighteenth += 1 if birthdate.month == 2 && birthdate.day == 29 && eighteenth.day == 28
    eighteenth if eighteenth > today.prev_year
  end

  # Der History-Eintrag fuer handle_license_request, ausgelagert wegen
  # Metrics/CyclomaticComplexity. EXPRESS_WAIVED_KEY setzt erst der
  # Genehmigungszweig dort.
  #
  # FREE_REJECTION_KEY markiert die kostenfreie Ablehnung (nur Admin, oben
  # geprueft).
  #
  # REVOKED_REJECTION_KEY: Jeder `beantragt`-Eintrag von hier aus wird markiert
  # und startet die Karenzzeit damit nicht neu. Dieser Endpunkt ist Admin und
  # SBK vorbehalten, ein Verein beantragt hier also nie: Was hier entsteht, ist
  # immer eine Verwaltungskorrektur. Die erste Beantragung läuft über
  # request_license und bleibt unmarkiert.
  #
  # Bewusst nicht auf `abgelehnt -> beantragt` eingeengt. Der Weg aus
  # `erteilt` heraus ist der teurere Fall – dort ist die Gebühr sicher
  # angefallen –, und er ist real erreichbar: Die Lizenzübersicht wird einmal
  # geladen und nicht nachgeführt, ein Widerruf-Klick auf einer veralteten
  # Zeile schickt also `beantragt` auf eine inzwischen erteilte Lizenz. Siehe
  # License.grace_period_anchor.
  #
  # REAPPLIED_KEY (api#1062): „gelöscht → beantragt" zählt als Antrag. Für die
  # Fristen gilt trotzdem die erste Beantragung (Festlegung 23.12.2026); ein
  # neuer Zeitpunkt entsteht nur, wenn es vorher keinen Antrag gab
  # (License.application_time). Alle anderen Wege nach `beantragt` sind
  # Korrekturen.
  def license_request_entry(free_of_charge, previous_status_id = nil)
    status = params[:license_status_id].to_i
    entry = { license_status_id: status, reason: params[:reason] || '',
              created_by: current_user.id, created_at: Time.now }
    entry[License::REVOKED_REJECTION_KEY] = true if status == License::REQUESTED
    entry[License::REAPPLIED_KEY] = true if status == License::REQUESTED && previous_status_id == License::DELETED
    entry[License::FREE_REJECTION_KEY] = true if free_of_charge
    entry
  end

  # Der Verein aus `club_id`, geprueft gegen dieselben Rechte wie die
  # Vereinsspielerliste. Rendert im Fehlerfall selbst und liefert nil; der
  # Aufrufer bricht mit `return if performed?` ab.
  #
  # Eine Methode fuer Liste und Import, damit die beiden Zugaenge nicht
  # auseinanderlaufen koennen: Wer die Liste eines Vereins sieht, kommt auch an
  # dessen Import-Maske — was dort tatsaechlich geschrieben wird, entscheiden
  # anschliessend die Feldrechte.
  def resolve_vm_club
    ph = current_user.permission_hash
    club_id = params[:club_id]&.to_i
    unless club_id.present? && club_id > 0
      render json: { message: 'club_id fehlt.' }, status: :bad_request
      return nil
    end

    unless club_list_access?(ph, club_id)
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
      return nil
    end

    club = Club.find_by(id: club_id)
    unless club
      render json: { message: 'Verein nicht gefunden.' }, status: :not_found
      return nil
    end

    club
  end

  # season_id → league_id → aggregierte Stats aus allen beendeten Spielen mit
  # diesem Spieler in der Aufstellung. current_season: true rechnet nur die
  # laufende Saison, false alle übrigen (inkl. Ligen ohne season_id — deren
  # Wert landet wie bisher unter season_id 0).
  def stats_by_season(player_id, current_season_id, current_season:)
    # Top-Level-Containment (players @> …) statt players->'home' @> …, damit
    # der GIN-Index auf games.players greift (Expression-Queries nutzen einen
    # Spalten-Index nicht).
    games = Game
            .joins(game_day: { league: :game_operation })
            .where(ended: true)
            .where(
              'players @> ? OR players @> ?',
              { home: [{ player_id: player_id.to_i }] }.to_json,
              { guest: [{ player_id: player_id.to_i }] }.to_json
            )
    # leagues.season_id ist eine String-Spalte.
    games = if current_season
              games.where(leagues: { season_id: current_season_id.to_s })
            else
              games.where('leagues.season_id IS NULL OR leagues.season_id <> ?', current_season_id.to_s)
            end
    games = games.includes(game_day: { league: :game_operation })

    by_season = {}

    games.each do |game|
      scorer_data = game.evaluate_scorer[player_id]
      next if scorer_data.nil?

      league      = game.game_day.league
      season_id   = league.season_id.to_i
      league_id   = league.id

      by_season[season_id] ||= {}
      # Nur numerische Aggregate + IDs cachen — Anzeige-Namen löst #stats
      # frisch auf (siehe entry_with_names), damit Umbenennungen nicht bis
      # zum TTL-Ablauf stale bleiben.
      entry = by_season[season_id][league_id] ||= {
        league_id:,
        team_id: scorer_data[:team_id],
        games: 0, goals: 0, assists: 0, penalty_minutes: 0
      }

      entry[:games]           += 1
      entry[:goals]           += scorer_data[:goals]
      entry[:assists]         += scorer_data[:assists]
      entry[:penalty_minutes] += (scorer_data[:penalty_2]       * 2) +
                                 (scorer_data[:penalty_2and2]   * 4) +
                                 (scorer_data[:penalty_5]       * 5) +
                                 (scorer_data[:penalty_10]      * 10) +
                                 (scorer_data[:penalty_ms_tech] + scorer_data[:penalty_ms_full] +
                                  scorer_data[:penalty_ms1]     + scorer_data[:penalty_ms2] +
                                  scorer_data[:penalty_ms3]) * 25
    end

    by_season
  end

  # Reichert einen gecachten (rein numerischen) Liga-Eintrag mit frisch
  # aufgelösten Anzeige-Namen an.
  #
  # Ligen ohne öffentliche Scorerliste (enable_scorer, U13 und jünger) ohne
  # Tore und Vorlagen, sonst ergäbe sich über die durchzählbaren Spieler-IDs
  # die Liste, die leagues#scorer nicht ausliefert. Nach dem Cache, damit ein
  # Umschalten der Liga sofort wirkt.
  def entry_with_names(entry, leagues_by_id, team_names)
    league = leagues_by_id[entry[:league_id]]
    entry.merge(
      league_name:    league&.name,
      league_slug:    league && "#{league.id}-#{league.short_name&.parameterize}",
      game_operation: league&.game_operation&.short_name,
      team_name:      team_names[entry[:team_id]]
    ).merge(league&.enable_scorer ? {} : { goals: nil, assists: nil })
  end

  # Wer eine Vereinszugehörigkeit angelegt oder beendet hat, wird beim Anlegen
  # und beim Beenden in den Eintrag geschrieben (created_by, valid_set_by) und
  # reist auch schon im JSON mit – aber nur als Konto-ID und damit unlesbar.
  # Nachvollziehbar wird ein Transfer oder eine Freigabe erst mit dem Namen.
  # Einträge aus dem Altbestand tragen die Schlüssel nicht, dort bleibt es leer.
  #
  # Aufgelöst wird für jeden, der das Profil ohnehin öffnen darf. Eine engere
  # Fassung (nur Admin und zuständige SBK) wäre in genau dieser Antwort schon
  # widerlegt: Player#full_hash löst für die Lizenzhistorie created_by_name
  # ungeprüft auf, und die Profilmaske zeigt es an – Vereins- und Teammanager
  # sehen dort seit langem, welches Verbandskonto eine Lizenz genehmigt hat.
  # Eine Ausnahme allein für die Vereinseinträge wäre eine Regel, die dieselbe
  # Maske an der Nachbarzeile bricht.
  #
  # Ausgegeben wird der Name ohne Benutzernamen, anders als bei der
  # Lizenzhistorie: Angemeldet wird sich in diesem Projekt allein über den
  # Benutzernamen, und für die Frage "wer war das" trägt der Name zusammen mit
  # der ID die Aussage bereits.
  def resolve_club_actor_names!(hash)
    entries = Array(hash[:clubs])
    # Strukturell kaputte Eintraege (kein Objekt) ueberspringen, wie in
    # Player#home_club_entry: In diesem Bestand liegen solche Eintraege, und ohne
    # den Riegel bricht jeder Leser darueber ab. Eine Namensanzeige darf die
    # ganze Profilmaske nicht mitreissen.
    memberships = entries.select { |c| c.is_a?(Hash) }
    return if memberships.empty?

    # Die IDs stammen aus JSONB und sind nicht typgarantiert: Ein Altbestand mit
    # "42" statt 42 wuerde von User.where gefunden (ActiveRecord castet), aber
    # unter dem Integer-Schluessel abgelegt und beim Nachschlagen verfehlt. Die
    # Maske behauptete dann "Name nicht verfuegbar" fuer ein Konto, das gerade
    # geladen wurde.
    ids = memberships.flat_map { |c| [c['created_by'], c['valid_set_by']] }
                     .filter_map { |v| Integer(v, exception: false) }.uniq

    names = resolve_user_names(ids)

    # Auf Kopien statt auf den Eintraegen selbst: full_hash legt unter clubs das
    # AR-Attribut ab, kein Duplikat. Ein spaeteres save wuerde die reinen
    # Anzeigenamen sonst in die Mitgliedschaft schreiben, wo sie beim naechsten
    # Umbenennen still veralten. Kaputte Eintraege bleiben unveraendert stehen,
    # damit die Antwort nichts verliert.
    hash[:clubs] = entries.map do |c|
      next c unless c.is_a?(Hash)

      c.merge(
        'created_by_name' => names[c['created_by'].to_i],
        'valid_set_by_name' => names[c['valid_set_by'].to_i],
        # Freigabe, die über ihr Datum hinaus bis zum Saisonwechsel läuft (api#1062).
        'until_season_switch' => Player.runs_until_season_switch?(c)
      )
    end
  end

  # fullname ist bei einem Konto ohne Vor- und Nachnamen ein blosses Leerzeichen
  # und nicht nil -- User validiert die beiden Felder nicht. Ungefiltert waere
  # das im Frontend ein "gueltiger" Name, der nichts aussagt und zugleich den
  # Rueckfall auf die Konto-ID verdeckt. Gleiches Muster wie in
  # ClubsController#managers.
  def resolve_user_names(ids)
    return {} if ids.empty?

    User.where(id: ids).index_by(&:id).transform_values { |u| u.fullname.strip.presence }
  end

  # Lesender Zugriff auf ein Profil und das Pflegen der E-Mail-Adresse: hier
  # zählt der Teammanager mit, er stellt aus diesem Bestand seinen Kader auf.
  def can_manage_player?(player)
    ph = user_permission_hash
    ph[:admin].present? || sbk_can_access_player?(ph, player) ||
      vm_can_access_player?(ph, player) || tm_can_access_player?(ph, player)
  end

  # Kann diese Stelle den Treffer der Spielersuche ueberhaupt oeffnen, und wenn
  # nicht: wer ist zustaendig?
  #
  # Die Suche laeuft bewusst ueber den gesamten Bestand — eine Landes-SBK muss
  # eine zuziehende Person finden koennen, sonst kaeme kein Transfer zustande
  # (siehe #global_search). Das Profil selbst haengt an `can_manage_player?`, also
  # fuer die SBK am Heimat-Spielbetrieb und fuer VM/TM an einer heute gueltigen
  # Vereinszugehoerigkeit. Die Trefferliste bot deshalb Links an, die die Maske
  # mit 403 abweist, und der generische 403-Zweig des Frontends warf dabei auf die
  # Startseite: aus jedem Treffer eines anderen Landesverbands wurde ein Rauswurf
  # samt verlorener Suche.
  #
  # Bewusst dieselbe Methode wie #admin_player und nicht eine eigene Fassung: Nur
  # so koennen Kennzeichnung und Absage nicht auseinanderlaufen. Eine Verkuerzung
  # auf `sbk_can_access_player?` waere naheliegend und falsch — sie sperrte jede
  # Doppelrolle aus den Profilen des eigenen Vereins aus.
  #
  # `manageable` steht an JEDEM Treffer, auch am oeffenbaren. Ein Feld, das nur im
  # Absagefall mitkommt, waere im Frontend nicht von „alte Antwort ohne dieses
  # Feld" zu unterscheiden, und die Liste wuerde im Zweifel wieder verlinken.
  # `responsible` dagegen nur dort, wo es etwas zu sagen hat.
  #
  # `responsible` bleibt aus ZWEI Gruenden leer, und das Frontend darf deshalb
  # keinen davon behaupten: ohne gueltige Heimat-Zugehoerigkeit (dieselbe Luecke,
  # die schon `sbk_can_access_player?` sperrt, api#389) und bei einem Heimatverein,
  # fuer den kein Spielbetrieb zustaendig ist (`Club#main_game_operation_id` ist
  # dort bewusst nil, siehe dort; Stand 2026 rund zwei Dutzend Vereine). Der
  # Hinweis nennt dann keinen Verband, statt einen zu erfinden.
  #
  # Stichtag `Date.today` wie in `sbk_can_access_player?`: Zwei verschiedene
  # Uhren fuer dieselbe Frage ergaeben um Mitternacht eine Kennzeichnung, die der
  # Maske dahinter widerspricht.
  def search_scope_hint(player)
    return { manageable: true } if can_manage_player?(player)

    { manageable: false,
      responsible: player.home_club(Date.today)&.home_game_operation&.name }
  end

  # Der Rechte-Hash je Anfrage nur einmal: #global_search prueft bis zu 20 Treffer
  # in einer Antwort, und jeder Aufruf von User#permission_hash laeuft ueber
  # `League.current_season.pluck(:id)`. Innerhalb einer Anfrage aendern sich die
  # Rechte nicht, gecacht wird auf der Controller-Instanz und damit nur fuer sie.
  #
  # Gilt fuer die Rechtepruefungen rund um ein Spielerprofil, die hier darunter
  # stehen; die uebrigen Aktionen des Controllers lesen den Hash weiterhin direkt.
  def user_permission_hash
    @user_permission_hash ||= current_user.permission_hash
  end

  # Deaktivieren und Reaktivieren dagegen nicht: Die Deaktivierung nimmt das
  # Profil aus der Spielerliste des Vereins und damit aus der Auswahl beim
  # Lizenzantrag (`Club#players` filtert auf `Player.active`, siehe
  # Player#deactivate!). Sie ordnet also den Bestand des Vereins und nicht die
  # Aufstellung einer Mannschaft. Dieselben Rollen wie beim Anlegen; der
  # Vereinsbezug kommt hier aus der heute gültigen Zugehörigkeit der Person,
  # nicht aus einem übergebenen Verein.
  def can_deactivate_player?(player)
    ph = user_permission_hash
    ph[:admin].present? || sbk_can_access_player?(ph, player) ||
      vm_can_access_player?(ph, player) || tm_can_manage_players?(ph, player)
  end

  # Ob DIESES Konto den Deaktivierungs-Schalter DIESES Profils bedienen darf.
  # Gespiegelt wird die Prüfung der Aktion, die als nächste ansteht: Am aktiven
  # Profil ist das `deactivate`, am deaktivierten `reactivate` -- und die lässt
  # zusätzlich `sbk_can_undo_deactivation?` durch, weil eine Deaktivierung von
  # vor api#472 die Heimat-Zugehörigkeit gestempelt hat und die reguläre
  # Prüfung ab dem Tag danach nein sagt. Ohne diesen Zweig verschwände für die
  # SBK genau an den Profilen der Knopf, für die der Endpunkt ihn hat.
  def can_toggle_deactivation?(player)
    return can_deactivate_player?(player) if player.deactivated_at.nil?

    can_deactivate_player?(player) || sbk_can_undo_deactivation?(user_permission_hash, player)
  end

  # Obergrenze des internen Vermerks zur Anonymisierung. Eine reine
  # Anwendungsregel, die Spalte selbst ist ein unbegrenztes `character varying`:
  # Der Vermerk ist ein Aktenzeichen, kein Freitextfeld, und die Maske begrenzt
  # dasselbe ueber `maxlength`.
  PUBLIC_LAST_NAME_REASON_LIMIT = 255

  # Ausdruecklich nur die Verbandsverwaltung: Die Anonymisierung ist die Antwort
  # auf einen Betroffenenantrag und wird an der Geschaeftsstelle entschieden,
  # nicht in der SBK eines einzelnen Spielbetriebs und erst recht nicht im
  # Verein.
  #
  # Gemeint ist die Rolle, nicht ihr Spielbetrieb: Auch ein auf einen Verband
  # gescoptes Admin-Konto darf schalten, und es schaltet dann verbandsuebergreifend
  # -- die Anonymisierung wirkt ueber alle Spielbetriebe hinweg, ein auf einen
  # Verband begrenzter Schalter ergaebe keinen Sinn. Das ist dieselbe
  # Schreibweise wie an den uebrigen rund zwanzig Admin-Pruefungen im Bestand.
  def can_hide_public_last_name?
    user_permission_hash[:admin].present?
  end

  # Antwort auf beide Schalter, in der Form des Profils: Die Maske uebernimmt
  # sie unveraendert (`this.player = updated`), wie bei deactivation_toggle_hash.
  def public_last_name_toggle_hash(player)
    player.full_hash(false, false, false)
          .merge(can_deactivate: can_toggle_deactivation?(player),
                 can_hide_public_last_name: can_hide_public_last_name?)
  end

  # Die Antwort auf `deactivate` und `reactivate`. Sie trägt dasselbe
  # `can_deactivate` wie das Profil selbst, weil die Maske sie ungefiltert
  # übernimmt (`this.player = updated`) und daraus den Gegenknopf ableitet.
  # Ohne das Feld griff dort der Rückfall auf das globale Rollen-Flag
  # `player_deactivate`, und das ist für einen reinen Teammanager false: Nach
  # dem Deaktivieren fehlte ihm „Reaktivieren" bis zum nächsten Seitenaufruf.
  # `can_hide_public_last_name` faehrt mit, obwohl dieser Weg mit der Anonymisierung
  # nichts zu tun hat: Die Maske uebernimmt die Antwort ungefiltert, und die
  # Pruefung dort hat bewusst KEINEN Rueckfall auf ein Rollen-Flag (anders als
  # `can_deactivate`, siehe oben). Ohne das Feld verschwaende der
  # Anonymisierungsabschnitt nach einem Klick auf Deaktivieren still aus dem
  # geoeffneten Profil, bis jemand die Seite neu laedt.
  def deactivation_toggle_hash(player)
    player.full_hash(false, false, false)
          .merge(can_deactivate: can_toggle_deactivation?(player),
                 can_hide_public_last_name: can_hide_public_last_name?)
  end

  # Hat der Verein Anlegen, Deaktivieren und Reaktivieren seinen
  # Teammanager*innen geöffnet (`clubs.team_managers_manage_players`), zählt
  # die TM-Zugehörigkeit hier mit – aber nur zu den Vereinen, die den Schalter
  # tatsächlich gesetzt haben. Wer in zwei Vereinen Teammanager ist,
  # entscheidet damit im einen und im anderen nicht, und zwar genau so, wie es
  # die Doppelrolle VM/TM schon heute tut.
  #
  # Die Vereinsliste wird vor `membership_grants_access?` auf die
  # freigeschalteten Vereine eingeschränkt und nicht danach: Sonst gäbe eine
  # Zugehörigkeit zu einem nicht freigeschalteten Verein den Zugriff auf ein
  # Profil, das zusätzlich in einem freigeschalteten Verein steht.
  def tm_can_manage_players?(ph, player)
    club_ids = tm_club_ids(ph)
    return false if club_ids.empty?

    freigeschaltet = Club.where(id: club_ids, team_managers_manage_players: true).pluck(:id)
    return false if freigeschaltet.empty?

    membership_grants_access?(player, freigeschaltet)
  end

  # Eigene Meldung statt „Keine Berechtigung.", wenn der Zugriff genau daran
  # scheitert, dass hier ein Teammanager steht: Die Oberfläche zeigt ihm die
  # Knöpfe nicht, ein noch offener Tab oder ein direkter Aufruf landet hier.
  #
  # Vereinsbezogen und nicht über die Rollen des Kontos, damit der Hinweis auch
  # die Doppelrolle trifft (VM in einem Verein, TM in einem anderen -- der Fall
  # in club_test.rb, „wer VM des einen und TM im anderen Verein ist"). Für jede
  # andere Rolle wäre der Hinweis falsch, die ist schlicht nicht zuständig.
  #
  # Die Meldung nennt den Grund seit dem Vereinsschalter genauer: Nicht das
  # System behält das Recht dem Vereinsmanager vor, sondern dieser Verein hat
  # es nicht freigegeben. Der Hinweis auf die Vereinsverwaltung ist die einzige
  # Stelle, an der ein Teammanager erfährt, dass sich daran etwas ändern lässt.
  def deactivation_denied_message(player)
    ph = user_permission_hash
    if tm_can_access_player?(ph, player) && !vm_can_access_player?(ph, player)
      'Deaktivieren und Reaktivieren hat dieser Verein dem Vereinsmanager vorbehalten. ' \
        'Er kann es in der Vereinsverwaltung für Teammanager*innen freigeben.'
    else
      'Keine Berechtigung.'
    end
  end

  def creation_denied_message(club)
    ph = user_permission_hash
    if tm_can_access_club?(ph, club.id) && !ph[:vm].to_a.include?(club.id)
      'Spieler*innen anlegen hat dieser Verein dem Vereinsmanager vorbehalten. ' \
        'Er kann es in der Vereinsverwaltung für Teammanager*innen freigeben.'
    else
      'Keine Berechtigung'
    end
  end

  def vm_can_access_player?(ph, player)
    return false unless ph[:vm].present?

    membership_grants_access?(player, ph[:vm])
  end

  def tm_can_access_player?(ph, player)
    club_ids = tm_club_ids(ph)
    return false if club_ids.empty?

    membership_grants_access?(player, club_ids)
  end

  # Gibt eine Zugehörigkeit zu einem dieser Vereine HEUTE Zugriff auf das Profil?
  #
  # Beide Zweige lasen vorher den rohen clubs-Hash: Wer je Mitglied war, blieb
  # dauerhaft zuständig, also auch `deactivate!`-bar. Am 16.07.2026 haben drei
  # VM-Konten so 68 Spieler deaktiviert, deren offene Heimatzugehörigkeit einem
  # anderen Verein gehörte. `deactivate!` schließt dann alle Zugehörigkeiten und
  # setzt die laufenden Lizenzen (APPROVED/REQUESTED) auf DELETED; weil
  # `Club#players` über `Player.active` filtert, fiel das Profil danach aus der
  # Vereinsspielerliste des echten Vereins und stand in dessen VM-Liste nur noch
  # hinter dem Deaktiviert-Schalter (#309). Stand 16.08.2026 waren rund 4.500
  # aktive Spieler auf diesem Weg für einen Altverein erreichbar.
  #
  # Zwei Fälle zählen, wortgleich zu
  # `Admin::PlayerChangeRequestsController#membership_grants_access?` und zu
  # `Club#players(include_deactivated: true)`, aus dem die VM-Spielerliste kommt:
  #
  # (a) Die Zugehörigkeit gilt noch. Stichtag ist `Date.current` über
  #     `membership_current?` (aus `LicenseAccessScope`), nicht `Time.now`: Eine
  #     heute um 23:59 endende Zugehörigkeit gilt heute noch. Diese Methode ist
  #     zugleich die einzige Stelle, die ein unlesbares `valid_until` aus dem
  #     Altbestand („unbekannt", „0000-00-00") als Datenfehler meldet, statt die
  #     Rechteprüfung mit einem 500er abzubrechen. Genau das wäre hier sonst neu
  #     entstanden: Der VM/TM-Zweig hat vorher überhaupt kein Datum gelesen.
  # (b) Sie wurde erst von DIESER Deaktivierung geschlossen. `deactivate!`
  #     stempelt auch die eigene, gültige Mitgliedschaft; ohne (b) verlöre der
  #     Verein mit dem Klick auf „Deaktivieren" den Zugriff auf sein eigenes
  #     Profil und käme weder an die Daten noch an `reactivate`.
  #     `membership_closed_by_deactivation?` verlangt Stempel UND Zeitfenster der
  #     laufenden Deaktivierung, eine 2019 beendete Mitgliedschaft erfüllt das
  #     nicht.
  #
  # Ohne beides bleibt ein kleiner Altbestand: Deaktivierungen aus der Zeit vor
  # dem `valid_set_by`-Stempel und Profile ohne jede gültige Zugehörigkeit (Stand
  # 16.08.2026 zwölf Fälle). Sie liegen ab hier bei Admin und bundesweiter SBK,
  # denn ohne gültige Heimat findet auch `sbk_can_access_player?` nichts. Das ist
  # dieselbe Grenze wie in #391 und #399.
  def membership_grants_access?(player, club_ids)
    Array(player.clubs).any? do |entry|
      # Strukturell kaputter Eintrag (kein Objekt): zählt nicht als
      # Mitgliedschaft, wird aber gemeldet statt still verworfen, wie in
      # `LicenseAccessScope#player_in_team_clubs?`.
      unless entry.is_a?(Hash)
        report_license_data_defect("player_clubs_entry_broken/#{player.id}",
                                   "Spieler##{player.id}: clubs-Eintrag ist kein Objekt (#{entry.class})")
        next false
      end
      next false if entry['club_id'].blank?
      next false unless club_ids.include?(entry['club_id'].to_i)

      membership_current?(player, Player.effective_valid_until(entry)) ||
        player.membership_closed_by_deactivation?(entry)
    end
  end

  # Die Anlage bricht ab, sobald es zu Vorname, Nachname und Geburtsdatum schon
  # ein Profil gibt. Bisher nannte die Meldung nur dessen id, und die führt einen
  # Vereinsmanager nirgendwohin: Ein Profil eines fremden Vereins kann er nicht
  # aufrufen. Deshalb nennt die Meldung jetzt den nächsten Schritt; die id bleibt
  # als Referenz für die SBK.
  #
  # Die Deaktivierung ist dabei keine Sackgasse mehr und deshalb auch nicht mehr der
  # erste Zweig: Seit sie nur noch eine Kennzeichnung der Vereinsansicht ist, steht das
  # Profil weiterhin in der VM-Liste des eigenen Vereins
  # (`Club#players(include_deactivated: true)`) und ist über die Spielersuche des
  # Transferantrags findbar und transferierbar. Ein Verweis an die SBK wäre jetzt ein
  # unnötiger Umweg; die Kennzeichnung ist nur noch ein Zusatz zum jeweiligen Weg.
  def duplicate_player_message(player, club_id)
    hint = player.deactivated_at.present? ? ' Das Profil ist derzeit deaktiviert.' : ''

    if own_club_membership?(player, club_id)
      "Für diese Person gibt es bereits ein Spielerprofil in diesem Verein (Spieler-ID #{player.id})." \
        "#{hint} Bitte in der Spielerliste des Vereins danach suchen."
    else
      "Für diese Person gibt es bereits ein Spielerprofil in einem anderen Verein (Spieler-ID #{player.id})." \
        "#{hint} Ein Vereinswechsel läuft über einen Transferantrag. Bei Rückfragen bitte die zuständige " \
        'SBK kontaktieren.'
    end
  end

  # Nur eine noch laufende Zugehörigkeit zählt: Eine abgelaufene würde den
  # Vereinsmanager in seine eigene Spielerliste schicken, wo das Profil nicht
  # mehr auftaucht.
  #
  # Ausnahme ist die Zugehörigkeit, die eine Deaktivierung von vor api#472
  # geschlossen hat. Solche Profile stehen sehr wohl in der VM-Liste, weil
  # `Club#players(include_deactivated: true)` genau diesen Fall mitnimmt – ohne die
  # Ausnahme schickte die Meldung den Vereinsmanager für seine eigenen Altfälle in
  # einen Transferantrag gegen sich selbst. Dieselben zwei Fälle prüft
  # `membership_grants_access?`.
  def own_club_membership?(player, club_id)
    return false unless club_id.positive?

    Array(player.clubs).any? do |entry|
      next false unless entry.is_a?(Hash)
      next false unless entry['club_id'].to_i == club_id

      membership_current?(player, Player.effective_valid_until(entry)) ||
        player.membership_closed_by_deactivation?(entry)
    end
  end

  def sanitize_deactivation_reason(raw)
    value = raw.is_a?(String) ? raw.strip.slice(0, 255) : nil
    return nil if value.blank?
    # Player::DEACTIVATION_REASONS ist die gemeinsame Quelle: reactivate! muss
    # genau die Gründe erkennen, die hier durchkommen, sonst bleibt beim
    # Reaktivieren der Lizenz-Verlauf auf "gelöscht" stehen.
    return value if Player::DEACTIVATION_REASONS.include?(value)
    return value if value.start_with?('Sonstiges: ') && value[11..].strip.present?

    :invalid
  end

  # Der clubs-Hash enthält nach jedem Heimatvereinswechsel MEHRERE Einträge mit
  # home_club: true – der alte bekommt ein valid_until gestempelt, der neue kommt
  # hinten dran. Ein ungefiltertes find traf deshalb den abgelaufenen Alt-Eintrag
  # und prüfte dessen Spielbetrieb gegen den Scope: Wer aus einem anderen Verband
  # (oder einem Ablage-Verein) zugezogen war, blieb für die eigene SBK gesperrt.
  # Player#home_club verwirft abgelaufene Einträge und nimmt den letzten
  # gültigen, ist also die kanonische Quelle für den Heimatverein.
  #
  # Ohne gültige Heimat-Zugehörigkeit bleibt das Profil für die Landes-SBK
  # gesperrt. Das ist entschieden (api#389): ein Datenproblem, das über die
  # Datenpflege gelöst wird, nicht über die Rechteregel. Einzige Ausnahme ist die
  # Rücknahme einer Deaktivierung, siehe sbk_can_undo_deactivation?.
  def sbk_can_access_player?(ph, player)
    return false unless ph[:sbk].present?
    return true if ph[:sbk].include?(0)

    home_club = player.home_club(Date.today)
    return false unless home_club

    ph[:sbk].include?(home_club.main_game_operation_id)
  end

  # Darf diese Stelle den Spieler in DIESEN Verein setzen (transfer)?
  #
  # Seit die Freigabe nur noch (a) prueft, ist der Transfer der einzige Aufrufer:
  # Er schreibt einen Eintrag mit `home_club: true`, die Freigabe nicht.
  #
  # Beide Aktionen prüften vorher nur, OB jemand eine Spielbetriebsrolle hat,
  # nicht WELCHEN Spielbetrieb. Eine auf einen Verband beschränkte Rolle konnte
  # damit ein beliebiges fremdes Profil in einen Verein des eigenen Verbands
  # transferieren — und war danach über den frisch geschriebenen
  # `home_club: true` regulär für dieses Profil zuständig. Die Verschärfungen aus
  # #391 und #394 begrenzten damit nur den bequemen Weg, nicht den Zugriff.
  #
  # Zwei Bedingungen, beide nötig:
  #
  #   (a) Zuständigkeit für den Spieler VORHER, also über seinen aktuell
  #       gültigen Heimatverein. Ohne (a) bleibt der Transfer der Weg, sich
  #       Zuständigkeit überhaupt erst zu verschaffen.
  #   (b) Der ZIELVEREIN liegt im eigenen Spielbetrieb.
  #
  # Damit gilt für eine Landes-SBK genau die fachliche Regel: direkt bewegen darf
  # sie nur, wenn Heimat- UND Zielverein in ihrem Spielbetrieb liegen. Der Wechsel
  # über Spielbetriebe hinweg läuft über den Transferantrag (`TransferRequest`)
  # mit LV-Freigabe oder über die bundesweite SBK.
  #
  # Ein Profil ohne gültigen Heimatverein (Altbestand) fällt durch (a) und bleibt
  # damit Admin und bundesweiter SBK vorbehalten. Das ist kein Sonderfall des
  # Alltags: Jeder Weg, der eine Heimat-Mitgliedschaft schließt (`transfer` hier,
  # `Player#transfer`, die TransferRequest-Verarbeitung), öffnet im selben Vorgang
  # die neue. Für die verbleibenden Altfälle ist die Zuständigkeit ohnehin nicht
  # eindeutig bestimmbar, siehe #399.
  #
  # Eine Deaktivierung gehört seit api#472 nicht mehr dazu: `Player#deactivate!`
  # setzt nur noch die Kennzeichnung und lässt die Zugehörigkeit offen, gerade
  # damit das Profil transferierbar bleibt. Geschlossene Heimat-Einträge gibt es
  # deshalb nur noch aus der Zeit davor.
  #
  # (b) bewusst als reiner Vergleich mit `main_game_operation_id` und NICHT über
  # `readable_by_game_operations?`: Eine Vereins-Freigabe (`StateAssociationRelease`)
  # macht einen fremden Verein lesbar, sie holt ihn aber nicht in den eigenen
  # Spielbetrieb. Ein Wechsel dorthin bleibt ein Wechsel über Spielbetriebe
  # hinweg und gehört damit in den Transferantrag oder zur bundesweiten SBK.
  # Freigaben regeln Einsicht, nicht Zugehörigkeit.
  #
  # Ein Verein ohne Landesverband hat `main_game_operation_id == nil` und liegt
  # damit in keinem Scope. Das ist gewollt: Diese Vereine (Ablage-Bestand)
  # bleiben wie die Profile ohne Heimatverein der bundesweiten Rolle vorbehalten.
  def sbk_may_move_player?(ph, player, club)
    return false unless sbk_can_access_player?(ph, player)
    return true if ph[:sbk].include?(0)

    ph[:sbk].include?(club.main_game_operation_id)
  end

  # Freigabe (Zweitspielrecht) über das Spielerprofil: Zugehörigkeit und
  # Vorgangszeile entstehen gemeinsam oder gar nicht.
  #
  # Warum es die Vorgangszeile überhaupt braucht: Fachlich ist das dieselbe
  # Freigabe wie über den Antragsweg. `TransferRequest#execute_release!` schreibt
  # genau denselben clubs-Eintrag, führt aber einen Vorgang mit. Über das Profil
  # erteilt, stand die Freigabe bisher nur in players.clubs -- die Übersicht
  # „Transferanträge" liest transfer_requests und zeigte sie deshalb nie an.
  #
  # Angelegt wie bei der Direktzuweisung
  # (Admin::TransferRequestsController#direct_assign): als bereits
  # abgeschlossener Vorgang, `direct: true`, genehmigendes Konto ist das
  # handelnde. Ein Freigabeschritt des abgebenden Vereins hat hier nicht
  # stattgefunden und wird deshalb auch nicht behauptet.
  # Darf diese Stelle eine Deaktivierung zurücknehmen?
  #
  # Das Problem: `Player#deactivate!` stempelte ALLE Zugehörigkeiten, auch die
  # Heimat. Ab dem Tag danach fand `sbk_can_access_player?` keinen gültigen
  # Heimatverein mehr und sagte nein — eine Landes-SBK durfte deaktivieren, aber
  # ihre eigene Entscheidung nicht zurücknehmen (gemessen, nicht vermutet).
  #
  # Vergangenheitsform, und das ist wichtig: Seit api#472 lässt `deactivate!` die
  # Zugehörigkeiten offen. Dieser Zweig trägt den Altbestand von davor, für alles
  # Spätere ist er wirkungslos. Wer ihn als Beleg dafür heranzieht, was
  # `deactivate!` heute tut, irrt sich.
  #
  # Die Regel ist deshalb nicht „irgendein früherer Heimatverein", sondern:
  # **Zuständig ist, wer für das Profil zuständig WÄRE, sobald es wieder aktiv
  # ist.** Also genau die reguläre Prüfung, angewandt auf den Stand, den
  # `reactivate!` herstellt. Das macht drei Fehlerquellen gegenstandslos, an denen
  # frühere Fassungen dieses Zweigs gescheitert sind:
  #
  #   - Kein ODER über mehrere geschlossene Einträge. `deactivate!` schließt auch
  #     eine offene Altlast-Heimat eines fremden Verbands; die zählte sonst mit und
  #     verschaffte diesem Verband Zugriff samt `full_hash`.
  #   - Kein Sortieren nach `valid_until`. Diese Werte sind nach einer
  #     Deaktivierung identisch (alle in derselben Millisekunde gestempelt), der
  #     Vergleich fiel also auf die Array-Position zurück — und die ist nicht
  #     chronologisch (`Player#_merge_clubs` sortiert nach `created_at`).
  #   - Keine zweite Definition von „Heimatverein". Maßgeblich ist dieselbe
  #     Methode, die auch nach der Rücknahme gilt.
  #
  # Wer nach der Rücknahme nicht zuständig wäre, hat hier nichts zu entscheiden:
  # `reactivate` antwortet mit `full_hash`, ein weiter gefasster Zweig wäre also
  # ein Lesepfad auf die Profildaten, die api#389 zurückhält.
  def sbk_can_undo_deactivation?(ph, player)
    return false unless ph[:sbk].present?
    return true if ph[:sbk].include?(0)

    sbk_can_access_player?(ph, player_after_reactivation(player))
  end

  # Der Spieler, wie er nach `reactivate!` aussähe: Zugehörigkeiten, die DIESE
  # Deaktivierung geschlossen hat, sind wieder offen. Nur eine Kopie im Speicher,
  # nichts wird gespeichert.
  #
  # `restore_membership_validity` ist private, deshalb hier dieselbe Wirkung: das
  # gestempelte `valid_until` entfernen bzw. auf die vor der Deaktivierung
  # gesicherte Befristung zurücksetzen (Player::VALID_BEFORE_DEACTIVATION).
  def player_after_reactivation(player)
    # Keine id setzen: Der Prüfpfad liest sie nicht, und ohne sie kann die Kopie
    # nirgends mit einem gespeicherten Datensatz verwechselt werden.
    restored = player.dup
    restored.clubs = (player.clubs || []).map do |entry|
      next entry unless player.membership_closed_by_deactivation?(entry)

      copy = entry.deep_dup
      saved = copy.delete(Player::VALID_BEFORE_DEACTIVATION)
      copy['valid_until'] = saved && saved['valid_until']
      copy
    end
    restored
  end

  def player_params
    params.require(:player).permit(:birthdate, :first_name, :last_name, :gender, :nation_id, :email)
  end

  # Setting.season_start_year statt eines eigenen Parsers: Vorher stand hier
  # `seasons[...]['name'].split('/').first.to_i`, und das war doppelt anfällig.
  # Bei einem blanken String unter der Saison liefert String#[]('name') still nil.
  # Und `split('/').first` verlangt, dass der Name mit den Ziffern BEGINNT — bei
  # „Saison 2026/27" ergibt `'Saison 2026'.to_i` eine 0. Genau diese Schreibweise
  # kommt im Bestand vor (Setting.season_start_year nennt beide). In beiden Fällen
  # fiel die Gültigkeit still auf das Kalenderjahr, die Lizenz war also ein Jahr zu
  # kurz gültig und konnte im Genehmigungsmoment schon abgelaufen sein.
  #
  # Ohne lesbares Jahr bleibt es beim Kalenderjahr, aber nicht mehr stumm: Hier
  # entstehen geschriebene Daten (`licenses[..]['valid_until']`), und ohne Signal
  # erfährt niemand davon. Bewusst kein 422: Eine Fehlkonfiguration im Saisonnamen
  # darf die Lizenzerteilung nicht blockieren, das wäre ein Betriebsausfall als
  # Antwort auf einen Tippfehler.
  def default_license_valid_until(season_id)
    date = Setting.deadline_in_season('license_valid_until', season_id)
    return date if date

    if defined?(Sentry)
      Sentry.capture_message("Lizenz-Gueltigkeit ohne Saisonjahr (season_id=#{season_id}), " \
                             'faellt auf das Kalenderjahr zurueck')
    end
    Setting.deadline_date('license_valid_until', Date.current.year)
  end
end
