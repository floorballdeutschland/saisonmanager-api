# Eine Zustimmung zu einem Zweitlizenz- oder Tauschantrag (#1063): Person (bei
# Minderjährigen die Sorgeberechtigten, per Link oder Formular; leben sie
# getrennt, beide), Stammverein, anderer Verein, SBK eines zweiten Spielbetriebs. Der antragstellende Verein stimmt mit
# dem Antrag zu und bekommt keinen Eintrag; ist derselbe Verein in mehreren
# Rollen, gibt es nur einen.
class GfLicenseConsent < ApplicationRecord
  PARTIES = %w[person second_guardian home_club other_club game_operation].freeze
  # Per Link an eine Person statt im SM: die Person selbst bzw. eine
  # sorgeberechtigte Person und, bei getrennt Lebenden, die zweite (#1087).
  PERSON_PARTIES = %w[person second_guardian].freeze
  # Zustimmungen, die ein Verein selbst im SM abgibt.
  CLUB_PARTIES = %w[home_club other_club].freeze
  STATUSES = %w[pending given refused].freeze
  # Formular (Notweg, GfConsentForm): liegt zur Bestätigung vor, zurückgewiesen,
  # bestätigt.
  DOCUMENT_STATUSES = %w[pending rejected accepted].freeze
  PARTY_LABELS = {
    'person' => 'Person', 'second_guardian' => 'Weitere sorgeberechtigte Person', 'home_club' => 'Stammverein', 'other_club' => 'Verein der anderen Lizenz',
    'game_operation' => 'SBK des anderen Spielbetriebs'
  }.freeze
  STATUS_LABELS = { 'pending' => 'ausstehend', 'given' => 'zugestimmt', 'refused' => 'abgelehnt',
                    'void' => 'entfällt' }.freeze

  belongs_to :gf_license_request
  has_one_attached :document

  validates :party, inclusion: { in: PARTIES }
  validates :status, inclusion: { in: STATUSES }
  validates :document_status, inclusion: { in: DOCUMENT_STATUSES }, allow_nil: true

  attr_reader :token

  def self.digest(token)
    Digest::SHA256.hexdigest(token.to_s)
  end

  def self.find_by_token(token)
    return nil unless token.is_a?(String) && token.present?

    find_by(token_digest: digest(token))
  end

  # Neues Token für den Link an die Person; der Klartext steht nur in der Mail.
  def issue_token!
    @token = SecureRandom.urlsafe_base64(32)
    update!(token_digest: self.class.digest(@token))
    @token
  end

  def person?
    PERSON_PARTIES.include?(party)
  end

  def document_pending?
    document_status == 'pending'
  end

  # Der Link ging an die Sorgeberechtigten, inzwischen ist die Person
  # volljährig: Sie entscheidet selbst, der Link gilt nicht mehr (#1087).
  def outgrown_guardian_link?
    birthdate = gf_license_request.player&.birthdate
    return false unless party == 'person' && birthdate && last_sent_at

    birthdate <= Date.current.advance(years: -18) && birthdate > last_sent_at.to_date.advance(years: -18)
  end

  def club
    Club.find_by(id: club_id)
  end

  def game_operation
    GameOperation.find_by(id: game_operation_id)
  end

  # Beim Tausch entscheiden die SBKs beider Spielbetriebe, einen „anderen“
  # gibt es dort nicht (Fund 25, Staging-Test 28.12.2026).
  def label
    name = case party
           when 'home_club', 'other_club' then club&.name
           when 'game_operation' then game_operation&.name
           end
    party_label = party == 'game_operation' && gf_license_request&.swap? ? 'SBK des Spielbetriebs' : PARTY_LABELS[party]
    [party_label, name].compact.join(': ')
  end

  # Ohne Hinweis auf die Sorgerechtslage: für Lizenz, Profil und Mails, die mehr
  # Leute sehen als die am Antrag Beteiligten (#1087).
  def neutral_label
    person? ? PARTY_LABELS['person'] : label
  end

  # Eine offene Zustimmung eines beendeten Antrags entfällt (Fund 14).
  def effective_status
    status == 'pending' && gf_license_request && !gf_license_request.open? ? 'void' : status
  end

  def decide!(given, by: nil, via: 'sm', reason: nil)
    update!(status: given ? 'given' : 'refused', decided_at: Time.current, decided_by: by, via:,
            reason: reason.presence, token_digest: nil)
  end

  # Versand der Anfrage vermerken (#1063, „Erneut senden“).
  def mark_sent!(to)
    update_columns(last_sent_at: Time.current, last_sent_to: Array(to).compact_blank.join(', ').presence)
  end

  # `with_recipients`: Empfängeradressen nur für Admin und SBK („Erneut
  # senden“), nicht für Vereine (Review 23.12.2026).
  # `with_signers`: Namen der Sorgeberechtigten nur in den Antragslisten; dort
  # sieht den Antrag, wer beteiligt ist. An der Lizenz (GfRoleAssignment) weder
  # Namen noch Grund der Person noch ein Hinweis auf getrennte Eltern.
  # `with_custody`: Sorgerechts-Angabe nur für den Kreis, der das Formular sieht.
  # Für alle anderen auch kein Hinweis auf eine zweite sorgeberechtigte Person;
  # die Einträge fasst GfLicenseRequest#neutral_consents zusammen.
  def as_summary_json(with_recipients: false, with_signers: false, with_custody: false)
    json = { id:, party: (with_custody || !person? ? party : 'person'),
             label: with_custody ? label : neutral_label, club_id:, game_operation_id:, status:, effective_status:,
             status_label: STATUS_LABELS[effective_status], via:, decided_at: decided_at&.iso8601,
             reason: (reason if with_signers || !person?), email_present: email.present?, document: document.attached?,
             last_sent_at: last_sent_at&.iso8601, document_status: }
    json.merge!(signer_json(with_custody)) if with_signers
    with_recipients ? json.merge(recipient_json) : json
  end

  # Wer unterschrieben hat (#1087). `document_uploaded_at` nennt zugleich die
  # Fassung des Formulars, auf die sich eine Bestätigung bezieht.
  def signer_json(with_custody)
    json = { signer_name: (signer_name if with_custody || party != 'second_guardian'),
             second_signer_name: (second_signer_name if with_custody), signed_by_guardian: custody.present? || party == 'second_guardian',
             document_uploaded_at: document_version,
             # Welche SBK das hochgeladene Formular bestätigt (Staging-Test 01.01.2027).
             form_reviewer: (GfConsentForm.authority(gf_license_request)&.name if document_pending?) }
    with_custody ? json.merge(custody:) : json
  end

  def document_version
    document_uploaded_at&.iso8601(6)
  end

  # Für Admin und SBK: Empfänger und, bei der Person, wer die Adresse geändert
  # hat und ob sie zu einem Konto eines beteiligten Vereins gehört
  # (GfClubAddresses, Festlegung 23.12.2026).
  def recipient_json
    json = { last_sent_to:, email_changed_at: email_changed_at&.iso8601 }
    return json unless person?

    changer = email_changed_by && User.find_by(id: email_changed_by)
    json.merge(email_changed_by_name: changer && [changer.first_name, changer.last_name].compact_blank.join(' '),
               # Nur für offene Anträge: Die Prüfung liest Konten und Rechte.
               club_account_address: email.present? && gf_license_request.open? &&
                 GfClubAddresses.new(gf_license_request.involved_club_ids).account?(email),
               player_address: player_address?)
  end

  # Bei Minderjährigen sollen die Sorgeberechtigten entscheiden: Die Adresse ist
  # aber die im Profil der Person. Kein Hindernis (geteilte Postfächer), nur ein
  # Hinweis für SBK und Admin (Festlegung 31.12.2026).
  def player_address?
    player = gf_license_request.player
    return false unless gf_license_request.open? && email.present? && player&.birthdate
    return false unless player.birthdate > Date.current.advance(years: -18)

    GfClubAddresses.normalize(email) == GfClubAddresses.normalize(player.email)
  end
end
