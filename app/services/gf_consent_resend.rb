# „Erneut senden“ einer Zustimmungsanfrage (#1063, Festlegung 23.12.2026),
# gemeinsam für Verein, SBK und Admin. Wer überhaupt senden und wer eine andere
# Adresse eingeben darf, prüfen die Controller:
# - eine andere Adresse für die Person: antragstellender Verein und Admin,
# - für Vereins- und SBK-Zustimmungen: nur der Admin; sonst gelten die im
#   Vereins- bzw. SBK-Profil hinterlegten Adressen.
#
# Hier gilt für alle außer dem Admin:
# - höchstens ein Versand je Zustimmung in WAIT,
# - die Kontaktadresse eines beteiligten Vereins ist nie die Adresse der Person.
# Eine geänderte Adresse der Person wird mit Zeitpunkt und Benutzer vermerkt;
# die SBK sieht beides.
class GfConsentResend
  WAIT = 10.minutes

  Result = Struct.new(:message, :status)

  def initialize(consent, user:, ph:)
    @consent = consent
    @request = consent.gf_license_request
    @user = user
    @ph = ph
  end

  # nil bei Erfolg, sonst Result mit Text und HTTP-Status.
  def call(email = nil)
    return refuse('Diese Zustimmung ist nicht mehr offen.') unless @request.open? && @consent.status == 'pending'
    return refuse(wait_message, :too_many_requests) if waiting?

    email = email.to_s.strip.presence
    error = email && address_error(email)
    return refuse(error) if error

    changed = @consent.party == 'person' && email.present? && !same?(email, @consent.email)
    email ||= stored_person_email if @consent.party == 'person'
    return refuse('Keine Empfängeradresse vorhanden.') unless GfLicenseRequestNotifier.ask(@consent, to: email)

    @consent.update_columns(email_changed_at: Time.current, email_changed_by: @user&.id) if changed
    nil
  end

  private

  def admin?
    @ph[:admin].present?
  end

  def refuse(message, status = :unprocessable_entity)
    Result.new(message, status)
  end

  def waiting?
    !admin? && @consent.last_sent_at.present? && @consent.last_sent_at > WAIT.ago
  end

  def wait_message
    at = (@consent.last_sent_at + WAIT).in_time_zone(Setting.berlin_zone)
    "Die Anfrage wurde gerade erst gesendet. Erneut senden geht ab #{at.strftime('%H:%M')} Uhr."
  end

  def address_error(email)
    return 'Bitte eine gültige E-Mail-Adresse angeben.' unless email.match?(URI::MailTo::EMAIL_REGEXP)
    return nil if admin? || @consent.party != 'person'
    return nil unless club_addresses.contact?(email)

    'Die Kontaktadresse des Vereins ist nicht die Adresse der Person. Ohne Adresse der Person bitte die ' \
      'unterschriebene Zustimmung hochladen.'
  end

  # Hinterlegt: die Adresse der Zustimmung, sonst die aus dem Profil.
  def stored_person_email
    @consent.email.presence ||
      GfLicenseRequestFlow.new(@request.player, user: @user, ph: @ph).person_email_on_file(@request.involved_club_ids)
  end

  def club_addresses
    @club_addresses ||= GfClubAddresses.new(@request.involved_club_ids)
  end

  def same?(one, other)
    one.to_s.strip.casecmp?(other.to_s.strip)
  end
end
