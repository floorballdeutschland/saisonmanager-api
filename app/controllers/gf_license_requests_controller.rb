# Zweitlizenz- und Tauschanträge für Vereine (VM/TM) und das Kontingent auf der
# Teamseite (#1063).
class GfLicenseRequestsController < ApplicationController
  include GfRequestClubFlags
  include GfPersonEmailParams

  # Schalter aus: Neue Anträge entstehen nicht mehr, offene laufen weiter
  # (Liste, Zustimmungen, Rückzug, Upload; Festlegung 23.12.2026).
  before_action :require_enabled, only: %i[create_swap]

  # GET user/gf_license_requests
  # Eigene Anträge (antragstellender Verein bzw. Mannschaft) und Zustimmungen,
  # die beim eigenen Verein ausstehen.
  def index
    visible = gf_requests_scope.select { |r| visible?(r) }
    render json: visible.map { |r| request_json(r) }
  end

  # GET user/players/:id/gf_second_license_check?team_id=
  # Ohne Recht am Team nur `second_license: false` statt 403: Die Seite ruft das
  # beim Wählen eines Spielers auf, ein 403 schickte auf die Startseite.
  def second_license_check
    return render json: { second_license: false } unless GfLicenseRequest.enabled?

    team = Team.find(params[:team_id])
    return render json: { second_license: false } unless may_manage_team?(ph, team)

    team, league, = license_request_target(team)
    # Hauptrundenteam ohne Liga: kein Wettbewerb, also kein Zweitlizenz-Antrag.
    return render json: { second_license: false } unless league

    player = Player.find(params[:id])
    # Nur für Vereinsmitglieder: Die Antwort nennt die bestehende Lizenz.
    unless ph[:admin].present? || player_in_team_clubs?(player, team)
      return render json: { message: 'Der Spieler hat keine laufende Mitgliedschaft im Verein dieses Teams.' },
                    status: :unprocessable_entity
    end

    flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
    # Erneut beantragen einer Kopie, einer Ausnahme-Lizenz oder einer Lizenz
    # aus vergangener Saison: Das Wiedereinstellen legt dort weder einen Antrag
    # an noch sagt es ab, also auch keine Sperre hier (Review 29.12.2026).
    reopened = player.license_by_id(params[:license_id]) if params[:license_id].present?
    return render json: { second_license: false } if reopened && flow.rules_exempt?(reopened)

    result = flow.precheck(team, league.season_id, guardian_email: params[:guardian_email])
    # Erneut beantragen (`license_id`): Hängt schon ein Antrag an der Lizenz,
    # entsteht kein neuer; die Seite fragt dann nicht nach.
    if params[:license_id].present? && GfLicenseRequest.for_license(player.id, params[:license_id].to_s)
      result = result.merge(request_exists: true)
    end
    # Ohne früheren Antrag fragt die Seite beim erneuten Beantragen die Rolle ab (#1077).
    result = result.merge(role_required: reopen_role_unknown?(player)) if params[:license_id].present?
    render json: result
  end

  # GET user/players/:id/gf_swap_check?team_id=&license_id=
  # Vor dem Tauschantrag: Ist eine Adresse der Person hinterlegt? Nur ja oder
  # nein, nie die Adresse. Ist kein Tausch möglich, steht der Grund in `blocked`,
  # bevor der Verein etwas ausfüllt. Ohne Recht am Team ein leeres Ergebnis
  # statt 403.
  def swap_check
    team = Team.find(params[:team_id])
    return render json: {} unless GfLicenseRequest.enabled? && club_side?(team)

    player = Player.find(params[:id])
    license = player.license_by_id(params[:license_id])
    flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
    return render json: {} if license.nil?

    blocked = flow.swap_blocked_reason(license, team.main_round_team)
    return render json: { blocked: [blocked] } if blocked

    render json: { person_email_on_file: flow.planned_person_email(*swap_teams(player, license), nil).present? }
  end

  # POST user/gf_license_requests/swap { player_id, license_id, team_id,
  #   gf_person_email, gf_person_consent_form }
  # Die Zustimmung der Person braucht eine Adresse oder das Formular (#1087).
  # Nur Verein (VM/TM) und Admin, nicht die SBK (Festlegung 23.12.2026).
  def create_swap
    team = Team.find(params[:team_id])
    return render json: { message: 'Keine Berechtigung.' }, status: :forbidden unless club_side?(team)
    if params[:guardian_email].present? && !params[:guardian_email].to_s.strip.match?(URI::MailTo::EMAIL_REGEXP)
      return render json: { message: 'Bitte eine gültige E-Mail-Adresse angeben.' }, status: :unprocessable_entity
    end

    request = nil
    error = nil
    Player.transaction do
      player = Player.lock.find(params[:player_id])
      license = player.license_by_id(params[:license_id])
      flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
      error = license ? flow.swap_blocked_reason(license, team.main_round_team) : 'Lizenz nicht gefunden.'
      unless error
        teams = swap_teams(player, license)
        error = flow.guardian_email_refusal(params[:guardian_email], teams) ||
                gf_person_email_refusal(flow, teams.first, teams.second, params[:guardian_email])
      end
      unless error
        request = flow.create_swap_request!(license, team.main_round_team, guardian_email: params[:guardian_email],
                                                                           explicit_email: gf_person_email_param,
                                                                           consent_form: gf_person_consent_form?)
      end
      error ||= 'Für diese Person ist bereits ein Tauschantrag offen.' unless request
    end
    return render json: { message: error }, status: :unprocessable_entity if error

    GfLicenseRequestNotifier.created(request)
    render json: request_json(request.reload)
  end

  # POST user/gf_license_requests/:id/withdraw
  def withdraw
    request = GfLicenseRequest.find(params[:id])
    return render json: { message: 'Keine Berechtigung.' }, status: :forbidden unless requester?(request)
    unless request.open? || request.awaiting_correction?
      return render json: { message: 'Der Antrag ist nicht mehr offen.' }, status: :unprocessable_entity
    end

    flow = GfLicenseRequestFlow.new(request.player, user: current_user, ph:)
    done = ActiveRecord::Base.transaction { flow.withdraw!(request) }
    return render json: { message: 'Der Antrag ist nicht mehr offen.' }, status: :unprocessable_entity unless done

    render json: request_json(request.reload)
  end

  # POST user/gf_license_requests/:id/correct { gf_requested_role,
  #   gf_person_email, gf_person_consent_form }
  # Korrigierter Zweitlizenz-Antrag zum selben Lizenzantrag (Festlegung
  # 02.01.2027): ersetzt den abgelehnten oder noch offenen, ohne neue
  # Lizenzgebühr, mit neuen Zustimmungen. Auch bei ausgeschaltetem Ablauf,
  # sonst käme eine schon beantragte Lizenz nicht weiter.
  def correct
    previous = GfLicenseRequest.find(params[:id])
    unless previous.second_license? && requester?(previous)
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    correction = GfSecondLicenseCorrection.new(previous, user: current_user, ph:, role: params[:gf_requested_role],
                                                         email: gf_person_email_param,
                                                         consent_form: gf_person_consent_form?)
    error = correction.call { |flow, *args| gf_person_email_refusal(flow, *args) }
    return render json: { message: error }, status: :unprocessable_entity if error

    render json: request_json(correction.request.reload)
  end

  # POST user/gf_license_consents/:id/decide { given: true|false, reason }
  def decide_club_consent
    consent = GfLicenseConsent.find(params[:id])
    unless %w[home_club other_club].include?(consent.party) && club_consent_allowed?(consent)
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    given = strict_given
    return render json: { message: 'Bitte zustimmen oder ablehnen.' }, status: :unprocessable_entity if given.nil?

    decide(consent, given, via: 'sm')
  end

  # POST user/gf_license_consents/:id/resend { email }
  # Der antragstellende Verein schickt die Anfrage an die Person erneut, an die
  # hinterlegte oder an eine neue Adresse (etwa eine falsch eingegebene Adresse
  # der Erziehungsberechtigten): Die Adresse der Person pflegt ohnehin der
  # Verein. Nur für die Zustimmung der Person bzw. der Sorgeberechtigten; der alte Link gilt danach nicht
  # mehr. Wartezeit und Adressprüfung in GfConsentResend (Festlegung
  # 23.12.2026).
  def resend_person_consent
    consent = GfLicenseConsent.find(params[:id])
    request = consent.gf_license_request
    unless consent.person? && requester?(request)
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    error = GfConsentResend.new(consent, user: current_user, ph:).call(params[:email])
    return render json: { message: error.message }, status: error.status if error

    render json: request_json(request.reload)
  end

  # POST user/gf_license_consents/:id/use_form – vom Link auf das Formular
  # umstellen (GfConsentFormSwitch): antragstellender Verein und Admin.
  def use_consent_form
    consent = GfLicenseConsent.find(params[:id])
    request = consent.gf_license_request
    unless consent.party == 'person' && requester?(request)
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    error = GfConsentFormSwitch.new(consent).call
    return render json: { message: error }, status: :unprocessable_entity if error

    render json: request_json(request.reload)
  end

  # POST user/gf_license_consents/:id/upload (multipart: file, signer_name,
  # custody, second_name)
  # Notweg ohne Mail-Adresse (#1087): Der antragstellende Verein lädt das
  # unterschriebene Formular hoch, mit den Namen und bei Minderjährigen der
  # Sorgerechts-Angabe. Die Zustimmung bleibt ausstehend, bis die SBK es
  # bestätigt (GfConsentForm). Mit Adresse entscheidet die Person selbst über
  # den Link (Admin ausgenommen). PDF, PNG oder JPEG bis 10 MB.
  def upload_person_consent
    consent = GfLicenseConsent.find(params[:id])
    request = consent.gf_license_request
    unless consent.party == 'person' && requester?(request)
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    # Unter Sperre der Zustimmung: Ein zweiter, gleichzeitiger Upload ersetzt den
    # Beleg nicht. Scheitert das Speichern, rollt auch das Anhängen zurück; die
    # Datei lädt Active Storage erst nach dem Commit hoch (Review 23.12.2026).
    # Sperrfolge wie in GfLicenseRequestFlow (Person, dann Antrag/Zustimmung),
    # sonst Deadlock mit einer gleichzeitigen Entscheidung über den Link.
    error = nil
    ActiveRecord::Base.transaction do
      player_id = GfLicenseRequest.where(id: request.id).pick(:player_id)
      Player.lock.where(id: player_id).pick(:id)
      request.lock!
      consent.with_lock do
        # Inzwischen zusammengeführt: dann neu laden lassen statt mit der
        # falschen Person zu sperren.
        if request.player_id != player_id
          error = 'Der Antrag wurde inzwischen geändert. Bitte die Seite neu laden.'
          next
        end
        error = upload_error(consent, request, params[:file]) || attach_form(consent, request)
      end
      raise ActiveRecord::Rollback if error
    end
    return render json: { message: error }, status: :unprocessable_entity if error

    GfLicenseRequestNotifier.form_review(consent.reload)
    render json: request_json(request.reload)
  end

  # GET user/gf_license_requests/:id/form – Angaben für die Druckansicht des
  # Formulars (#1087), gleicher Kreis wie beim hochgeladenen Dokument.
  def form
    request = GfLicenseRequest.find(params[:id])
    consent = request.consents.find_by(party: 'person')
    unless consent && document_viewer?(consent)
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    player = request.player
    team, existing = [request.team, request.existing_team].map { |t| form_team_json(t) }
    render json: {
      id: request.id, number: request.number, kind: request.kind, female: request.female, season_name: Setting.season_name(request.season_id),
      player: { id: player.id, name: "#{player.first_name} #{player.last_name}", birthdate: player.birthdate&.iso8601 },
      minor: GfLicenseRequestFlow.new(player, user: current_user, ph:).minor?,
      requested_role: request.requested_role, team:, existing_team: existing, open: request.open?
    }
  end

  # GET user/gf_license_consents/:id/document – die hochgeladene Zustimmung:
  # antragstellender Verein, SBK der beteiligten Spielbetriebe, Admin.
  def consent_document
    consent = GfLicenseConsent.find(params[:id])
    return render json: { message: 'Keine Berechtigung.' }, status: :forbidden unless document_viewer?(consent)
    return render json: { message: 'Kein Dokument vorhanden.' }, status: :not_found unless consent.document.attached?

    blob = consent.document.blob
    send_data blob.download, filename: blob.filename.to_s, type: blob.content_type, disposition: 'attachment'
  end

  # GET user/teams/:id/gf_quota
  # Ohne Recht am Team ein leeres Ergebnis (`rules: nil`) statt 403, wie bei der
  # Vorabprüfung: Das Team-Lizenzwesen sieht auch eine SBK, die nur über eine
  # Pokal-Liga am Team hängt.
  def team_quota
    team = Team.find(params[:id])
    # Ohne Recht am Team oder außerhalb des GF-Ligenwettbewerbs der
    # Erwachsenen keine Box (Review 23.12.2026): „Kein Kontingent festgelegt“
    # wäre dort falsch.
    unless may_manage_team?(ph, team) && team.main_round_team&.league&.gf_league_competition?
      return render json: { team_id: team.id, rules: nil, may_view: false }
    end

    render json: GfQuota.new(team).summary.merge(may_view: true)
  end

  private

  UPLOAD_TYPES = %w[application/pdf image/png image/jpeg].freeze
  UPLOAD_MAX_BYTES = 10.megabytes

  def ph
    @ph ||= current_user.permission_hash
  end

  def strict_given
    case params[:given]
    when true, 'true' then true
    when false, 'false' then false
    end
  end

  def upload_error(consent, request, file)
    return 'Der Antrag ist nicht mehr offen.' unless request.open? && consent.status == 'pending'
    if consent.email.present? && ph[:admin].blank?
      return 'Die Person stimmt über den Link in ihrer E-Mail zu. Zum Hochladen bitte ' \
             'zuerst auf das Formular umstellen.'
    end
    return 'Das Formular liegt der SBK schon zur Bestätigung vor.' if consent.document_pending?
    return 'Bitte das unterschriebene Formular hochladen.' unless file.respond_to?(:read)
    return 'Bitte eine PDF-, PNG- oder JPEG-Datei hochladen.' unless UPLOAD_TYPES.include?(Marcel::MimeType.for(file))
    return 'Die Datei ist größer als 10 MB.' if file.size > UPLOAD_MAX_BYTES

    nil
  end

  # Angaben und Datei an die Zustimmung; Absagetext oder nil.
  def attach_form(consent, request)
    minor = GfLicenseRequestFlow.new(request.player, user: current_user, ph:).minor?
    signer = GfConsentSigner.new(consent, params, minor:)
    error = signer.refusal(form: true)
    return error if error

    signer.apply!(form: true)
    consent.update!(document_status: 'pending', document_uploaded_at: Time.current, document_reviewed_at: nil,
                    document_reviewed_by: nil, document_reject_reason: nil)
    consent.document.attach(params[:file])
    nil
  end

  def require_enabled
    return if GfLicenseRequest.enabled?

    render json: { message: 'Der Zweitlizenz- und Tauschantrag im Saisonmanager ist nicht eingeschaltet.' },
           status: :unprocessable_entity
  end

  def decide(consent, given, via:)
    error = decide_error(consent, given, via:)
    return render json: { message: error }, status: :unprocessable_entity if error

    render json: request_json(consent.gf_license_request.reload)
  end

  def decide_error(consent, given, via:)
    GfLicenseRequestFlow.new(consent.gf_license_request.player, user: current_user, ph:)
                        .decide_consent!(consent, given, via:, reason: params[:reason])
  end

  def reopen_role_unknown?(player)
    lid = params[:license_id].to_s
    GfLicenseRequest.second_licenses.where(player_id: player.id)
                    .where('license_id = :id OR existing_license_id = :id', id: lid).none?
  end

  def license_request_target(team)
    main = team.stored_main_round_team
    [main, main.league]
  end

  def swap_teams(player, license)
    pair = player.gf_active_pair(*player.gf_competition_key(license))
    Team.where(id: [pair.erst_team_id, pair.zweit_team_id]).to_a
  end

  def visible?(request)
    return true if ph[:admin].present?
    return true if requester?(request)

    request.consents.any? { |c| %w[home_club other_club].include?(c.party) && club_consent_allowed?(c) }
  end

  # Mannschaft für die Übersicht „Erstlizenz | Zweitlizenz“ auf dem Formular.
  def form_team_json(team)
    return { name: nil, league_name: nil } unless team

    { id: team.id, name: team.name, club_name: team.club&.name, league_id: team.league_id,
      league_name: team.league&.name, game_operation_name: team.main_round_league&.game_operation&.name }
  end

  # Zustimmen/Ablehnen nur, solange der Antrag offen ist (Fund 14).
  def request_json(request)
    with_custody = request.consents.select(&:person?).all? { |c| document_viewer?(c) }
    consents = with_custody ? request.consents.sort_by(&:id) : request.neutral_consents
    request.as_summary_json.merge(club_request_flags(request)).merge(
      consents: consents.map do |c|
        c.as_summary_json(with_signers: true, with_custody:).merge(
          may_decide: request.open? && c.status == 'pending' && %w[home_club other_club].include?(c.party) &&
                      club_consent_allowed?(c)
        ).merge(club_consent_flags(c, request))
      end
    )
  end
end
