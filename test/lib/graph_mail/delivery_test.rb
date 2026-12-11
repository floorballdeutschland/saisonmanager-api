require 'test_helper'
require_relative 'graph_mail_test_support'

class GraphMailDeliveryTest < ActiveSupport::TestCase
  include GraphMailTestSupport

  test 'eine Mail geht als base64-kodiertes MIME mit Token an sendMail' do
    stub_token
    stub_request(:post, SEND_URL).to_return(status: 202)
    instance, pauses = delivery

    instance.deliver!(sample_mail(attachment: true))

    assert_requested(:post, SEND_URL, times: 1) do |request|
      request.headers['Authorization'] == 'Bearer token-1' &&
        request.headers['Content-Type'] == 'text/plain'
    end
    assert_empty pauses
  end

  test 'MIME enthält Anhang, Umlaute, X-Mailer-Kopfzeilen und Message-ID' do
    stub_token
    captured = nil
    stub_request(:post, SEND_URL).to_return do |request|
      captured = sent_mime(request)
      { status: 202 }
    end
    mail = sample_mail(attachment: true)

    delivery.first.deliver!(mail)

    assert_equal ['ansetzung.ics'], captured.attachments.map(&:filename)
    assert_equal 'Ansetzung – Füchse', captured.subject
    assert_equal 'assignment_notification', captured['X-Mailer-Action'].value
    assert_equal mail.message_id, captured.message_id
    assert_includes captured.text_part.decoded, 'äöüß'
  end

  # Das Mail-Gem lässt Bcc beim Kodieren weg. Graph liest die Empfänger aus
  # dem MIME, ohne den Header bekäme die SBK ihre Blindkopie nicht.
  test 'Bcc steht im MIME und die Mail bleibt danach unverändert' do
    stub_token
    captured = nil
    stub_request(:post, SEND_URL).to_return do |request|
      captured = sent_mime(request)
      { status: 202 }
    end
    mail = sample_mail(bcc: 'sbk@example.org')

    delivery.first.deliver!(mail)

    assert_equal ['sbk@example.org'], captured.bcc
    assert_not_includes mail.encoded, 'sbk@example.org', 'Bcc-Header ist nach dem Versand nicht zurückgesetzt'
    assert_equal ['sbk@example.org'], mail.bcc
  end

  test 'ein anderer Absender wird ohne Anfrage abgelehnt' do
    stub_token
    send = stub_request(:post, SEND_URL).to_return(status: 202)

    error = assert_raises(GraphMail::PermanentError) do
      delivery.first.deliver!(sample_mail(from: 'webmaster@floorball.de'))
    end

    assert_match 'webmaster@floorball.de', error.message
    assert_match 'RefereeMailer#assignment_notification', error.message
    assert_not_requested send
  end

  test 'Absender mit Anzeigename und anderer Schreibweise gilt als system@' do
    stub_token
    send = stub_request(:post, SEND_URL).to_return(status: 202)

    delivery.first.deliver!(sample_mail(from: 'Saisonmanager <System@Saisonmanager.de>'))

    assert_requested send
  end

  test '429 mit Retry-After wird nach begrenzter Pause wiederholt' do
    stub_token
    send = stub_request(:post, SEND_URL)
           .to_return({ status: 429, headers: { 'Retry-After' => '30' } }, { status: 202 })
    instance, pauses = delivery

    instance.deliver!(sample_mail)

    assert_requested send, times: 2
    assert_equal [GraphMail::Delivery::MAX_INLINE_WAIT], pauses
  end

  test '429 ohne Retry-After wartet den festen Abstand' do
    stub_token
    stub_request(:post, SEND_URL).to_return({ status: 429 }, { status: 202 })
    instance, pauses = delivery

    instance.deliver!(sample_mail)

    assert_equal [GraphMail::Delivery::DEFAULT_INLINE_WAIT], pauses
  end

  test 'dreimal 429 ergibt TransientError für den Zustellauftrag' do
    stub_token
    send = stub_request(:post, SEND_URL).to_return(status: 429, headers: { 'Retry-After' => '1' })
    instance, pauses = delivery

    error = assert_raises(GraphMail::TransientError) { instance.deliver!(sample_mail) }

    assert_equal 1, error.retry_after
    assert_requested send, times: 3
    assert_equal [1, 1], pauses
  end

  test '503 ist vorübergehend' do
    stub_token
    send = stub_request(:post, SEND_URL).to_return({ status: 503 }, { status: 202 })

    delivery.first.deliver!(sample_mail)

    assert_requested send, times: 2
  end

  test 'keine Verbindung ist vorübergehend und wird wiederholt' do
    stub_token
    send = stub_request(:post, SEND_URL).to_raise(Net::OpenTimeout).then.to_return(status: 202)

    delivery.first.deliver!(sample_mail)

    assert_requested send, times: 2
  end

  # webmock simuliert Fehler erst beim Senden. Der Verbindungsaufbau selbst
  # wird deshalb mit einer Attrappe für Net::HTTP geprüft.
  test 'Fehler beim Verbindungsaufbau sind vorübergehend' do
    stub_token
    [Net::OpenTimeout, Errno::ECONNREFUSED, SocketError, OpenSSL::SSL::SSLError].each do |error_class|
      connection = Object.new
      %i[use_ssl= open_timeout= write_timeout= read_timeout= max_retries=].each do |setter|
        connection.define_singleton_method(setter) { |_value| nil }
      end
      connection.define_singleton_method(:start) { raise error_class }
      connection.define_singleton_method(:started?) { false }
      instance, pauses = delivery
      # Nur die Versandanfrage bekommt die Attrappe, das Token kommt aus dem
      # Cache.
      GraphMail::Token.fetch(SETTINGS)

      Net::HTTP.stub(:new, connection) do
        assert_raises(GraphMail::TransientError, error_class.name) { instance.deliver!(sample_mail) }
      end
      assert_equal 2, pauses.size, 'zwei kurze Wiederholungen erwartet'
    end
  end

  test 'WriteTimeout ist vorübergehend, die Anfrage kam nicht vollständig an' do
    stub_token
    send = stub_request(:post, SEND_URL).to_raise(Net::WriteTimeout).then.to_return(status: 202)

    delivery.first.deliver!(sample_mail)

    assert_requested send, times: 2
  end

  test '401 holt genau einmal ein neues Token' do
    stub_request(:post, TOKEN_URL)
      .to_return({ status: 200, body: { access_token: 'alt', expires_in: 3599 }.to_json },
                 { status: 200, body: { access_token: 'neu', expires_in: 3599 }.to_json })
    stub_request(:post, SEND_URL).with(headers: { 'Authorization' => 'Bearer alt' }).to_return(status: 401)
    fresh = stub_request(:post, SEND_URL).with(headers: { 'Authorization' => 'Bearer neu' }).to_return(status: 202)

    delivery.first.deliver!(sample_mail)

    assert_requested fresh, times: 1
  end

  test 'zweimal 401 ist dauerhaft' do
    stub_token
    send = stub_request(:post, SEND_URL).to_return(status: 401)

    assert_raises(GraphMail::PermanentError) { delivery.first.deliver!(sample_mail) }
    assert_requested send, times: 2
  end

  test '403 und 400 sind dauerhaft, ohne Wiederholung, Adressen unkenntlich' do
    [403, 400].each do |status|
      GraphMail::Token.reset!
      WebMock.reset!
      stub_token
      body = { error: { code: 'ErrorInvalidRecipients', message: "Recipient 'jemand@example.org' is not valid." } }
      send = stub_request(:post, SEND_URL).to_return(status: status, body: body.to_json)

      error = assert_raises(GraphMail::PermanentError) { delivery.first.deliver!(sample_mail) }

      assert_requested send, times: 1
      assert_match 'ErrorInvalidRecipients', error.message
      assert_no_match 'jemand@example.org', error.message
    end
  end

  # Bei diesen Fällen kann Graph die Mail angenommen haben. Eine Wiederholung
  # könnte sie doppelt verschicken.
  test 'ReadTimeout, Verbindungsabriss, 500, 502 und 504 werden nicht wiederholt' do
    outcomes = [
      ->(stub) { stub.to_raise(Net::ReadTimeout) },
      ->(stub) { stub.to_raise(Errno::ECONNRESET) },
      ->(stub) { stub.to_raise(EOFError) },
      ->(stub) { stub.to_return(status: 500) },
      ->(stub) { stub.to_return(status: 502) },
      ->(stub) { stub.to_return(status: 504) }
    ]

    outcomes.each do |outcome|
      WebMock.reset!
      GraphMail::Token.reset!
      stub_token
      send = outcome.call(stub_request(:post, SEND_URL))
      mail = sample_mail

      error = assert_raises(GraphMail::AmbiguousError) { delivery.first.deliver!(mail) }

      assert_requested send, times: 1
      assert_match mail.message_id, error.message
      assert_match 'system@saisonmanager.de', error.message
    end
  end

  test 'dauerhafte und unklare Fehler gehen an Sentry, vorübergehende nicht' do
    reported = []
    capture = ->(error, *) { reported << error.class }

    Sentry.stub(:initialized?, true) do
      Sentry.stub(:capture_exception, capture) do
        stub_token
        stub_request(:post, SEND_URL).to_return(status: 504)
        assert_raises(GraphMail::AmbiguousError) { delivery.first.deliver!(sample_mail) }

        assert_raises(GraphMail::PermanentError) { delivery.first.deliver!(sample_mail(from: 'x@example.org')) }

        WebMock.reset!
        stub_token
        stub_request(:post, SEND_URL).to_return(status: 503)
        assert_raises(GraphMail::TransientError) { delivery.first.deliver!(sample_mail) }
      end
    end

    assert_equal [GraphMail::AmbiguousError, GraphMail::PermanentError], reported
  end

  test 'kein Token: vorübergehend ohne Versandanfrage' do
    stub_request(:post, TOKEN_URL).to_return(status: 503)
    send = stub_request(:post, SEND_URL).to_return(status: 202)

    assert_raises(GraphMail::TransientError) { delivery.first.deliver!(sample_mail) }
    assert_not_requested send
  end
end
