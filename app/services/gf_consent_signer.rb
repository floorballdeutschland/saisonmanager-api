# Wer bei der Zustimmung der Person unterschreibt (#1087): bei Minderjährigen
# die Sorgeberechtigten mit Name und Sorgerechts-Angabe, auf der Link-Seite wie
# beim hochgeladenen Formular. Volljährige machen auf der Link-Seite keine
# Zusatzangaben; am Formular steht auch ihr Name.
#
# Leben gemeinsam Sorgeberechtigte getrennt, müssen beide zustimmen: über den
# Link jede Person für sich (eigene Zustimmung `second_guardian` mit eigenem
# Link), am Formular mit zwei Unterschriften.
class GfConsentSigner
  CUSTODY = { 'sole' => 'allein sorgeberechtigt', 'joint_together' => 'gemeinsam sorgeberechtigt, zusammenlebend',
              'joint_apart' => 'gemeinsam sorgeberechtigt, getrennt lebend' }.freeze
  NAME_MAX_LENGTH = 120

  attr_reader :consent

  def initialize(consent, params, minor:)
    @consent = consent
    @params = params
    @minor = minor
  end

  # Absagetext oder nil. `form`: Angaben zum hochgeladenen Formular.
  def refusal(form: false)
    return nil unless form || @minor
    return name_refusal(name, 'der unterzeichnenden Person') unless @minor

    error = name_refusal(name, 'der/des Sorgeberechtigten')
    return error if error || consent.party == 'second_guardian'
    return 'Bitte angeben, wer sorgeberechtigt ist.' unless CUSTODY.key?(custody)
    return nil unless apart?

    name_refusal(second_name, 'der/des weiteren Sorgeberechtigten') || (second_email_refusal unless form)
  end

  # Schreibt die Angaben an die Zustimmung und legt über den Link bei getrennt
  # Lebenden die zweite Zustimmung an. Der Aufrufer hält die Sperre.
  def apply!(form: false)
    return unless form || @minor

    first = consent.party == 'person'
    consent.assign_attributes(signer_name: name, custody: (custody if @minor && first),
                              second_signer_name: (second_name if form && @minor && apart?))
    return unless !form && first && apart?

    consent.gf_license_request.consents.create!(party: 'second_guardian', email: second_email,
                                                signer_name: second_name)
  end

  private

  def text(key)
    value = @params[key]
    value.is_a?(String) ? value.squish.first(NAME_MAX_LENGTH).presence : nil
  end

  def name = text(:signer_name)
  def custody = text(:custody)
  def second_name = text(:second_name)

  def second_email
    @params[:second_email].is_a?(String) ? @params[:second_email].strip.presence : nil
  end

  def apart?
    custody == 'joint_apart'
  end

  def name_refusal(value, whose)
    return nil if value.to_s.split.size >= 2

    "Bitte Vor- und Nachnamen #{whose} angeben."
  end

  def second_email_refusal
    unless second_email&.match?(URI::MailTo::EMAIL_REGEXP)
      return 'Bitte eine gültige E-Mail-Adresse der/des weiteren Sorgeberechtigten angeben.'
    end
    if GfClubAddresses.normalize(second_email) == GfClubAddresses.normalize(consent.email)
      return 'Die/der weitere Sorgeberechtigte braucht eine eigene E-Mail-Adresse.'
    end
    if GfClubAddresses.normalize(second_email) == GfClubAddresses.normalize(consent.gf_license_request.player.email)
      return 'Das ist die Adresse der*des Spieler*in. Bitte die eigene Adresse der/des weiteren Sorgeberechtigten ' \
             'angeben.'
    end
    return nil unless GfClubAddresses.new(consent.gf_license_request.involved_club_ids).contact?(second_email)

    'Die Adresse der/des weiteren Sorgeberechtigten ist eine Kontaktadresse des Vereins. Bitte die eigene ' \
      'Adresse der Person angeben.'
  end
end
