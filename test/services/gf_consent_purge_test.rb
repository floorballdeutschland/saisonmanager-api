require 'test_helper'

# Löschfrist für Formular und Namen der Zustimmung (#1087).
class GfConsentPurgeTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
    @start = Setting.season_start_year(18)
  end

  def consent(birthdate:, status: 'approved', decided_at: Time.zone.local(@start, 11, 3), party: 'person', **attrs)
    request = GfLicenseRequest.create!(kind: 'second_license', player: create(:player, birthdate:), season_id: 18,
                                       requested_role: 'zweitlizenz', status:, decided_at:)
    c = request.consents.create!(party:, status: 'given', via: 'upload', decided_at:, decided_by: 7,
                                 reason: 'privat', signer_name: 'Kim Muster', second_signer_name: 'Alex Beispiel', custody: 'joint_apart',
                                 **attrs)
    c.document.attach(io: StringIO.new('%PDF-1.4'), filename: 'z.pdf', content_type: 'application/pdf')
    c
  end

  def due_on(birthdate)
    GfConsentPurge.due_on(consent(birthdate:))
  end

  test 'Stichtag: Saison des 18. Geburtstags bzw. des Antrags' do
    assert_equal Date.new(@start + 1, 7, 31), due_on(Date.new(@start - 30, 1, 1)), 'volljährig: Saison des Antrags'
    assert_equal Date.new(@start + 2, 7, 31), due_on(Date.new(@start + 2 - 18, 7, 31)), '18 am letzten Saisontag'
    assert_equal Date.new(@start + 3, 7, 31), due_on(Date.new(@start + 2 - 18, 8, 1)), '18 am ersten Tag der neuen Saison'
    assert_equal Date.new(@start + 1, 7, 31), due_on(Date.new(@start - 18, 11, 3)), 'am Tag der Zustimmung 18'
    assert_equal Date.new(@start + 1, 7, 31), due_on(nil), 'ohne Geburtsdatum wie volljährig'
  end

  test 'Stichtag: nie vor dem Ende der Saison des Antrags' do
    # Antrag und 18. Geburtstag im Juli vor Beginn der Antragssaison.
    early = consent(birthdate: Date.new(@start - 18, 7, 20), decided_at: Time.zone.local(@start, 7, 5))
    assert_equal Date.new(@start + 1, 7, 31), GfConsentPurge.due_on(early)
  end

  test 'Rake: ein Fehler hält die übrigen nicht auf und endet mit Fehlercode' do
    require 'rake'
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    broken = consent(birthdate: Date.new(@start - 30, 1, 1))
    fine = consent(birthdate: Date.new(@start - 30, 1, 1))
    original = GfConsentPurge.instance_method(:purge!)
    GfConsentPurge.define_method(:purge!) do |c|
      raise IOError, 'Speicher' if c.id == broken.id

      original.bind_call(self, c)
    end
    ENV['APPLY'] = '1'
    travel_to(Time.zone.local(@start + 1, 8, 2, 12)) do
      Rake::Task['gf:purge_consent_documents'].reenable
      capture_io { assert_raises(SystemExit) { Rake::Task['gf:purge_consent_documents'].invoke } }
    end
    assert broken.reload.signer_name
    assert_nil fine.reload.signer_name
  ensure
    ENV.delete('APPLY')
    GfConsentPurge.define_method(:purge!, original) if original
  end

  test 'löscht erst nach dem Stichtag, nie an offenen Anträgen; Datum, Weg und Entscheider bleiben' do
    adult = consent(birthdate: Date.new(@start - 30, 1, 1))
    second = consent(birthdate: Date.new(@start - 30, 1, 1), party: 'second_guardian', email: 'alex@example.org')
    minor = consent(birthdate: Date.new(@start - 15, 1, 1))
    consent(birthdate: Date.new(@start - 30, 1, 1), status: 'pending_consents')
    assert_empty GfConsentPurge.new(today: Date.new(@start + 1, 7, 31)).due

    purge = GfConsentPurge.new(today: Date.new(@start + 1, 8, 1))
    assert_equal [adult.id, second.id].sort, purge.due.map(&:id).sort
    purge.due.each { |c| purge.purge!(c) }
    [adult, second].each do |c|
      c = GfLicenseConsent.find(c.id)
      assert_equal [nil] * 5, c.values_at(:signer_name, :second_signer_name, :custody, :email, :reason)
      assert_not c.document.attached?
      assert_equal ['given', 'upload', 7], c.values_at(:status, :via, :decided_by)
      assert c.decided_at
    end
    assert_empty purge.due
    assert GfLicenseConsent.find(minor.id).document.attached?
  end

  test 'Rake: Probelauf löscht nichts, APPLY=1 schon' do
    require 'rake'
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    c = consent(birthdate: Date.new(@start - 30, 1, 1))
    run = lambda do |apply|
      ENV['APPLY'] = apply
      Rake::Task['gf:purge_consent_documents'].reenable
      capture_io { Rake::Task['gf:purge_consent_documents'].invoke }.first
    ensure
      ENV.delete('APPLY')
    end
    travel_to(Time.zone.local(@start + 1, 8, 2, 12)) do
      out = run.call(nil)
      assert_match(/Probelauf.*1 fällig, davon 1 mit Formular/, out)
      assert_no_match(/Muster/, out)
      assert c.reload.signer_name
      run.call('1')
      assert_nil c.reload.signer_name
    end
  end
end
