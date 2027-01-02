# Adresse der Person bzw. der Erziehungsberechtigten im Zweitlizenz-Antrag
# (#1063, Fund 3 aus dem Staging-Test 28.12.2026). Ausgelagert aus
# GfSecondLicenseRequests (Metrics/ModuleLength).
module GfPersonEmailParams
  extend ActiveSupport::Concern

  GF_PERSON_EMAIL_REFUSAL = 'Bitte eine E-Mail-Adresse der Person bzw. der Erziehungsberechtigten angeben. Gibt es ' \
                            'keine, bitte das Formular verwenden.'.freeze

  private

  # Adresse der Person bzw. der Erziehungsberechtigten (Fund 3): angegeben
  # (`gf_person_email`) oder hinterlegt. Sie ist Pflicht (#1087), außer der
  # Verein wählt ausdrücklich das Formular (`gf_person_consent_form`): Dann
  # entsteht die Zustimmung ohne Adresse und ohne Mail, auch wenn eine
  # hinterlegt ist. Absagetext oder nil.
  def gf_person_email_refusal(flow, team, existing_team, guardian_email)
    return nil if gf_person_consent_form?

    email = gf_person_email_param
    return 'Bitte eine gültige E-Mail-Adresse der Person angeben.' if email && !email.match?(URI::MailTo::EMAIL_REGEXP)

    refusal = flow.person_email_refusal(email, team, existing_team)
    return refusal if refusal
    return nil if flow.planned_person_email(team, existing_team, guardian_email, email).present?

    GF_PERSON_EMAIL_REFUSAL
  end

  def gf_person_consent_form?
    [true, 'true'].include?(params[:gf_person_consent_form])
  end

  def gf_person_email_param
    params[:gf_person_email].is_a?(String) ? params[:gf_person_email].strip.presence : nil
  end
end
