# Zweitlizenz-Antrag im Lizenzantrag (#1063). Ist der Ablauf eingeschaltet und
# hat die Person im selben Wettbewerb schon eine GF-Ligalizenz (erteilt oder
# beantragt), wird der Lizenzantrag ein Zweitlizenz-Antrag: Rolle Pflicht,
# Vorabprüfung (Frist am Antragszeitpunkt, § 6.2/6.3/6.5, U19, Kontingent der
# erteilten Kombinationen), Zustimmungen. Express ist möglich und wirkt erst,
# wenn der Antrag bei der SBK liegt. Der Admin darf die Prüfung mit
# Begründung übergehen.
module GfSecondLicenseRequests
  extend ActiveSupport::Concern
  include GfPersonEmailParams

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

    # Dritte GF-Lizenz (Fund 27): Der Verein bekommt die Absage, der Admin
    # stellt einen normalen Antrag ohne Zweitlizenz-Antrag; die Ausnahme
    # begründet er beim Erteilen (GfRoleAssignment#on_approve).
    third = flow.third_license_reason(team, league.season_id)
    return ph[:admin].present? ? nil : third if third

    role = params[:gf_requested_role].presence
    unless PlayerGfRoles::GF_ROLES.include?(role)
      return 'Die Person hat im Wettbewerb bereits eine Ligalizenz. Bitte festlegen, ob die neue Lizenz ' \
             'Erst- oder Zweitlizenz sein soll.'
    end

    existing_team = player.gf_team_of(existing)
    address = flow.guardian_email_refusal(guardian_email, [team, existing_team])
    return address if address

    reasons = flow.blocked_reasons(team, existing, league.season_id)
    override = ph[:admin].present? && params[:gf_override_reason].present?
    return reasons.join(' ') if reasons.any? && !override

    address = gf_person_email_refusal(flow, team, existing_team, guardian_email)
    return address if address

    @gf_created_request = flow.create_second_license_request!(new_license, team, existing, role, guardian_email:,
                                                              explicit_email: gf_person_email_param,
                                                              consent_form: gf_person_consent_form?)
    return GF_OPEN_REQUEST_REFUSAL unless @gf_created_request

    @gf_created_request.update!(data: { 'override_reason' => params[:gf_override_reason] }) if override && reasons.any?
    nil
  end

  # Erfolgsantwort des Lizenzantrags (Fund 3): mit angelegtem Antrag samt
  # Zustimmungen, damit die Oberfläche die Zustimmung der Person hochladen kann.
  def gf_license_request_response
    return { success: true } unless @gf_created_request

    consents = @gf_created_request.consents.reload.sort_by(&:id).map { |c| { id: c.id, party: c.party, status: c.status } }
    { success: true, gf_license_request: { id: @gf_created_request.id, consents: } }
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
  # Antrag, sonst eine Absage (#1077). Die Frist misst die erste Beantragung. Der Admin
  # ist ausgenommen. Gibt eine Absage oder nil zurück; die Lizenz trägt den
  # neuen Status `beantragt` schon (im Speicher).
  #
  # Nicht für Kopien, Ausnahmen und vergangene Saisons: Dort gelten die
  # GF-Regeln nicht (wie GfRoleAssignment#competition_context).
  #
  # `by_club`: Beantragt der Verein erneut, braucht die Zustimmung der Person
  # wie beim ersten Antrag eine Adresse oder das Formular (#1087). Öffnet die
  # SBK wieder, trägt der Verein sie in der Antragsliste nach.
  def gf_reopened_second_license_refusal(player, license, by_club: false)
    return nil unless GfLicenseRequest.enabled? && license.is_a?(Hash)

    ph = current_user.permission_hash
    target = gf_reopened_target(license)
    return nil if ph[:admin].present? || target.nil?

    flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
    return nil if flow.rules_exempt?(license)

    team = Team.find_by(id: license['team_id'])
    existing = team && flow.existing_license(team, license['season_id'])
    return nil unless existing

    # Dritte GF-Lizenz (Fund 27): kein neuer Zweitlizenz-Antrag, sondern die
    # Absage; den Admin nimmt die Prüfung oben aus.
    third = flow.third_license_reason(team, license['season_id'])
    return third if third
    # Eine abgelehnte Reaktivierung nach Transfer bleibt eine Reaktivierung
    # (Festlegung 23.12.2026): dieselbe Kombination, keine neuen Zustimmungen,
    # nur die Frist, gemessen an der Reaktivierung (wie request_license).
    return gf_reactivation_deadline_reason(flow, license, team) if License.pending_reactivation?(license)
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

    role = gf_reopened_role(player, lid)
    return by_club ? GF_REOPEN_ROLE_REFUSAL : GF_REOPEN_ROLE_REFUSAL_SBK unless role

    address = by_club && gf_person_email_refusal(flow, team, player.gf_team_of(existing), license['guardian_email'])
    return address if address

    @gf_created_request = flow.create_second_license_request!(license, team, existing, role,
                                                              guardian_email: license['guardian_email'],
                                                              explicit_email: gf_person_email_param,
                                                              consent_form: gf_person_consent_form?)
    @gf_created_request ? nil : GF_OPEN_REQUEST_REFUSAL
  end

  def gf_reactivation_deadline_reason(flow, license, team)
    entries = Array(license['history']).select { |h| h.is_a?(Hash) && h[License::REACTIVATION_KEY] }
    latest = entries.max_by { |h| LicenseEffectiveStatus.sort_key(h) }
    at = latest && latest['created_at'].presence && Time.zone.parse(latest['created_at'].to_s)
    flow.deadline_reason(license['season_id'], team:, measured_on: at && Setting.berlin_date(at))
  end

  # Die neue Lizenz eines schon erteilten Antrags lebt wieder auf (die
  # bestehende ist noch offen): Der Antrag zählt die Person im Kontingent erst
  # ab jetzt wieder, also vorher prüfen, auf dem Stand ohne sie (Review
  # 23.12.2026). Zustimmungen und Frist hat der Antrag. Lebt dagegen die
  # bestehende Lizenz wieder auf, ist der Antrag schon `converted` (der
  # Abgleich beim Ablehnen), und es entsteht ein neuer Antrag mit
  # Zustimmungen: Die Lage hat sich geändert.
  def gf_reopened_quota_refusal(flow, player, team, existing)
    season_id, = GfLicenseRequestFlow.competition_key(team, existing['season_id'])
    reasons = flow.quota_reasons(team, player.gf_team_of(existing), season_id)
    reasons.any? ? reasons.join(' ') : nil
  end

  GF_OPEN_REQUEST_REFUSAL = 'Für diese Person ist im Wettbewerb bereits ein Zweitlizenz-Antrag offen.'.freeze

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
  # die Lizenz beteiligt war – als neue oder als bestehende Lizenz –, sonst nil:
  # Dann legt der Verein sie fest (#1077).
  def gf_reopened_role(player, lid)
    role = params[:gf_requested_role].presence
    return role if PlayerGfRoles::GF_ROLES.include?(role)

    GfLicenseRequest.second_licenses.where(player_id: player.id)
                    .where('license_id = :id OR existing_license_id = :id', id: lid)
                    .order(:created_at).last&.role_for(lid)
  end

  GF_REOPEN_ROLE_REFUSAL = 'Die Person hat im Wettbewerb bereits eine Ligalizenz. Beim erneuten Beantragen legt ' \
                           'der Verein fest, ob die Lizenz Erst- oder Zweitlizenz sein soll.'.freeze

  # Die SBK hat dafür keine Auswahl: etwa eine Ablehnung aus der Zeit vor dem
  # Einschalten, die sie widerrufen will.
  GF_REOPEN_ROLE_REFUSAL_SBK = 'Die Person hat im Wettbewerb bereits eine Ligalizenz, und zu dieser Lizenz gibt es ' \
                               'keinen Zweitlizenz-Antrag. Bitte den Verein, sie erneut zu beantragen und dabei ' \
                               'Erst- oder Zweitlizenz zu wählen. War die Ablehnung ein Versehen, kann auch der ' \
                               'Admin sie widerrufen.'.freeze

  # Reaktivierung nach Transfer (Festlegung 23.12.2026): dieselbe Kombination,
  # keine neuen Zustimmungen, aber die Frist für Zweitlizenzen (§ 6.5),
  # gemessen an der Reaktivierung. Admin ausgenommen.
  def gf_reactivation_deadline!(player, license, team)
    return unless GfLicenseRequest.enabled?

    ph = current_user.permission_hash
    return if ph[:admin].present?

    flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
    return unless flow.existing_license(team, license['season_id'])

    reason = flow.deadline_reason(license['season_id'], team:)
    raise Refused, reason if reason
  end

  # Express-Mail beim Antrag; beim Zweitlizenz-Antrag erst, wenn alle
  # Zustimmungen vorliegen (GfLicenseRequestNotifier.express_ready).
  # Die Express-Liga stammt aus dem Antrag (bei Fortführungen aus dem Team, an
  # dem der Verein beantragt hat), wie beim normalen Antrag; der Antrag merkt
  # sie sich (Review 23.12.2026).
  def gf_express_mail_now?(express_league)
    return false if express_league.blank?
    return true if @gf_created_request.nil?

    @gf_created_request.update_columns(data: @gf_created_request.data.merge('express_league_id' => express_league.id))
    false
  end

  # Ablehnen eines offenen Zweitlizenz-Antrags nur mit Grund (Fund 10,
  # Staging-Test 28.12.2026): Der Grund geht an den Antrag und in die Mails an
  # Person und Vereine. Absagetext oder nil.
  def gf_denial_reason_refusal(player_id, license, target, reason)
    return nil unless target == License::DENIED && reason.to_s.strip.empty? && license.is_a?(Hash)
    return nil unless gf_open_second_license_request?(player_id, license)

    GF_DENIAL_REASON_REFUSAL
  end

  def gf_open_second_license_request?(player_id, license)
    request_id = license[GfLicenseRequest::LICENSE_KEY]
    return true if request_id.present? && GfLicenseRequest.second_licenses.open.exists?(id: request_id)

    GfLicenseRequest.second_licenses.open.exists?(player_id:, license_id: Player.license_entry_id(license).to_s)
  end

  GF_DENIAL_REASON_REFUSAL = 'Bitte einen Grund für die Ablehnung angeben.'.freeze

  # Kostenfrei ablehnen: Admin immer, eine SBK nur beim offenen
  # Zweitlizenz-Antrag mit vollem Kontingent (#1063).
  # Absagetext oder nil: kostenfrei ablehnen darf der Admin, die SBK nur einen
  # offenen Zweitlizenz-Antrag bei vollem Kontingent.
  def gf_free_rejection_refusal(free_of_charge, player, license)
    return nil unless free_of_charge

    ph = current_user.permission_hash
    return nil if ph[:admin].present?

    request = GfLicenseRequest.second_licenses.open.find_by(player_id: player.id,
                                                            license_id: Player.license_entry_id(license).to_s)
    return 'Kostenfrei ablehnen darf nur ein Admin.' unless request

    GfLicenseRequestFlow.new(player, user: current_user, ph:).free_rejection_refusal(request)
  end
end
