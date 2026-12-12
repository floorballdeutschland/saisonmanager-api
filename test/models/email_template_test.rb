require 'test_helper'

class EmailTemplateTest < ActiveSupport::TestCase
  test 'resolve findet die Vorlage für Mailer/Action/Sprache' do
    template = EmailTemplate.create!(
      mailer_class: 'UserMailer', action_name: 'reset_password', locale: 'de',
      subject: 'Betreff DE'
    )

    assert_equal template, EmailTemplate.resolve('UserMailer', 'reset_password', 'de')
  end

  test 'resolve fällt auf die Default-Sprache zurück' do
    de = EmailTemplate.create!(
      mailer_class: 'UserMailer', action_name: 'reset_password', locale: 'de',
      subject: 'Betreff DE'
    )

    assert_equal de, EmailTemplate.resolve('UserMailer', 'reset_password', 'en')
  end

  test 'resolve liefert nil ohne passenden Datensatz' do
    assert_nil EmailTemplate.resolve('UserMailer', 'reset_password', 'de')
  end

  test 'action_name ist eindeutig pro mailer_class und locale' do
    EmailTemplate.create!(mailer_class: 'UserMailer', action_name: 'reset_password', locale: 'de')

    duplicate = EmailTemplate.new(mailer_class: 'UserMailer', action_name: 'reset_password', locale: 'de')

    assert_not duplicate.valid?
    assert_predicate duplicate.errors[:action_name], :present?
  end

  test 'derselbe Mailer/Action ist je Sprache erlaubt' do
    EmailTemplate.create!(mailer_class: 'UserMailer', action_name: 'reset_password', locale: 'de')
    en = EmailTemplate.new(mailer_class: 'UserMailer', action_name: 'reset_password', locale: 'en')

    assert en.valid?
  end

  # Über Microsoft Graph (api#771) darf der Saisonmanager nur als
  # system@saisonmanager.de senden.
  test 'Absender: leer oder system@saisonmanager.de, auch mit Anzeigename' do
    ['', nil, 'system@saisonmanager.de', 'System@Saisonmanager.DE',
     'Saisonmanager <system@saisonmanager.de>', ' system@saisonmanager.de '].each do |from|
      template = EmailTemplate.new(mailer_class: 'UserMailer', action_name: 'reset_password', locale: 'de',
                                   from_address: from)
      assert template.valid?, "#{from.inspect} sollte gültig sein: #{template.errors.full_messages}"
    end
  end

  test 'Absender: jede andere Adresse wird mit verständlicher Meldung abgelehnt' do
    ['webmaster@floorball.de', 'Saisonmanager <noreply@saisonmanager.de>', 'kein absender <'].each do |from|
      template = EmailTemplate.new(mailer_class: 'UserMailer', action_name: 'reset_password', locale: 'de',
                                   from_address: from)
      assert_not template.valid?, "#{from.inspect} sollte ungültig sein"
      assert_includes template.errors.full_messages.join, 'Absender muss leer bleiben oder system@saisonmanager.de lauten'
    end
  end

  # Mail::Address läse hier nur die erste Adresse. Die Delivery Method verlangt
  # aber genau einen Absender, jede Mail der Vorlage scheiterte.
  test 'Absender: mehrere Adressen werden abgelehnt, auch wenn die erste stimmt' do
    ['system@saisonmanager.de, andere@example.org', 'system@saisonmanager.de, system@saisonmanager.de'].each do |from|
      template = EmailTemplate.new(mailer_class: 'UserMailer', action_name: 'reset_password', locale: 'de',
                                   from_address: from)
      assert_not template.valid?, "#{from.inspect} sollte ungültig sein"
    end
  end

  test 'Absender: Vorlage, Mailer und Graph meinen dieselbe Adresse' do
    assert_equal GraphMail::Transport::SYSTEM_SENDER, EmailTemplate.allowed_from_address
    assert_equal GraphMail::Transport::SYSTEM_SENDER, ApplicationMailer.default[:from]
  end
end
