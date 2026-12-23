# Zweitlizenz- und Tauschanträge für Vereine (VM/TM) und das Kontingent auf der
# Teamseite (#1063).
class GfLicenseRequestsController < ApplicationController
  include LicenseAccessScope

  # Schalter aus: Neue Anträge entstehen nicht mehr, offene laufen weiter
  # (Liste, Zustimmungen, Rückzug, Upload; Festlegung 23.12.2026).
  before_action :require_enabled, only: %i[create_swap]

  # GET user/gf_license_requests
  # Eigene Anträge (antragstellender Verein bzw. Mannschaft) und Zustimmungen,
  # die beim eigenen Verein ausstehen.
  def index
    requests = GfLicenseRequest.includes(:consents, :player).where(season_id: Setting.current_season_id.to_i..)
    requests = requests.where(status: GfLicenseRequest::OPEN_STATUSES) unless params[:all] == 'true'
    visible = requests.order(created_at: :desc).select { |r| visible?(r) }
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
    result = flow.precheck(team, league.season_id, guardian_email: params[:guardian_email])
    # Erneut beantragen (`license_id`): Hängt schon ein Antrag an der Lizenz,
    # entsteht kein neuer; die Seite fragt dann nicht nach.
    if params[:license_id].present? && GfLicenseRequest.for_license(player.id, params[:license_id].to_s)
      result = result.merge(request_exists: true)
    end
    render json: result
  end

  # POST user/gf_license_requests/swap { player_id, license_id, team_id }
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
      error ||= flow.guardian_email_refusal(params[:guardian_email], swap_teams(player, license))
      request = flow.create_swap_request!(license, team.main_round_team, guardian_email: params[:guardian_email]) unless error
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
    return render json: { message: 'Der Antrag ist nicht mehr offen.' }, status: :unprocessable_entity unless request.open?

    flow = GfLicenseRequestFlow.new(request.player, user: current_user, ph:)
    done = ActiveRecord::Base.transaction { flow.withdraw!(request) }
    return render json: { message: 'Der Antrag ist nicht mehr offen.' }, status: :unprocessable_entity unless done

    render json: request_json(request.reload)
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
  # Verein. Nur für die Zustimmung der Person; der alte Link gilt danach nicht
  # mehr. Wartezeit und Adressprüfung in GfConsentResend (Festlegung
  # 23.12.2026).
  def resend_person_consent
    consent = GfLicenseConsent.find(params[:id])
    request = consent.gf_license_request
    unless consent.party == 'person' && requester?(request)
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    error = GfConsentResend.new(consent, user: current_user, ph:).call(params[:email])
    return render json: { message: error.message }, status: error.status if error

    render json: request_json(request.reload)
  end

  # POST user/gf_license_consents/:id/upload (multipart: file)
  # Rückfallweg ohne Mail-Adresse: Der antragstellende Verein lädt die
  # unterschriebene Zustimmung der Person hoch. Mit Adresse entscheidet die
  # Person selbst über den Link (Admin ausgenommen). PDF, PNG oder JPEG bis
  # 10 MB.
  def upload_person_consent
    consent = GfLicenseConsent.find(params[:id])
    request = consent.gf_license_request
    unless consent.party == 'person' && requester?(request)
      return render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    # Unter Sperre der Zustimmung: Ein zweiter, gleichzeitiger Upload sieht sie
    # danach entschieden und ersetzt den Beleg nicht. Scheitert die
    # Entscheidung (Text oder Exception), rollt auch das Anhängen zurück; die
    # Datei lädt Active Storage erst nach dem Commit hoch, eine Datei mit
    # Personendaten bleibt so nicht liegen (Review 23.12.2026).
    # Sperrfolge wie in GfLicenseRequestFlow (Person, dann Antrag/Zustimmung),
    # sonst Deadlock mit einer gleichzeitigen Entscheidung über den Link.
    error = nil
    ActiveRecord::Base.transaction do
      player_id = GfLicenseRequest.where(id: request.id).pick(:player_id)
      Player.lock.where(id: player_id).pick(:id)
      consent.with_lock do
        # Inzwischen zusammengeführt: dann neu laden lassen statt mit der
        # falschen Person zu sperren.
        if request.reload.player_id != player_id
          error = 'Der Antrag wurde inzwischen geändert. Bitte die Seite neu laden.'
          next
        end
        error = upload_error(consent, request.reload, params[:file])
        next if error

        consent.document.attach(params[:file])
        error = decide_error(consent, true, via: 'upload')
      end
      raise ActiveRecord::Rollback if error
    end
    return render json: { message: error }, status: :unprocessable_entity if error

    render json: request_json(request.reload)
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

  def club_side?(team)
    gf_club_side?(ph, team)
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
      return 'Die Person stimmt über den Link in ihrer E-Mail zu. Hochladen ist nur ohne E-Mail-Adresse möglich.'
    end
    return 'Bitte die unterschriebene Zustimmung hochladen.' unless file.respond_to?(:read)
    return 'Bitte eine PDF-, PNG- oder JPEG-Datei hochladen.' unless UPLOAD_TYPES.include?(Marcel::MimeType.for(file))
    return 'Die Datei ist größer als 10 MB.' if file.size > UPLOAD_MAX_BYTES

    nil
  end

  def document_viewer?(consent)
    request = consent.gf_license_request
    return true if ph[:admin].present? || requester?(request)

    sbk = Array(ph[:sbk]).flatten.map(&:to_i)
    return false if sbk.empty?

    sbk.include?(0) || request_teams(request).any? { |t| sbk.include?(t.league&.game_operation_id.to_i) }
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

  def license_request_target(team)
    main = team.stored_main_round_team
    [main, main.league]
  end

  def swap_teams(player, license)
    pair = player.gf_active_pair(*player.gf_competition_key(license))
    Team.where(id: [pair.erst_team_id, pair.zweit_team_id]).to_a
  end

  def request_teams(request)
    Team.where(id: [request.team_id, request.existing_team_id].compact).to_a
  end

  def requester?(request)
    return true if ph[:admin].present?

    team = Team.find_by(id: request.team_id)
    requesting = request.swap? ? request_teams(request) : [team].compact
    requesting.any? { |t| club_side?(t) && t.all_club_ids.include?(request.requesting_club_id) } ||
      Array(ph[:vm]).include?(request.requesting_club_id)
  end

  # Hochladen nur ohne Adresse der Person (Admin ausgenommen); neu senden mit
  # neuer Adresse geht immer, solange die Zustimmung offen ist.
  def may_upload?(consent, request)
    may_resend?(consent, request) && (consent.email.blank? || ph[:admin].present?)
  end

  def may_resend?(consent, request)
    request.open? && consent.status == 'pending' && consent.party == 'person' && requester?(request)
  end

  def club_consent_allowed?(consent)
    return true if ph[:admin].present?
    return true if Array(ph[:vm]).include?(consent.club_id)

    request_teams(consent.gf_license_request).any? do |t|
      Array(ph[:tm]).include?(t.id) && t.all_club_ids.include?(consent.club_id)
    end
  end

  def visible?(request)
    return true if ph[:admin].present?
    return true if requester?(request)

    request.consents.any? { |c| %w[home_club other_club].include?(c.party) && club_consent_allowed?(c) }
  end

  def request_json(request)
    request.as_summary_json.merge(
      may_withdraw: request.open? && requester?(request),
      consents: request.consents.sort_by(&:id).map do |c|
        c.as_summary_json.merge(
          may_decide: c.status == 'pending' && %w[home_club other_club].include?(c.party) && club_consent_allowed?(c),
          may_upload: may_upload?(c, request),
          may_resend: may_resend?(c, request),
          may_download: c.document.attached? && document_viewer?(c)
        )
      end
    )
  end
end
