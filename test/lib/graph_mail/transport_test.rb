require 'test_helper'

class GraphMailTransportTest < ActiveSupport::TestCase
  GRAPH_ENV = {
    'MAIL_TRANSPORT' => 'graph',
    'GRAPH_TENANT_ID' => 'tenant',
    'GRAPH_CLIENT_ID' => 'client',
    'GRAPH_CLIENT_SECRET' => 'geheimwert',
    'GRAPH_SENDER' => 'system@saisonmanager.de',
    'GRAPH_SECRET_EXPIRES_ON' => '2028-12-01'
  }.freeze

  test 'ohne MAIL_TRANSPORT bleibt es bei SMTP' do
    assert_equal :smtp, GraphMail::Transport.delivery_method({})
    assert_equal :smtp, GraphMail::Transport.delivery_method('MAIL_TRANSPORT' => ' ')
    assert_equal :smtp, GraphMail::Transport.delivery_method('MAIL_TRANSPORT' => 'smtp')
  end

  test 'MAIL_TRANSPORT=graph mit vollständigen Werten wählt Graph' do
    assert_equal :graph, GraphMail::Transport.delivery_method(GRAPH_ENV)
    assert_equal :graph, GraphMail::Transport.delivery_method(GRAPH_ENV.merge('MAIL_TRANSPORT' => 'Graph'))
  end

  # Staging darf nie echt versenden, auch nicht mit echten Zugangsdaten.
  test 'Mailpit hat immer Vorrang' do
    assert_equal :smtp, GraphMail::Transport.delivery_method(GRAPH_ENV.merge('SMTP_ADDRESS' => 'mailpit'))
    assert_equal :smtp, GraphMail::Transport.delivery_method('SMTP_ADDRESS' => 'mailpit', 'MAIL_TRANSPORT' => 'unsinn')
  end

  test 'ein unbekannter Wert verhindert den Start' do
    error = assert_raises(GraphMail::ConfigurationError) do
      GraphMail::Transport.delivery_method('MAIL_TRANSPORT' => 'grapf')
    end
    assert_match 'grapf', error.message
  end

  test 'jeder fehlende Graph-Wert verhindert den Start' do
    GraphMail::Transport::REQUIRED_ENV.each do |key|
      error = assert_raises(GraphMail::ConfigurationError, key) do
        GraphMail::Transport.delivery_method(GRAPH_ENV.merge(key => ''))
      end
      assert_match key, error.message
    end
  end

  # Mailer und Vorlagen senden als system@. Ein anderer GRAPH_SENDER ließe die
  # API starten, und danach scheiterte jede Mail an der Absenderprüfung.
  test 'ein anderer GRAPH_SENDER verhindert den Start' do
    error = assert_raises(GraphMail::ConfigurationError) do
      GraphMail::Transport.delivery_method(GRAPH_ENV.merge('GRAPH_SENDER' => 'noreply@saisonmanager.de'))
    end
    assert_match 'system@saisonmanager.de', error.message
    assert_equal :graph, GraphMail::Transport.delivery_method(GRAPH_ENV.merge('GRAPH_SENDER' => ' System@Saisonmanager.de '))
  end

  test 'ein ungültiger Absender verhindert den Start, das Secret steht in keiner Meldung' do
    error = assert_raises(GraphMail::ConfigurationError) do
      GraphMail::Transport.delivery_method(GRAPH_ENV.merge('GRAPH_SENDER' => 'system'))
    end
    assert_no_match 'geheimwert', error.message
  end

  # Ein fehlendes oder falsches Ablaufdatum darf nicht die ganze API vom Netz
  # nehmen. Es bleibt bei einer Warnung im Log, Systemzustand und Hinweismail
  # übernimmt SystemHealth::SecretCheck.
  test 'fehlendes oder ungültiges Ablaufdatum startet trotzdem, mit Warnung' do
    [nil, '', '01.12.2028', '2028-02-30'].each do |value|
      env = GRAPH_ENV.merge('GRAPH_SECRET_EXPIRES_ON' => value)
      method = nil
      _out, err = capture_io { method = GraphMail::Transport.delivery_method(env) }

      assert_equal :graph, method, value.inspect
      assert_match 'GRAPH_SECRET_EXPIRES_ON', err
    end
  end

  test 'mit gültigem Ablaufdatum keine Warnung' do
    _out, err = capture_io { GraphMail::Transport.delivery_method(GRAPH_ENV) }

    assert_empty err
  end

  test 'Einstellungen und Ablaufdatum aus ENV' do
    settings = GraphMail::Transport.settings(GRAPH_ENV.merge('GRAPH_SENDER' => ' system@saisonmanager.de '))

    assert_equal 'system@saisonmanager.de', settings[:sender]
    assert_equal 'tenant', settings[:tenant_id]
    assert_equal Date.new(2028, 12, 1), GraphMail::Transport.secret_expires_on(GRAPH_ENV)
    assert_nil GraphMail::Transport.secret_expires_on({})
  end

  test 'die Delivery Method ist bei ActionMailer registriert' do
    assert_equal GraphMail::Delivery, ActionMailer::Base.delivery_methods[:graph]
  end
end
