# Zweitlizenz-Anträge beim Speichern des Spielers nachführen (#1063):
#
#   - Endet die neue Lizenz (abgelehnt, zurückgezogen, gelöscht, ungültig),
#     endet der Antrag mit.
#   - Endet die bestehende Lizenz, wird der Zweitlizenz-Antrag ein normaler
#     Lizenzantrag mit seinem ursprünglichen Antragszeitpunkt; Rolle,
#     Zustimmungen und Reservierung entfallen.
#   - Wechselt der Stammverein (Transfer) während des Antrags, verfällt dessen
#     Zustimmung und wird beim neuen Stammverein neu eingeholt.
module PlayerGfLicenseRequests
  extend ActiveSupport::Concern

  included do
    before_save :sync_gf_license_requests, if: :sync_gf_license_requests?
  end

  private

  def sync_gf_license_requests?
    persisted? && will_save_change_to_licenses? && !LicenseMergeMode.active?
  end

  def sync_gf_license_requests
    requests = GfLicenseRequest.second_licenses.where(player_id: id, status: GfLicenseRequest::OPEN_STATUSES + ['approved'])
    return true unless requests.exists?

    # Ein gerade angehängter Antrag trägt noch Symbol-Schlüssel (wie im
    # Rollen-Abgleich, der hier übersprungen sein kann).
    self.licenses = Array(licenses).map { |l| l.is_a?(Hash) ? l.deep_stringify_keys : l }
    requests.each { |request| sync_gf_license_request(request) }
    true
  end

  def sync_gf_license_request(request)
    new_license = license_by_id(request.license_id)
    existing = license_by_id(request.existing_license_id)
    new_status = new_license && gf_base_status(new_license)
    terminal = PlayerGfRoles::TERMINAL_REASONS.keys

    if request.open? && (new_license.nil? || terminal.include?(new_status))
      new_license&.delete(GfLicenseRequest::LICENSE_KEY)
      request.update_columns(status: new_status == License::WITHDRAWN ? 'withdrawn' : 'rejected',
                             decided_at: Time.current, updated_at: Time.current)
      request.void_links!
    elsif existing.nil? || terminal.include?(gf_base_status(existing))
      return if request.status == 'approved' && gf_active_pair(request.season_id, request.female)

      new_license&.delete(GfLicenseRequest::LICENSE_KEY)
      request.update_columns(status: 'converted', decided_at: Time.current, updated_at: Time.current,
                             decision_reason: 'Die bestehende Lizenz ist beendet; normaler Lizenzantrag.')
      request.void_links!
    elsif request.open?
      renew_home_club_consent(request)
    end
  end

  def renew_home_club_consent(request)
    consent = request.consents.find { |c| c.party == 'home_club' }
    home = home_club(Date.current)
    return unless consent && home && consent.club_id != home.id

    consent.update!(club_id: home.id, status: 'pending', decided_at: nil, decided_by: nil, via: nil)
    request.update_columns(status: 'pending_consents', updated_at: Time.current)
    GfLicenseRequestNotifier.ask(consent)
  end
end
