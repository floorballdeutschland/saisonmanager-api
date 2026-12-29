require 'test_helper'
require Rails.root.join('lib/staging/pseudonymizer').to_s

class StagingPseudonymizerTest < ActiveSupport::TestCase
  setup do
    @p = Staging::Pseudonymizer.new(salt: 'test-salt')
  end

  test 'derselbe Nachname ergibt ueberall denselben Ersatz, ein anderer Salt einen anderen' do
    fake = @p.last_name('Müller')

    assert_not_equal 'Müller', fake
    assert_equal fake, @p.last_name(' müller ')
    assert_not_equal fake, Staging::Pseudonymizer.new(salt: 'anders').last_name('Müller')
  end

  test 'Doppelnamen werden je Teil ersetzt' do
    fake = @p.last_name('Müller-Schmidt')

    assert_equal "#{@p.last_name('Müller')}-#{@p.last_name('Schmidt')}", fake
  end

  test 'Geburtsdatum behaelt das Jahr und ist je Person fest' do
    a = @p.birthdate('2010-05-17', 'Anna', 'Müller')

    assert_equal 2010, a.year
    assert_equal a, @p.birthdate(Date.new(2010, 5, 17), 'anna', 'MÜLLER')
    assert_equal 2010, @p.birthdate('17.05.2010', 'x').year
    assert_nil @p.birthdate(nil, 'Anna')
  end

  test 'Geburtsdaten verteilen sich ueber das Jahr' do
    dates = (1..200).map { |i| @p.birthdate('2010-01-01', "Person#{i}", 'X') }

    assert_operator dates.uniq.size, :>, 150
  end

  test 'Mailadresse aus Vorname, Ersatzname und Kuerzel der echten Adresse' do
    fake = @p.last_name('Müller')
    mail = @p.person_email('Anna.Mueller@web.de', 'Änne', fake)

    assert_match(/\Aaenne\.#{fake.downcase.gsub(/[^a-z]/, '')}\.[0-9a-f]{6}@staging\.saisonmanager\.de\z/, mail)
    assert_equal mail, @p.person_email('anna.mueller@web.de', 'Änne', fake)
    assert_not_equal mail, @p.person_email('andere@web.de', 'Änne', fake)
    assert_nil @p.person_email(nil, 'Anna', fake)
  end

  test 'unlesbares Datum wird zu nil statt echt zu bleiben' do
    assert_nil @p.birthdate('15.03.90x', 'Anna')
    assert_nil @p.birthdate('irgendwann', 'Anna')
  end

  test 'Ansprechpartner: alles nach dem Vornamen ersetzt, auch ein einzelnes Wort' do
    assert_equal "Hans #{@p.last_name('Müller')} #{@p.last_name('(Kassenwart)')}", @p.full_name('Hans Müller (Kassenwart)')
    assert_equal @p.last_name('Müller'), @p.full_name('Müller')
  end

  test 'Namensfelder im Spielbericht' do
    m = @p.last_name('Müller')
    s = @p.last_name('Schmidt')

    assert_equal "12345 #{m}, Max", @p.name_string('12345 Müller, Max')
    assert_equal "#{m}, Max", @p.name_string('Müller, Max')
    assert_equal "Max #{m} / Erika #{s}", @p.name_string('Max Müller / Erika Schmidt')
    assert_equal "#{m}, Max / #{s}, Erika", @p.name_string('Müller, Max / Schmidt, Erika')
    assert_equal "Max #{m}, Erika #{s}", @p.name_string('Max Müller, Erika Schmidt')
    assert_equal '', @p.name_string('')
  end
end
