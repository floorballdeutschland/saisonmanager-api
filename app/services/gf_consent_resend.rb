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

  # Zeitpunkte der erneuten Anfragen in LIMIT_WINDOW.
  def self.recent(request, consent)
    return [] unless consent

    Array(request.data['resends'].to_h[consent.id.to_s]).select { |at| Time.zone.parse(at.to_s) > LIMIT_WINDOW.ago }
  end

  def initialize(consent, user:, ph:)
    @consent = consent
    @request = consent.gf_license_request
    @user = user
    @ph = ph
  end

  # nil bei Erfolg, sonst Result mit Text und HTTP-Status. Prüfung und Vermerk
  # unter derselben Sperrfolge wie Upload und Entscheidung (Person, Antrag,
  # Zustimmung), damit keine von beiden überschrieben wird; die Mail danach.
  def call(email = nil)
    email = email.to_s.strip.presence
    target = nil
    result = nil
    ActiveRecord::Base.transaction do
      @request.player.lock!
      @request.lock!
      @consent.lock!
      target = @consent.person? ? email || @consent.email.presence : email
      result = state_refusal || target_refusal(email, target) || limit_refusal(target)
      reserve(target) unless result
    end
    return result if result
    return refuse('Keine Empfängeradresse vorhanden.') unless GfLicenseRequestNotifier.ask(@consent, to: target)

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

  def state_refusal
    return refuse('Diese Zustimmung ist nicht mehr offen.') unless @request.open? && @consent.status == 'pending'
    if @consent.party == 'game_operation' && !@request.club_consents_complete?
      return refuse('Die SBK wird gefragt, sobald Person und Vereine zugestimmt haben.')
    end

    refuse('Das hochgeladene Formular liegt der SBK zur Bestätigung vor.') if @consent.document_pending?
  end

  def target_refusal(email, target)
    error = email && address_error(email)
    return refuse(error) if error
    return nil unless @consent.person?
    # Bewusst ohne Adresse angelegt: nicht still auf die im Profil ausweichen.
    if target.blank?
      return refuse('Für diese Zustimmung ist das Formular gewählt. Soll die Person per Mail zustimmen, bitte ihre ' \
                    'Adresse angeben.')
    end

    refuse('Die Person ist inzwischen volljährig. Bitte ihre eigene Adresse angeben.') if
      email.nil? && @consent.outgrown_guardian_link?
  end

  def limit_refusal(target)
    return refuse(wait_message, :too_many_requests) if waiting? && !changed?(target)

    refuse(LIMIT_MESSAGE, :too_many_requests) if !admin? && recent_resends.size >= LIMIT
  end

  def changed?(target)
    @consent.person? && !same?(target, @consent.email)
  end

  def recent_resends
    self.class.recent(@request, @consent)
  end

  # Versand vermerken (der Admin ist vom Limit ausgenommen); bei der Person
  # Adresse und, statt eines zurückgewiesenen Formulars, der Weg per Mail.
  def reserve(target)
    unless admin?
      log = @request.data['resends'].to_h.merge(@consent.id.to_s => recent_resends + [Time.current.iso8601])
      @request.update_columns(data: @request.data.merge('resends' => log))
    end
    return unless @consent.person?

    attrs = { email: target, document_status: nil, document_reject_reason: nil }
    attrs.merge!(email_changed_at: Time.current, email_changed_by: @user&.id) if changed?(target)
    @consent.update_columns(attrs)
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
    if @consent.party == 'second_guardian' && same?(email, @request.player.email)
      return 'Das ist die Adresse der*des Spieler*in, nicht die der/des weiteren Sorgeberechtigten.'
    end
    return nil unless club_addresses.contact?(email)

    'Die Kontaktadresse des Vereins ist nicht die Adresse der Person. Ohne Adresse der Person bitte das ' \
      'Formular verwenden.'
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
