# Eine Zustimmung zu einem Zweitlizenz- oder Tauschantrag (#1063): Person (bei
# Minderjährigen die Erziehungsberechtigten, per Link), Stammverein, anderer
# Verein, SBK eines zweiten Spielbetriebs. Der antragstellende Verein stimmt mit
# dem Antrag zu und bekommt keinen Eintrag; ist derselbe Verein in mehreren
# Rollen, gibt es nur einen.
class GfLicenseConsent < ApplicationRecord
  PARTIES = %w[person home_club other_club game_operation].freeze
  # Zustimmungen, die ein Verein selbst im SM abgibt.
  CLUB_PARTIES = %w[home_club other_club].freeze
  STATUSES = %w[pending given refused].freeze
  PARTY_LABELS = {
    'person' => 'Person', 'home_club' => 'Stammverein', 'other_club' => 'Verein der anderen Lizenz',
    'game_operation' => 'SBK des anderen Spielbetriebs'
  }.freeze
  STATUS_LABELS = { 'pending' => 'ausstehend', 'given' => 'zugestimmt', 'refused' => 'abgelehnt',
                    'void' => 'entfällt' }.freeze

  belongs_to :gf_license_request
  has_one_attached :document

  validates :party, inclusion: { in: PARTIES }
  validates :status, inclusion: { in: STATUSES }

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
  def as_summary_json(with_recipients: false)
    json = { id:, party:, label:, club_id:, game_operation_id:, status:, effective_status:,
             status_label: STATUS_LABELS[effective_status], via:, decided_at: decided_at&.iso8601,
             reason:, email_present: email.present?, document: document.attached?,
             last_sent_at: last_sent_at&.iso8601 }
    with_recipients ? json.merge(recipient_json) : json
  end

  # Für Admin und SBK: Empfänger und, bei der Person, wer die Adresse geändert
  # hat und ob sie zu einem Konto eines beteiligten Vereins gehört
  # (GfClubAddresses, Festlegung 23.12.2026).
  def recipient_json
    json = { last_sent_to:, email_changed_at: email_changed_at&.iso8601 }
    return json unless party == 'person'

    changer = email_changed_by && User.find_by(id: email_changed_by)
    json.merge(email_changed_by_name: changer && [changer.first_name, changer.last_name].compact_blank.join(' '),
               # Nur für offene Anträge: Die Prüfung liest Konten und Rechte.
               club_account_address: email.present? && gf_license_request.open? &&
                 GfClubAddresses.new(gf_license_request.involved_club_ids).account?(email))
  end
end
