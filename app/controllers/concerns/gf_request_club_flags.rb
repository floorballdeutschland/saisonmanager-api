# Rechte der Vereinsseite an Zweitlizenz- und Tauschanträgen (#1063):
# zurückziehen, Zustimmung der Person hochladen bzw. erneut senden, Dokument
# herunterladen. Geteilt von der Vereinsliste (GfLicenseRequestsController) und
# der Liste für SBK und Admin, die dem Admin dieselben Knöpfe zeigt (Fund 6,
# Staging-Test 28.12.2026). Erwartet `ph` im Controller.
module GfRequestClubFlags
  extend ActiveSupport::Concern
  include LicenseAccessScope

  private

  # Anträge der Saison `season_id` (genau diese, Fund 31), ohne Angabe der
  # laufenden und kommender Saisons; ohne `all=true` nur offene und abgelehnte,
  # deren Lizenz noch beantragt ist (dort muss der Verein handeln).
  def gf_requests_scope
    requests = GfLicenseRequest.includes(:consents, :player)
    requests = if params[:season_id].present?
                 requests.where(season_id: params[:season_id].to_i)
               else
                 requests.where(season_id: Setting.current_season_id.to_i..)
               end
    requests = requests.order(created_at: :desc)
    return requests if params[:all] == 'true'

    requests.where(status: GfLicenseRequest::OPEN_STATUSES + ['rejected'])
            .select { |r| r.open? || r.awaiting_correction? }
  end

  # Flags der Vereinsseite: am Antrag `may_withdraw` und `may_correct`, je Zustimmung
  # `may_upload`, `may_resend`, `may_download`.
  def club_request_flags(request)
    pending = request.open? || request.awaiting_correction?
    mine = pending && requester?(request)
    # Anträge vergangener Saisons lassen sich nicht mehr korrigieren.
    current = request.season_id.to_i >= Setting.current_season_id.to_i
    { may_withdraw: mine, may_correct: mine && current && request.second_license? }
  end

  def club_consent_flags(consent, request)
    { may_upload: may_upload?(consent, request), may_resend: may_resend?(consent, request),
      may_download: consent.document.attached? && document_viewer?(consent),
      may_print_form: may_upload?(consent, request),
      may_use_form: requester?(request) && GfConsentFormSwitch.possible?(consent, request),
      # Beim Hochladen sind die Angaben der Sorgeberechtigten nötig.
      person_minor: may_upload?(consent, request) &&
        GfLicenseRequestFlow.new(request.player, user: current_user, ph:).minor? }.merge(form_flags(consent))
  end

  # Grund einer Zurückweisung nur für den Kreis, der das Formular sieht (#1087).
  def form_flags(consent)
    return {} unless consent.document_reject_reason.present? && document_viewer?(consent)

    { document_reject_reason: consent.document_reject_reason }
  end

  # Hochgeladenes Formular bestätigen oder zurückweisen (GfConsentForm).
  def may_review_form?(consent, request)
    request.open? && consent.status == 'pending' && consent.document_pending? && GfConsentForm.reviewer?(ph, request)
  end

  def club_side?(team)
    gf_club_side?(ph, team)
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

  # Zustimmung eines Vereins: VM des Vereins, TM nur über eine beteiligte
  # Mannschaft dieses Vereins.
  def club_consent_allowed?(consent)
    return true if ph[:admin].present?
    return true if Array(ph[:vm]).include?(consent.club_id)

    request_teams(consent.gf_license_request).any? do |t|
      Array(ph[:tm]).include?(t.id) && t.all_club_ids.include?(consent.club_id)
    end
  end

  # Hochladen nur ohne Adresse der Person (Admin ausgenommen); neu senden mit
  # neuer Adresse geht immer, solange die Zustimmung offen ist.
  def may_upload?(consent, request)
    consent.party == 'person' && may_resend?(consent, request) && (consent.email.blank? || ph[:admin].present?)
  end

  def may_resend?(consent, request)
    request.open? && consent.status == 'pending' && consent.person? && !consent.document_pending? && requester?(request)
  end

  def document_viewer?(consent)
    request = consent.gf_license_request
    return true if ph[:admin].present? || requester?(request) || GfConsentForm.reviewer?(ph, request)

    sbk = Array(ph[:sbk]).flatten.map(&:to_i)
    return false if sbk.empty?

    sbk.include?(0) || request_teams(request).any? { |t| sbk.include?(t.league&.game_operation_id.to_i) }
  end
end
