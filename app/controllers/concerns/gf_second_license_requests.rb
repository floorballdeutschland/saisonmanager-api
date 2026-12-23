# Zweitlizenz-Antrag im Lizenzantrag (#1063). Ist der Ablauf eingeschaltet und
# hat die Person im selben Wettbewerb schon eine GF-Ligalizenz (erteilt oder
# beantragt), wird der Lizenzantrag ein Zweitlizenz-Antrag: Rolle Pflicht,
# Vorabprüfung (Frist am Antragszeitpunkt, § 6.2/6.3/6.5, U19, Kontingent der
# erteilten Kombinationen), Zustimmungen. Express ist möglich und wirkt erst,
# wenn der Antrag bei der SBK liegt. Der Admin darf die Prüfung mit
# Begründung übergehen.
module GfSecondLicenseRequests
  extend ActiveSupport::Concern

  # Absage im Lizenzantrag; rollt die Transaktion zurück und wird als 422
  # beantwortet.
  class Refused < StandardError; end

  included do
    rescue_from Refused do |e|
      render json: { message: e.message }, status: :unprocessable_entity
    end
    after_action :notify_gf_second_license_request,
                 only: %i[request_license reenable_license_request handle_license_request]
  end

  private

  # Im Lizenzantrag, vor dem Speichern. Legt bei Erfolg den Antrag an
  # (@gf_created_request), sonst Refused.
  def gf_second_license_request!(player, new_license, team, league, guardian_email)
    refusal = gf_second_license_refusal(player, new_license, team, league, guardian_email)
    raise Refused, refusal if refusal
  end

  def gf_second_license_refusal(player, new_license, team, league, guardian_email)
    return nil unless GfLicenseRequest.enabled?

    ph = current_user.permission_hash
    flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
    existing = flow.existing_license(team, league.season_id)
    return nil unless existing

    role = params[:gf_requested_role].presence
    unless PlayerGfRoles::GF_ROLES.include?(role)
      return 'Die Person hat im Wettbewerb bereits eine Ligalizenz. Bitte festlegen, ob die neue Lizenz ' \
             'Erst- oder Zweitlizenz sein soll.'
    end

    reasons = flow.blocked_reasons(team, existing, league.season_id)
    override = ph[:admin].present? && params[:gf_override_reason].present?
    return reasons.join(' ') if reasons.any? && !override

    @gf_created_request = flow.create_second_license_request!(new_license, team, existing, role, guardian_email:)
    @gf_created_request.update!(data: { 'override_reason' => params[:gf_override_reason] }) if override && reasons.any?
    nil
  end

  # Nach dem Speichern: Mails. Scheiterte das Speichern des Spielers, ist der
  # Antrag verwaist (ohne Markierung an der Lizenz) und würde neue Anträge
  # blockieren; er wird entfernt (Review 23.12.2026).
  def notify_gf_second_license_request
    return unless @gf_created_request

    if response.successful?
      GfLicenseRequestNotifier.created(@gf_created_request)
    elsif @gf_created_request.id
      GfLicenseRequest.where(id: @gf_created_request.id).destroy_all
    end
  end

  # Erneut beantragen (Verein) bzw. Ablehnung oder Rückzug widerrufen (SBK) bei
  # eingeschaltetem Ablauf (#1063, Review 23.12.2026): Ist die Lizenz die
  # zweite im Wettbewerb, entsteht ein neuer Zweitlizenz-Antrag mit
  # Zustimmungen, sonst liefe die Erteilung an Zustimmungen, Frist und
  # Kontingent vorbei. Rolle aus `gf_requested_role`, sonst aus dem letzten
  # Antrag, sonst Zweitlizenz. Die Frist misst die erste Beantragung. Der Admin
  # ist ausgenommen. Gibt eine Absage oder nil zurück; die Lizenz trägt den
  # neuen Status `beantragt` schon (im Speicher).
  def gf_reopened_second_license_refusal(player, license)
    return nil unless GfLicenseRequest.enabled? && license.is_a?(Hash)

    ph = current_user.permission_hash
    return nil if ph[:admin].present? || !gf_reopened?(license)

    lid = Player.license_entry_id(license).to_s
    return nil if GfLicenseRequest.for_license(player.id, lid)

    team = Team.find_by(id: license['team_id'])
    flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
    existing = team && flow.existing_license(team, license['season_id'])
    return nil unless existing

    applied = License.application_time(license, licenses: player.licenses)
    reasons = flow.blocked_reasons(team, existing, license['season_id'],
                                   measured_on: applied && Setting.berlin_date(applied))
    return reasons.join(' ') if reasons.any?

    @gf_created_request = flow.create_second_license_request!(license, team, existing, gf_reopened_role(player, lid),
                                                              guardian_email: license['guardian_email'])
    nil
  end

  # Jetzt beantragt (der eben angehängte Eintrag), vorher abgelehnt,
  # zurückgezogen oder gelöscht (nicht: zurückgesetzt).
  def gf_reopened?(license)
    *before, now = Array(license['history']).map { |h| h.is_a?(Hash) ? h.stringify_keys : {} }
    previous = before.max_by { |h| LicenseEffectiveStatus.sort_key(h) }
    now&.dig('license_status_id').to_i == License::REQUESTED &&
      [License::DENIED, License::WITHDRAWN, License::DELETED].include?(previous&.dig('license_status_id').to_i)
  end

  def gf_reopened_role(player, lid)
    role = params[:gf_requested_role].presence
    return role if PlayerGfRoles::GF_ROLES.include?(role)

    GfLicenseRequest.second_licenses.where(player_id: player.id, license_id: lid).order(:created_at).last
                    &.requested_role || 'zweitlizenz'
  end

  # Express-Mail beim Antrag; beim Zweitlizenz-Antrag erst, wenn alle
  # Zustimmungen vorliegen (GfLicenseRequestNotifier.express_ready).
  def gf_express_mail_now?(express_league)
    express_league.present? && @gf_created_request.nil?
  end

  # Kostenfrei ablehnen: Admin immer, eine SBK nur beim offenen
  # Zweitlizenz-Antrag mit vollem Kontingent (#1063).
  def gf_free_rejection_forbidden?(free_of_charge, player, license)
    return false unless free_of_charge

    ph = current_user.permission_hash
    return false if ph[:admin].present?

    request = GfLicenseRequest.second_licenses.open.find_by(player_id: player.id,
                                                            license_id: Player.license_entry_id(license).to_s)
    !GfLicenseRequestFlow.new(player, user: current_user, ph:).free_rejection_allowed?(request)
  end
end
