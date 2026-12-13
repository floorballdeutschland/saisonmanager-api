# Admin-pflegbare E-Mail-Vorlage pro Mailer-Action (Betreff, Absender, Reply-To).
#
# Ein Datensatz ist optional: existiert keiner, verwenden die Mailer ihre
# Code-Defaults (Betreff-Literal + Default-From/Reply-To). Der Body bleibt in
# dieser Ausbaustufe stets das ERB-View; die `body`-Spalte ist für eine spätere
# Body-Pflege reserviert.
class EmailTemplate < ApplicationRecord
  DEFAULT_LOCALE = 'de'.freeze

  validates :mailer_class, presence: true
  validates :action_name, presence: true
  validates :locale, presence: true
  validates :action_name, uniqueness: { scope: %i[mailer_class locale] }
  validate :from_address_is_system_sender

  # Absender, den der Mailversand verschicken darf. Über Microsoft Graph
  # (api#771) sendet der Saisonmanager nur als dieses eine Postfach, die App
  # hat für kein anderes ein Recht. Ein anderer Absender in einer Vorlage
  # ließe jede Mail dieser Vorlage scheitern. Leer heißt: Standard-Absender.
  def self.allowed_from_address
    GraphMail::Transport::SYSTEM_SENDER
  end

  # Findet die Vorlage für (Mailer, Action, Sprache). Fällt auf die Default-
  # Sprache zurück, wenn für die angefragte Sprache nichts gepflegt ist.
  def self.resolve(mailer_class, action_name, locale = DEFAULT_LOCALE)
    by_locale = find_by(mailer_class: mailer_class.to_s, action_name: action_name.to_s, locale: locale.to_s)
    return by_locale if by_locale || locale.to_s == DEFAULT_LOCALE

    find_by(mailer_class: mailer_class.to_s, action_name: action_name.to_s, locale: DEFAULT_LOCALE)
  end

  def key
    "#{mailer_class}##{action_name}"
  end

  private

  # Erlaubt ist auch die Schreibweise mit Anzeigename, etwa
  # „Saisonmanager <system@saisonmanager.de>“. Verglichen wird nur die Adresse.
  def from_address_is_system_sender
    return if from_address.blank?

    allowed = self.class.allowed_from_address
    # AddressList statt Address: Address liest bei „a@x, b@y“ nur die erste
    # Adresse und ließe die zweite durch. Die Delivery Method verlangt aber
    # genau einen Absender, jede Mail der Vorlage scheiterte dann.
    addresses = begin
      Mail::AddressList.new(from_address.strip).addresses.map { |entry| entry.address.to_s }
    rescue Mail::Field::ParseError
      []
    end
    return if addresses.size == 1 && addresses.first.casecmp?(allowed)

    # :base statt :from_address: Ohne Attribut-Übersetzung stünde sonst
    # „From address muss …“ in der Meldung, die die Admin-Maske anzeigt.
    errors.add(:base, "Absender muss leer bleiben oder #{allowed} lauten. " \
                      'Einen anderen Absender kann der Mailversand nicht verschicken.')
  end
end
