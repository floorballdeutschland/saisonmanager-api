# frozen_string_literal: true

# Der Antrag des Vereins, der eine Lizenz „ungültig wg. Transfer" reaktiviert
# (PlayersController#request_license, siehe Player#reactivatable_license_for).
#
# Ausgelagert, weil PlayersController an seiner Metrics/ClassLength-Grenze
# liegt und request_license an seiner Komplexitaetsgrenze.
module LicenseReactivationRequest
  extend ActiveSupport::Concern

  private

  # Ergebnis-Symbol wie in request_license. Geschrieben wird nur bei :ok;
  # jede Absage kommt vor der ersten Aenderung am Profil.
  def reactivation_request(player, license, team, ph, express_requested, guardian_email, minor_consent_at)
    # Admins bleiben wie beim Antrag von der Mitgliedschaftspruefung
    # ausgenommen, damit Korrekturen an Altdaten moeglich sind.
    return :not_returned if ph[:admin].blank? && !player.returned_after_transfer?(license, team)
    # Kostenfrei heisst auch ohne Expresszuschlag. Still ignorieren waere
    # schlechter: Der Verein haette das Haekchen gesetzt und wartete auf eine
    # Eilbearbeitung, die niemand ausloest.
    return :reactivation_express if express_requested

    gf_reactivation_check!(player, license, team, guardian_email) # #1063

    player.request_reactivation!(license, current_user.id, guardian_email:, minor_consent_at:)
    player.save ? :ok : :save_failed
  end

  # Reaktivierung nach Transfer (Festlegung 23.12.2026): dieselbe Kombination,
  # keine neuen Zustimmungen, aber die Frist für Zweitlizenzen (§ 6.5),
  # gemessen an der Reaktivierung. Admin ausgenommen. War die Lizenz nie
  # erteilt, gab es keine Kombination, der alle zugestimmt haben: Dann braucht
  # es einen Zweitlizenz-Antrag (Review 02.01.2027).
  def gf_reactivation_check!(player, license, team, guardian_email)
    return unless GfLicenseRequest.enabled?
    unless License.ever_approved?(license)
      return gf_second_license_request!(player, license, team, team.league, guardian_email)
    end

    ph = current_user.permission_hash
    return if ph[:admin].present?

    flow = GfLicenseRequestFlow.new(player, user: current_user, ph:)
    return unless flow.existing_license(team, license['season_id'])

    reason = flow.deadline_reason(license['season_id'], team:)
    raise GfSecondLicenseRequests::Refused, reason if reason
  end
end
