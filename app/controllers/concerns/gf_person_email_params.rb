# Adresse der Person bzw. der Erziehungsberechtigten im Zweitlizenz-Antrag
# (#1063, Fund 3 aus dem Staging-Test 28.12.2026). Ausgelagert aus
# GfSecondLicenseRequests (Metrics/ModuleLength).
module GfPersonEmailParams
  extend ActiveSupport::Concern

  GF_PERSON_EMAIL_REFUSAL = 'Bitte eine Adresse der Person bzw. der Erziehungsberechtigten angeben oder die ' \
                            'Zustimmung hochladen.'.freeze

  private

  # Adresse der Person bzw. der Erziehungsberechtigten (Fund 3): angegeben
  # (`gf_person_email`), hinterlegt oder die Zustimmung wird gleich hochgeladen
  # (`gf_person_consent_upload`). Absagetext oder nil.
  #
  # Mit `gf_person_consent_upload` entsteht die Zustimmung der Person ohne
  # Adresse und ohne Mail, auch wenn eine hinterlegt ist: Sonst scheiterte der
  # anschließende Upload (nur ohne Adresse).
  def gf_person_email_refusal(flow, team, existing_team, guardian_email)
    return nil if gf_person_consent_upload?

    email = gf_person_email_param
    return 'Bitte eine gültige E-Mail-Adresse der Person angeben.' if email && !email.match?(URI::MailTo::EMAIL_REGEXP)

    refusal = flow.person_email_refusal(email, team, existing_team)
    return refusal if refusal
    return nil if flow.planned_person_email(team, existing_team, guardian_email, email).present?

    GF_PERSON_EMAIL_REFUSAL
  end

  def gf_person_consent_upload?
    [true, 'true'].include?(params[:gf_person_consent_upload])
  end

  def gf_person_email_param
    params[:gf_person_email].is_a?(String) ? params[:gf_person_email].strip.presence : nil
  end
end
