# Zweitlizenz-Anträge beim Speichern des Spielers nachführen (#1063):
#
#   - Endet die neue Lizenz (abgelehnt, zurückgezogen, gelöscht, ungültig),
#     endet der Antrag mit.
#   - Endet die bestehende Lizenz, wird der Zweitlizenz-Antrag ein normaler
#     Lizenzantrag mit seinem ursprünglichen Antragszeitpunkt; Rolle,
#     Zustimmungen und Reservierung entfallen.
#   - Ein abgelehnter Zweitlizenz-Antrag sperrt die Lizenz, bis sie entschieden
#     ist oder im Wettbewerb keine andere Lizenz mehr besteht; dann entfällt
#     die Markierung.
#   - Wechselt der Stammverein (Transfer) während des Antrags, verfällt dessen
#     Zustimmung und wird beim neuen Stammverein neu eingeholt; ist der neue
#     Stammverein ein antragstellender Verein, entfällt sie.
#
# Mails (Abschluss, Express, Anfrage) gehen erst nach dem Commit.
module PlayerGfLicenseRequests
  extend ActiveSupport::Concern

  included do
    before_save :sync_gf_license_requests, if: :sync_gf_license_requests?
  end

  # Grund am Antrag, wenn die neue Lizenz nicht mehr am Profil steht.
  LICENSE_GONE_REASON = 'Die beantragte Lizenz ist entfernt worden.'.freeze

  # Sperrt ein abgelehnter Zweitlizenz-Antrag die Lizenz noch? Nur solange im
  # selben Wettbewerb eine andere Lizenz erteilt oder beantragt ist, auch eine
  # andere als beim Antrag. Zwei gesperrte Lizenzen sperren einander nicht,
  # sonst käme keine mehr weiter; erst die zweite bleibt es (Review 02.01.2027).
  def gf_refusal_blocks?(license)
    key = gf_competition_key(license)
    return false unless key

    lid = self.class.license_entry_id(license).to_s
    gf_league_licenses(*key, statuses: License::ACTIVE_STATUSES).any? do |other|
      self.class.license_entry_id(other).to_s != lid && other['team_id'].to_i != license['team_id'].to_i &&
        GfLicenseRequest.refused_for(id, other).nil?
    end
  end

  # Der offene Antrag geht einem abgelehnten vor, der noch an der Lizenz des
  # Masters steht: Sonst sperrte der alte die Erteilung (Review 02.01.2027).
  def gf_mark_open_request!(request)
    license = license_by_id(request.license_id)
    return unless license && license[GfLicenseRequest::LICENSE_KEY].to_s != request.id.to_s
    return unless gf_base_status(license) == License::REQUESTED

    license[GfLicenseRequest::LICENSE_KEY] = request.id
    save!(validate: false)
  end

  private

  def sync_gf_license_requests?
    persisted? && will_save_change_to_licenses? && !LicenseMergeMode.active?
  end

  def sync_gf_license_requests
    release_refused_gf_licenses
    requests = GfLicenseRequest.second_licenses.where(player_id: id, status: GfLicenseRequest::OPEN_STATUSES + ['approved'])
    return true unless requests.exists?

    # Ein gerade angehängter Antrag trägt noch Symbol-Schlüssel (wie im
    # Rollen-Abgleich, der hier übersprungen sein kann).
    self.licenses = Array(licenses).map { |l| l.is_a?(Hash) ? l.deep_stringify_keys : l }
    requests.each { |request| sync_gf_license_request(request) }
    true
  end

  # Lizenzen mit abgelehntem Zweitlizenz-Antrag: Ist die Lizenz entschieden oder
  # besteht keine andere mehr (dann ist sie ein normaler Lizenzantrag), entfällt
  # die Markierung. Express wie beim offenen Antrag. Nacheinander: Eine
  # freigegebene Lizenz hält die nächste gesperrt.
  def release_refused_gf_licenses
    key = GfLicenseRequest::LICENSE_KEY
    return if Array(licenses).none? { |l| l.is_a?(Hash) && (l[key] || l[key.to_sym]) }

    self.licenses = licenses.map { |l| l.is_a?(Hash) ? l.deep_stringify_keys : l }
    licenses.each do |license|
      request = GfLicenseRequest.refused_for(id, license)
      next unless request

      terminal = PlayerGfRoles::TERMINAL_REASONS.keys
      status = gf_base_status(license)
      next if status == License::REQUESTED && gf_refusal_blocks?(license)

      waive_unsent_express_on_list(request, license) if terminal.include?(status)
      license.delete(GfLicenseRequest::LICENSE_KEY)
      next unless status == License::REQUESTED

      GfLicenseRequestNotifier.after_commit { GfLicenseRequestNotifier.express_on_convert(request.reload) }
    end
  end

  def sync_gf_license_request(request)
    new_license = license_by_id(request.license_id)
    existing = license_by_id(request.existing_license_id)
    new_status = new_license && gf_base_status(new_license)
    terminal = PlayerGfRoles::TERMINAL_REASONS.keys

    if request.open? && (new_license.nil? || terminal.include?(new_status))
      close_with_new_license(request, new_license, new_status)
    elsif existing.nil? || terminal.include?(gf_base_status(existing))
      return if request.status == 'approved' && gf_active_pair(request.season_id, request.female)

      was_open = request.open?
      new_license&.delete(GfLicenseRequest::LICENSE_KEY)
      request.update_columns(status: 'converted', decided_at: Time.current, updated_at: Time.current,
                             decision_reason: 'Die bestehende Lizenz ist beendet; normaler Lizenzantrag.')
      request.void_links!
      GfLicenseRequestNotifier.after_commit { GfLicenseRequestNotifier.express_on_convert(request.reload) } if was_open
    elsif request.open?
      renew_home_club_consent(request)
    end
  end

  # Die neue Lizenz endete über die Lizenzliste (abgelehnt, zurückgezogen,
  # gelöscht, ungültig): Der Antrag endet mit, der Verein bekommt die
  # Abschluss-Mail. Den Rückzug eines offenen Antrags leitet die Liste über den
  # Antrag (GfSecondLicenseRequests#gf_withdraw_via_request). Express wie beim
  # Abschluss über den Antrag
  # (GfLicenseRequestFlow#waive_unsent_express!).
  #
  # Entscheider und Grund kommen aus dem jüngsten Verlaufseintrag der Lizenz
  # (Fund 16, Staging-Test 28.12.2026); sonst stand der Antrag ohne beides da.
  def close_with_new_license(request, new_license, new_status)
    if new_license
      new_license.delete(GfLicenseRequest::LICENSE_KEY)
      waive_unsent_express_on_list(request, new_license)
    end
    entry = new_license && LicenseEffectiveStatus.current_entry(new_license)
    request.update_columns(status: new_status == License::WITHDRAWN ? 'withdrawn' : 'rejected',
                           decided_at: Time.current, updated_at: Time.current,
                           decided_by: entry&.dig('created_by').presence&.to_i,
                           decision_reason: entry ? entry['reason'].presence : LICENSE_GONE_REASON)
    request.void_links!
    GfLicenseRequestNotifier.after_commit { GfLicenseRequestNotifier.closed(request.reload) }
  end

  def waive_unsent_express_on_list(request, license)
    return unless license['express'].present? && !request.express_announced?

    license['express'] = false
    entry = Array(license['history']).select { |h| h.is_a?(Hash) }.max_by { |h| LicenseEffectiveStatus.sort_key(h) }
    entry[License::EXPRESS_WAIVED_KEY] = true if entry
  end

  def renew_home_club_consent(request)
    consent = request.consents.find { |c| c.party == 'home_club' }
    home = home_club(Date.current)
    return unless consent && home && consent.club_id != home.id

    if Team.find_by(id: request.team_id)&.all_club_ids&.include?(home.id)
      # Der antragstellende Verein stimmt mit dem Antrag zu (wie beim Anlegen).
      consent.destroy!
      request.consents.reset
      request.refresh_status!
    else
      consent.update!(club_id: home.id, status: 'pending', decided_at: nil, decided_by: nil, via: nil)
      request.update_columns(status: 'pending_consents', updated_at: Time.current)
    end
    GfLicenseRequestNotifier.after_commit do
      fresh = GfLicenseConsent.find_by(id: consent.id)
      GfLicenseRequestNotifier.ask(fresh) if fresh&.status == 'pending'
      GfLicenseRequestNotifier.after_consent(request.reload)
    end
  end
end
