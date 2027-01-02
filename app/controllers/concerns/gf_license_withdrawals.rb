# Rückzug und Wiedereinstellen über die Lizenzliste unter Sperre (Review
# 23.12.2026): Prüfung des Status auf dem gesperrten Stand, Rückzug eines
# offenen Zweitlizenz-Antrags (#1063) über den Antrag, Reaktivierung nach
# Transfer zurück auf „ungültig wg. Transfer“.
module GfLicenseWithdrawals
  extend ActiveSupport::Concern

  private

  # Rückzug über die Lizenzliste bei offenem Zweitlizenz-Antrag: wie der
  # Rückzug des Antrags (Status „zurückgezogen“, Karenzzeit wie beim normalen
  # Antrag), nur Verein und Admin (C2). Gibt true zurück, wenn behandelt.
  def gf_withdraw_via_request(player, license_id, team)
    license = player.license_by_id(license_id)
    request = GfLicenseRequest.second_licenses.open.find_by(player_id: player.id, license_id: license_id.to_s) ||
              GfLicenseRequest.refused_for(player.id, license)
    return false unless request

    ph = current_user.permission_hash
    unless gf_club_side?(ph, team)
      # 422 statt 403: Ein 403 schickte die Seite auf die Startseite.
      render json: { message: 'Einen Zweitlizenz-Antrag ziehen nur der Verein und der Admin zurück.' },
             status: :unprocessable_entity
      return true
    end

    # Nach einer Ablehnung gibt es keinen Antrag mehr zu schließen.
    return false unless request.open? || request.awaiting_correction?

    if license && License.pending_reactivation?(license)
      return false unless request.open?

      gf_withdraw_reactivation(player, license_id, request)
    else
      done = ActiveRecord::Base.transaction { GfLicenseRequestFlow.new(player, user: current_user, ph:).withdraw!(request) }
      return render json: { success: true } if done

      render json: { message: 'Der Antrag ist nicht mehr offen.' }, status: :unprocessable_entity
    end
    true
  end

  # Reaktivierung nach Transfer zurückziehen, während noch ein Antrag offen ist:
  # wie sonst kostenfrei zurück auf „ungültig wg. Transfer“, der Antrag schließt
  # mit, die Markierung an der Lizenz entfällt. Unter Sperre: Hat die SBK
  # inzwischen entschieden, gilt das (Review 23.12.2026).
  def gf_withdraw_reactivation(player, license_id, request)
    error = nil
    Player.transaction do
      player.lock!
      request.lock!
      license = player.license_by_id(license_id)
      unless request.open? && license && License.pending_reactivation?(license)
        error = 'Die Reaktivierung ist nicht mehr beantragt.'
        next
      end

      request.close!('withdrawn', by: current_user.id, reason: 'vom Verein zurückgezogen')
      license.delete(GfLicenseRequest::LICENSE_KEY)
      player.withdraw_reactivation!(license, current_user.id)
      player.save!(validate: false)
      GfLicenseRequestNotifier.after_commit { GfLicenseRequestNotifier.closed(request.reload) }
    end
    return render json: { message: error }, status: :unprocessable_entity if error

    render json: { success: true }
  end

  # Rückzug über die Lizenzliste ohne offenen Zweitlizenz-Antrag, unter Sperre
  # mit Statusprüfung auf dem gesperrten Stand: Reaktivierung zurück auf
  # „ungültig wg. Transfer“, in der Karenzzeit kostenfrei gelöscht, sonst
  # „zurückgezogen“. Eine eben erteilte Lizenz zieht so niemand mehr zurück
  # (Review 23.12.2026).
  def withdraw_license_locked
    Player.transaction do
      player = Player.lock.find(params[:id])
      license = Array(player.licenses).find { |l| l.is_a?(Hash) && params[:license_id].in?([l['id'], l['_id']]) }
      unless license && LicenseEffectiveStatus.current_status_id(license) == License::REQUESTED
        next render json: { message: 'Nur beantragte Lizenzen können zurückgezogen werden.' },
                    status: :unprocessable_entity
      end

      if License.pending_reactivation?(license)
        player.withdraw_reactivation!(license, current_user.id)
        next render_withdrawn(player)
      end

      anchor = License.grace_period_anchor(license['history'])
      next meta_user_license_change!(player, License::WITHDRAWN, nil) unless
        anchor && (Time.current - anchor['created_at'].to_time) < License.grace_period

      player.licenses.reject! { |l| l.equal?(license) }
      render_withdrawn(player, grace_period_deletion: true)
    end
  end

  def render_withdrawn(player, extra = {})
    return render json: { success: true }.merge(extra) if player.save

    render json: { message: player.errors }, status: :unprocessable_entity
    raise ActiveRecord::Rollback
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
    if status == License::REQUESTED && current == License::TRANSFER
      return 'Eine Lizenz „ungültig wg. Transfer“ lässt sich nur mit einem neuen Antrag für die Mannschaft ' \
             'reaktivieren.'
    end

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

  # Statuswechsel durch SBK/Admin (handle_license_request), nach der Sperre:
  # Die Prüfungen davor liefen auf dem ungesperrten Stand; eine gleichzeitige
  # Entscheidung soll nicht an ihnen vorbeikommen (Review 23.12.2026).
  def license_change_refusal_after_lock(licenses, index, assignment, free_of_charge)
    license = index && licenses[index]
    return 'Lizenz nicht gefunden.' unless license

    license_change_blocked_reason(assignment.player.id, license, free_of_charge) ||
      assignment.transition_blocked_reason(license, params[:license_status_id].to_i)
  end

  # Regeln je Zielstatus (License.change_blocked_reason) und Grund-Pflicht beim
  # Ablehnen eines Zweitlizenz-Antrags (Fund 10). Absagetext oder nil.
  def license_change_blocked_reason(player_id, license, free_of_charge)
    target = params[:license_status_id].to_i
    gf_denial_reason_refusal(player_id, license, target, params[:reason]) ||
      License.change_blocked_reason(license, target, params[:reason], free_of_charge:)
  end
end
