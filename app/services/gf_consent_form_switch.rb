# Zustimmung der Person vom Link auf das Formular umstellen (#1087, Festlegung
# 31.12.2026): Die Adresse ist tot, oder bei getrennt lebenden Sorgeberechtigten
# hat eine Person keine. Der antragstellende Verein (oder der Admin) stellt um;
# Adresse und Links gelten nicht mehr, danach geht es wie beim Formular weiter
# (GfConsentForm). Hat die erste sorgeberechtigte Person schon über den Link
# zugestimmt und fehlt nur die zweite, unterschreiben beide auf dem Formular.
class GfConsentFormSwitch
  REFUSAL = 'Diese Zustimmung lässt sich nicht (mehr) auf das Formular umstellen. Bitte die Seite neu laden.'.freeze
  CLEARED = { status: 'pending', email: nil, token_digest: nil, last_sent_at: nil, last_sent_to: nil,
              email_changed_at: nil, email_changed_by: nil, via: nil, decided_at: nil, decided_by: nil, reason: nil,
              signer_name: nil, second_signer_name: nil, custody: nil, document_status: nil,
              document_reject_reason: nil }.freeze

  def self.possible?(consent, request)
    return false unless consent.party == 'person' && request.open? && !consent.document_pending?
    return consent.email.present? if consent.status == 'pending'

    consent.status == 'given' && consent.via == 'link' &&
      request.consents.any? { |c| c.party == 'second_guardian' && c.status == 'pending' }
  end

  def initialize(consent)
    @consent = consent
    @request = consent.gf_license_request
  end

  # Absagetext oder nil. Sperrfolge wie bei Entscheidung und Upload.
  def call
    ActiveRecord::Base.transaction do
      @request.player.lock!
      @request.lock!
      @consent.lock!
      @request.consents.reset
      next REFUSAL unless self.class.possible?(@consent, @request)

      @request.consents.where(party: 'second_guardian').destroy_all
      @consent.update!(CLEARED)
      @request.refresh_status!
      nil
    end
  end
end
