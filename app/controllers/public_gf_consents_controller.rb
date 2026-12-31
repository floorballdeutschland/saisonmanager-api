# Bestätigungsseite der Person (bzw. Erziehungsberechtigten) zum Zweitlizenz-
# oder Tauschantrag (#1063). `view` zeigt nur, worum es geht, `decide`
# entscheidet. Das Token steht im Link hinter `#` (geht nicht an den Server)
# und kommt nur im Rumpf eines POST an, nie in einer URL: So steht es in keinem
# Server-Log (Review 23.12.2026). Mail-Scanner, die Links vorab abrufen, laden
# nur die Seite.
class PublicGfConsentsController < ApplicationController
  skip_before_action :authenticate_user

  # POST public/gf_consent/view { token }
  def show
    consent = find_consent
    return render json: { message: 'Der Link ist ungültig oder abgelaufen.' }, status: :not_found unless consent

    request = consent.gf_license_request
    minor = guardian?(consent)
    render json: {
      # Minderjährig: Die Seite fragt Name und Sorgerecht ab (#1087). Die zweite
      # sorgeberechtigte Person bestätigt nur ihren Namen.
      minor:, second_guardian: consent.party == 'second_guardian',
      signer_name: (consent.signer_name if minor),
      kind: request.kind, kind_label: GfLicenseRequestMailer::KIND_LABELS[request.kind],
      player_name: "#{request.player.first_name} #{request.player.last_name}",
      competition: request.female ? 'Großfeld Damen' : 'Großfeld Herren',
      team_name: request.team&.name, league_name: request.team&.league&.name,
      existing_team_name: request.existing_team&.name, existing_league_name: request.existing_team&.league&.name,
      requested_role: request.requested_role, open: request.open?
    }
  end

  # POST public/gf_consent { token, decision: approve|reject, reason,
  #   signer_name, custody, second_name, second_email }
  def decide
    consent = find_consent
    return render json: { message: 'Der Link ist ungültig oder abgelaufen.' }, status: :not_found unless consent
    unless %w[approve reject].include?(params[:decision])
      return render json: { message: 'Ungültige Entscheidung.' }, status: :unprocessable_entity
    end

    flow = GfLicenseRequestFlow.new(consent.gf_license_request.player, user: nil, ph: {})
    signer = GfConsentSigner.new(consent, params, minor: guardian?(consent))
    error = flow.decide_consent!(consent, params[:decision] == 'approve', via: 'link', reason: refusal_reason, signer:)
    return render json: { message: error }, status: :unprocessable_entity if error

    render json: { success: true, decision: params[:decision] }
  end

  private

  REASON_MAX_LENGTH = 500

  # Grund nur bei einer Ablehnung, freiwillig.
  def refusal_reason
    return nil unless params[:decision] == 'reject' && params[:reason].is_a?(String)

    params[:reason].strip.first(REASON_MAX_LENGTH).presence
  end

  # Hier entscheiden Sorgeberechtigte. Die zweite sorgeberechtigte Person auch
  # dann noch mit Namen, wenn die Person inzwischen volljährig ist.
  def guardian?(consent)
    consent.party == 'second_guardian' ||
      GfLicenseRequestFlow.new(consent.gf_license_request.player, user: nil, ph: {}).minor?
  end

  def find_consent
    consent = GfLicenseConsent.find_by_token(params[:token])
    consent if consent&.person? && consent.status == 'pending' && consent.gf_license_request.open?
  end
end
