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
    after_action :notify_gf_second_license_request, only: :request_license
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

  def notify_gf_second_license_request
    return unless @gf_created_request && response.successful?

    GfLicenseRequestNotifier.created(@gf_created_request)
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
