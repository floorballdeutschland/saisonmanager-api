# Löschfrist für den Nachweis der Zustimmung (#1087, Festlegung 30.12.2026):
# Formular, Namen und Sorgerechts-Angabe sowie die Adresse der/des weiteren
# Sorgeberechtigten. War die Person beim Zustimmen minderjährig, am 31.07. der
# Saison, in der sie 18 wird, aber nie vor dem Ende der Saison des
# Antrags, sonst am 31.07. der Saison des Antrags. Auch der freiwillige Grund
# einer Ablehnung durch die Person. Nur beendete Anträge. Datum, Weg und Entscheider der Zustimmung bleiben.
class GfConsentPurge
  def self.due_on(consent)
    request = consent.gf_license_request
    signed = (consent.decided_at || request.decided_at || consent.updated_at).in_time_zone(Setting.berlin_zone).to_date
    adult_on = request.player&.birthdate&.to_date&.advance(years: 18)
    start = Setting.season_start_year(request.season_id)
    season_end = start ? Date.new(start + 1, 7, 31) : season_end_after(signed)
    return season_end unless adult_on && adult_on > signed

    [season_end_after(adult_on), season_end].max
  end

  # 31.07. der Saison, in der der Tag liegt (01.08. bis 31.07.).
  def self.season_end_after(date)
    Date.new(date.month <= 7 ? date.year : date.year + 1, 7, 31)
  end

  def initialize(today: Setting.berlin_today)
    @today = today
  end

  # Fällige Zustimmungen: Der Stichtag selbst gehört noch zur Frist.
  def due
    candidates.select { |c| !c.gf_license_request.open? && self.class.due_on(c) < @today }
  end

  def purge!(consent)
    attrs = { signer_name: nil, second_signer_name: nil, custody: nil, document_reject_reason: nil, reason: nil }
    attrs.merge!(email: nil, last_sent_to: nil) if consent.party == 'second_guardian'
    consent.update_columns(attrs)
    consent.document.purge if consent.document.attached?
  end

  private

  def candidates
    with_file = ActiveStorage::Attachment.where(record_type: 'GfLicenseConsent', name: 'document').select(:record_id)
    scope = GfLicenseConsent.where(id: with_file)
    %i[signer_name second_signer_name custody document_reject_reason].each do |column|
      scope = scope.or(GfLicenseConsent.where.not(column => nil))
    end
    scope = scope.or(GfLicenseConsent.where(party: 'second_guardian').where.not(email: nil))
    scope = scope.or(GfLicenseConsent.where(party: GfLicenseConsent::PERSON_PARTIES).where.not(reason: nil))
    scope.includes(gf_license_request: :player)
  end
end
