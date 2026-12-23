require 'test_helper'

# Antragszeitpunkt einer Lizenz (api#1062): Korrekturen behalten den
# ursprünglichen Antrag; es zählt die erste Beantragung, nur die Reaktivierung
# nach Transfer setzt einen neuen Antrag.
class LicenseApplicationTimeTest < ActiveSupport::TestCase
  def entry(status, at, **flags)
    { 'license_status_id' => status, 'created_at' => at }.merge(flags.transform_keys(&:to_s))
  end

  def license(*history, **extra)
    { 'id' => SecureRandom.uuid, 'history' => history }.merge(extra.transform_keys(&:to_s))
  end

  A = '2027-01-10T10:00:00Z'.freeze
  B = '2027-03-05T10:00:00Z'.freeze

  test 'neuer Antrag: dessen Zeitpunkt' do
    lic = license(entry(License::REQUESTED, A), entry(License::APPROVED, B))
    assert_equal Time.zone.parse(A), License.application_time(lic)
  end

  test 'Zurücksetzen und Widerruf einer Ablehnung behalten den ursprünglichen Antrag' do
    lic = license(entry(License::REQUESTED, A), entry(License::DENIED, '2027-02-01T10:00:00Z'),
                  entry(License::REQUESTED, B, revoked_rejection: true))
    assert_equal Time.zone.parse(A), License.application_time(lic)
  end

  # Festlegung 23.12.2026: Für alle Fristen zählt die erste Beantragung.
  test 'erneut beantragt behält die erste Beantragung, die Reaktivierung nach Transfer setzt einen neuen Antrag' do
    erneut = license(entry(License::REQUESTED, A), entry(License::WITHDRAWN, '2027-02-01T10:00:00Z'),
                     entry(License::REQUESTED, B, revoked_rejection: true, reapplied: true))
    assert_equal Time.zone.parse(A), License.application_time(erneut)

    nur_erneut = license(entry(License::APPROVED, A), entry(License::DELETED, '2027-02-01T10:00:00Z'),
                         entry(License::REQUESTED, B, revoked_rejection: true, reapplied: true))
    assert_equal Time.zone.parse(B), License.application_time(nur_erneut), 'Admin-Anlage ohne Antrag: erneuter Antrag zählt'

    reaktiviert = license(entry(License::REQUESTED, A), entry(License::APPROVED, '2027-01-11T10:00:00Z'),
                          entry(License::REQUESTED, B, reactivation: true))
    assert_equal Time.zone.parse(B), License.application_time(reaktiviert)
  end

  test 'vom Admin direkt angelegt: Zeitpunkt der Anlage' do
    lic = license(entry(License::APPROVED, A))
    assert_equal Time.zone.parse(A), License.application_time(lic)
  end

  test 'Kopie aus einer Fortführung übernimmt den Antrag der Quelllizenz' do
    quelle = license(entry(License::REQUESTED, A), entry(License::APPROVED, '2027-01-12T10:00:00Z'))
    kopie = license(entry(License::APPROVED, B), copied_from_license_id: quelle['id'])
    assert_equal Time.zone.parse(A), License.application_time(kopie, licenses: [quelle, kopie])
    # Ohne die Lizenzen des Profils: Anlage der Kopie.
    assert_equal Time.zone.parse(B), License.application_time(kopie)
  end

  test 'Kreisverweis endet nicht in einer Schleife' do
    a = license(entry(License::REQUESTED, A))
    b = license(entry(License::REQUESTED, B), copied_from_license_id: a['id'])
    a['copied_from_license_id'] = b['id']
    assert_not_nil License.application_time(a, licenses: [a, b])
  end

  test 'ohne lesbaren Verlauf nil' do
    assert_nil License.application_time(license)
    assert_nil License.application_time(nil)
  end

  test 'der Schlüssel ist Bestandsdaten und bleibt fest' do
    assert_equal 'reapplied', License::REAPPLIED_KEY
    assert_equal 'copied_from_license_id', License::COPIED_FROM_KEY
  end
end
