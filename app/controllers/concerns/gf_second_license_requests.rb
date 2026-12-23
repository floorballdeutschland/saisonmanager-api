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
  #
  # Nicht für Kopien, Ausnahmen und vergangene Saisons: Dort gelten die
  # GF-Regeln nicht (wie GfRoleAssignment#competition_context).
  def gf_reopened_second_license_refusal(player, license)
    return nil unless GfLicenseRequest.enabled? && license.is_a?(Hash)

    ph = current_user.permission_hash
    target = gf_reopened_target(license)
    return nil if ph[:admin].present? || target.nil?
    return nil if player.gf_copy?(license) || player.gf_exception?(license)
    return nil if license['season_id'].blank? || license['season_id'].to_i < Setting.current_season_id.to_i

    team = Team.find_by(id: license['team_id'])
    flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
    existing = team && flow.existing_license(team, license['season_id'])
    return nil unless existing
    # Direkt von abgelehnt/zurückgezogen/gelöscht auf erteilt liefe an
    # Zustimmungen und Frist vorbei (Review 23.12.2026).
    return GF_REOPEN_APPROVE_REFUSAL if target == License::APPROVED

    lid = Player.license_entry_id(license).to_s
    known = GfLicenseRequest.for_license(player.id, lid)
    return gf_reopened_quota_refusal(flow, player, team, existing) if known&.status == 'approved'
    return nil if known

    applied = License.application_time(license, licenses: player.licenses)
    reasons = flow.blocked_reasons(team, existing, license['season_id'],
                                   measured_on: applied && Setting.berlin_date(applied))
    return reasons.join(' ') if reasons.any?

    @gf_created_request = flow.create_second_license_request!(license, team, existing, gf_reopened_role(player, lid),
                                                              guardian_email: license['guardian_email'])
    nil
  end

  # Lizenz eines schon erteilten Antrags lebt wieder auf: Der Antrag zählt die
  # Person im Kontingent erst ab jetzt wieder, also vorher prüfen, auf dem
  # Stand ohne sie (Review 23.12.2026). Zustimmungen und Frist hat der Antrag.
  def gf_reopened_quota_refusal(flow, player, team, existing)
    season_id, = GfLicenseRequestFlow.competition_key(team, existing['season_id'])
    reasons = flow.quota_reasons(team, player.gf_team_of(existing), season_id)
    reasons.any? ? reasons.join(' ') : nil
  end

  GF_REOPEN_APPROVE_REFUSAL = 'Die Person hat im Wettbewerb schon eine Ligalizenz. Eine abgelehnte, ' \
                              'zurückgezogene oder gelöschte Lizenz bitte zuerst wieder auf „beantragt“ ' \
                              'setzen; dabei entsteht der Zweitlizenz-Antrag mit den Zustimmungen.'.freeze

  # Zielstatus (beantragt oder erteilt) des eben angehängten Eintrags, wenn die
  # Lizenz vorher abgelehnt, zurückgezogen oder gelöscht war (nicht:
  # zurückgesetzt), sonst nil.
  def gf_reopened_target(license)
    *before, now = Array(license['history']).map { |h| h.is_a?(Hash) ? h.stringify_keys : {} }
    previous = before.max_by { |h| LicenseEffectiveStatus.sort_key(h) }
    target = now&.dig('license_status_id').to_i
    return nil unless [License::REQUESTED, License::APPROVED].include?(target)
    return nil unless [License::DENIED, License::WITHDRAWN, License::DELETED]
                      .include?(previous&.dig('license_status_id').to_i)

    target
  end

  # Rolle des neuen Antrags: angegeben, sonst aus dem jüngsten Antrag, an dem
  # die Lizenz beteiligt war – als neue oder als bestehende Lizenz –, sonst
  # Zweitlizenz.
  def gf_reopened_role(player, lid)
    role = params[:gf_requested_role].presence
    return role if PlayerGfRoles::GF_ROLES.include?(role)

    GfLicenseRequest.second_licenses.where(player_id: player.id)
                    .where('license_id = :id OR existing_license_id = :id', id: lid)
                    .order(:created_at).last&.role_for(lid) || 'zweitlizenz'
  end

  # Reaktivierung nach Transfer (Festlegung 23.12.2026): dieselbe Kombination,
  # keine neuen Zustimmungen, aber die Frist für Zweitlizenzen (§ 6.5),
  # gemessen an der Reaktivierung. Admin ausgenommen.
  def gf_reactivation_deadline!(player, license, team)
    return unless GfLicenseRequest.enabled?

    ph = current_user.permission_hash
    return if ph[:admin].present?

    flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
    return unless flow.existing_license(team, license['season_id'])

    reason = flow.deadline_reason(license['season_id'])
    raise Refused, reason if reason
  end

  # Rückzug über die Lizenzliste bei offenem Zweitlizenz-Antrag: wie der
  # Rückzug des Antrags (Status „zurückgezogen“, Karenzzeit wie beim normalen
  # Antrag), nur Verein und Admin (C2). Gibt true zurück, wenn behandelt.
  def gf_withdraw_via_request(player, license_id, team)
    request = GfLicenseRequest.second_licenses.open.find_by(player_id: player.id, license_id: license_id.to_s)
    return false unless request

    ph = current_user.permission_hash
    unless gf_club_side?(ph, team)
      # 422 statt 403: Ein 403 schickte die Seite auf die Startseite.
      render json: { message: 'Einen Zweitlizenz-Antrag ziehen nur der Verein und der Admin zurück.' },
             status: :unprocessable_entity
      return true
    end

    license = player.license_by_id(license_id)
    if license && License.pending_reactivation?(license)
      gf_withdraw_reactivation(player, license_id, request)
    else
      ActiveRecord::Base.transaction { GfLicenseRequestFlow.new(player, user: current_user, ph:).withdraw!(request) }
      render json: { success: true }
    end
    true
  end

  # Reaktivierung nach Transfer zurückziehen, während noch ein Antrag offen ist:
  # wie sonst kostenfrei zurück auf „ungültig wg. Transfer“, der Antrag schließt
  # mit (Review 23.12.2026).
  def gf_withdraw_reactivation(player, license_id, request)
    Player.transaction do
      player.lock!
      request.close!('withdrawn', by: current_user.id, reason: 'vom Verein zurückgezogen')
      player.withdraw_reactivation!(player.license_by_id(license_id), current_user.id)
      player.save!(validate: false)
    end
    render json: { success: true }
  end

  # Vorbedingung auf dem gesperrten Stand (meta_user_license_change): Zwischen
  # Prüfung und Sperre kann die SBK erteilt oder ein Doppelklick schon wieder
  # eingestellt haben (Review 23.12.2026).
  def gf_stale_license_change(player, status)
    license = Array(player.licenses).find { |l| l.is_a?(Hash) && params[:license_id].in?([l['id'], l['_id']]) }
    return nil unless license

    current = LicenseEffectiveStatus.current_status_id(license)
    return 'Die Lizenz ist nicht mehr beantragt.' if status == License::WITHDRAWN && current != License::REQUESTED
    return 'Die Lizenz ist bereits beantragt oder erteilt.' if
      status == License::REQUESTED && License::ACTIVE_STATUSES.include?(current)

    nil
  end

  # Statuswechsel durch den Verein (Wiedereinstellen, Rückzug) in einer
  # Transaktion mit Sperre: Ein dabei angelegter Zweitlizenz-Antrag fällt mit
  # dem Speichern, auch bei einer Exception, und ein Doppelklick legt keinen
  # zweiten an (Review 23.12.2026).
  def meta_user_license_change(status, express_league: nil)
    Player.transaction do
      player = Player.lock.find(params[:id])
      stale = gf_stale_license_change(player, status)
      next render json: { message: stale }, status: :unprocessable_entity if stale

      meta_user_license_change!(player, status, express_league)
    end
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
