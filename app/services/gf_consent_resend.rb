# „Erneut senden“ einer Zustimmungsanfrage (#1063, Festlegung 23.12.2026),
# gemeinsam für Verein, SBK und Admin. Wer überhaupt senden und wer eine andere
# Adresse eingeben darf, prüfen die Controller:
# - eine andere Adresse für die Person: antragstellender Verein und Admin,
# - für Vereins- und SBK-Zustimmungen: nur der Admin; sonst gelten die im
#   Vereins- bzw. SBK-Profil hinterlegten Adressen.
#
# Hier gilt für alle außer dem Admin:
# - höchstens ein Versand je Zustimmung und Adresse in WAIT; an eine geänderte
#   Adresse (etwa ein korrigierter Tippfehler) geht es sofort,
# - die Kontaktadresse eines beteiligten Vereins ist nie die Adresse der Person.
# Die SBK wird erst gefragt, wenn Person und Vereine zugestimmt haben.
# Geht die Anfrage an eine andere Adresse der Person als bisher, wird das mit
# Zeitpunkt und Benutzer vermerkt; die SBK sieht beides.
class GfConsentResend
  WAIT = 10.minutes
  # Höchstens so viele erneute Anfragen je Zustimmung in LIMIT_WINDOW, auch an
  # wechselnde Adressen: Die Wartezeit gilt nur je Adresse.
  LIMIT = 5
  LIMIT_WINDOW = 24.hours

  LIMIT_MESSAGE = "Die Anfrage wurde in den letzten 24 Stunden schon #{LIMIT} Mal erneut gesendet. " \
                  'Bitte später noch einmal versuchen.'.freeze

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
    if @consent.party == 'game_operation' && !@request.club_consents_complete?
      return refuse('Die SBK wird gefragt, sobald Person und Vereine zugestimmt haben.')
    end

    if @consent.document_pending?
      return refuse('Das hochgeladene Formular liegt der SBK zur Bestätigung vor.')
    end

    email = email.to_s.strip.presence
    error = email && address_error(email)
    return refuse(error) if error

    target = @consent.person? ? email || stored_person_email : email
    changed = @consent.person? && target.present? && !same?(target, @consent.email)
    return refuse(wait_message, :too_many_requests) if waiting? && !changed
    return refuse('Keine Empfängeradresse vorhanden.') if @consent.person? && target.blank?
    return refuse(LIMIT_MESSAGE, :too_many_requests) unless reserve_slot
    return refuse('Keine Empfängeradresse vorhanden.') unless GfLicenseRequestNotifier.ask(@consent, to: target)

    @consent.update_columns(email_changed_at: Time.current, email_changed_by: @user&.id) if changed
    # Statt eines zurückgewiesenen Formulars entscheidet jetzt die Person.
    @consent.update_columns(document_status: nil, document_reject_reason: nil) if @consent.document_status == 'rejected'
    mark_sbk_asked if @consent.party == 'game_operation'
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

  # Vermerkt den Versand unter Sperre am Antrag; false, wenn das Limit erreicht
  # ist. Der Admin ist ausgenommen.
  def reserve_slot
    return true if admin?

    @request.with_lock do
      log = @request.data['resends'].to_h
      recent = Array(log[@consent.id.to_s]).select { |at| Time.zone.parse(at.to_s) > LIMIT_WINDOW.ago }
      next false if recent.size >= LIMIT

      log = log.merge(@consent.id.to_s => recent + [Time.current.iso8601])
      @request.update_columns(data: @request.data.merge('resends' => log))
      true
    end
  end

  def wait_message
    at = (@consent.last_sent_at + WAIT).in_time_zone(Setting.berlin_zone)
    "Die Anfrage wurde gerade erst gesendet. Erneut senden geht ab #{at.strftime('%H:%M')} Uhr."
  end

  def address_error(email)
    return 'Bitte eine gültige E-Mail-Adresse angeben.' unless email.match?(URI::MailTo::EMAIL_REGEXP)
    return nil if admin? || !@consent.person?
    if other_guardian_address?(email)
      return 'Beide Sorgeberechtigten brauchen eine eigene E-Mail-Adresse.'
    end
    return nil unless club_addresses.contact?(email)

    'Die Kontaktadresse des Vereins ist nicht die Adresse der Person. Ohne Adresse der Person bitte das ' \
      'Formular verwenden.'
  end

  # Hinterlegt: die Adresse der Zustimmung, sonst die aus dem Profil.
  def stored_person_email
    return @consent.email.presence if @consent.email.present? || @consent.party == 'second_guardian'

    GfLicenseRequestFlow.new(@request.player, user: @user, ph: @ph).person_email_on_file(@request.involved_club_ids)
  end

  # Getrennt lebende Sorgeberechtigte stimmen jede für sich zu (#1087).
  def other_guardian_address?(email)
    @request.consents.any? do |c|
      c.person? && c.id != @consent.id && c.email.present? &&
        GfClubAddresses.normalize(c.email) == GfClubAddresses.normalize(email)
    end
  end

  def club_addresses
    @club_addresses ||= GfClubAddresses.new(@request.involved_club_ids)
  end

  # Wie GfLicenseRequestNotifier.ask_sbks: gefragt ist gefragt.
  def mark_sbk_asked
    asked = Array(@request.data['sbk_asked']) | [@consent.id]
    @request.update_columns(data: @request.data.merge('sbk_asked' => asked))
  end

  def same?(one, other)
    one.to_s.strip.casecmp?(other.to_s.strip)
  end
end
