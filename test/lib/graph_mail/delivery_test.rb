require 'test_helper'
require 'socket'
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
  test 'ReadTimeout, Abriss beim Lesen, 500, 502 und 504 werden nicht wiederholt' do
    outcomes = [
      ->(stub) { stub.to_raise(Net::ReadTimeout) },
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

  # Attrappe für Net::HTTP: Die Verbindung steht, `request` macht, was der
  # Block vorgibt. webmock liest den Stream immer ganz, bevor es einen Fehler
  # wirft; ein Abriss mitten im Hochladen lässt sich nur so nachstellen.
  def connection_with(&on_request)
    connection = Object.new
    %i[use_ssl= open_timeout= write_timeout= read_timeout= max_retries=].each do |setter|
      connection.define_singleton_method(setter) { |_value| nil }
    end
    connection.define_singleton_method(:start) { nil }
    connection.define_singleton_method(:started?) { true }
    connection.define_singleton_method(:finish) { nil }
    connection.define_singleton_method(:request, &on_request)
    connection
  end

  # Liest den Body wie Net::HTTP (IO.copy_stream): blockweise, bis das Lesen
  # „Ende“ meldet. Erst danach gilt die Anfrage als vollständig geschrieben.
  def self.drain(stream)
    loop { stream.readpartial(16_384) }
  rescue EOFError
    nil
  end

  test 'Abriss mitten im Hochladen ist vorübergehend, die Anfrage war unvollständig' do
    stub_token
    GraphMail::Token.fetch(SETTINGS)
    [Errno::EPIPE, Errno::ECONNRESET, OpenSSL::SSL::SSLError].each do |error_class|
      connection = connection_with do |request|
        request.body_stream.read(16)
        raise error_class
      end
      instance, pauses = delivery

      Net::HTTP.stub(:new, connection) do
        assert_raises(GraphMail::TransientError, error_class.name) { instance.deliver!(sample_mail) }
      end
      assert_equal 2, pauses.size, 'zwei kurze Wiederholungen erwartet'
    end
  end

  # Eine Mail unter 16 KiB liest Net::HTTP in einem Block, der Stream steht
  # danach am Ende, BEVOR geschrieben ist. Scheitert dieses Schreiben, ist
  # trotzdem nichts verschickt.
  test 'kleine Mail: Abriss beim Schreiben des einzigen Blocks ist vorübergehend' do
    stub_token
    GraphMail::Token.fetch(SETTINGS)
    connection = connection_with do |request|
      request.body_stream.readpartial(16_384)
      raise Errno::EPIPE
    end
    instance, pauses = delivery

    Net::HTTP.stub(:new, connection) do
      assert_raises(GraphMail::TransientError) { instance.deliver!(sample_mail) }
    end
    assert_equal 2, pauses.size
  end

  test 'Abriss nach dem letzten Byte ist unklar' do
    stub_token
    GraphMail::Token.fetch(SETTINGS)
    connection = connection_with do |request|
      GraphMailDeliveryTest.drain(request.body_stream)
      raise Errno::ECONNRESET
    end

    Net::HTTP.stub(:new, connection) do
      assert_raises(GraphMail::AmbiguousError) { delivery.first.deliver!(sample_mail) }
    end
  end

  test 'die Anfrage meldet ihre Länge, sonst lehnt Net::HTTP den Stream ab' do
    stub_token
    stub_request(:post, SEND_URL).to_return(status: 202)
    mail = sample_mail

    delivery.first.deliver!(mail)

    assert_requested(:post, SEND_URL) do |request|
      request.headers['Content-Length'].to_i == request.body.bytesize &&
        sent_mime(request).message_id == mail.message_id
    end
  end

  test 'ein unerwarteter Fehler ist vor dem Senden dauerhaft, danach unklar' do
    stub_token
    GraphMail::Token.fetch(SETTINGS)
    before = connection_with { |_request| raise ArgumentError, 'kaputter Kopf' }
    Net::HTTP.stub(:new, before) do
      assert_raises(GraphMail::PermanentError) { delivery.first.deliver!(sample_mail) }
    end

    after = connection_with do |request|
      GraphMailDeliveryTest.drain(request.body_stream)
      raise Zlib::DataError, 'kaputte Antwort'
    end
    Net::HTTP.stub(:new, after) do
      error = assert_raises(GraphMail::AmbiguousError) { delivery.first.deliver!(sample_mail) }
      assert_match 'kaputte Antwort', error.message
    end
  end

  # Ohne Attrappe: echtes Net::HTTP gegen einen lokalen Socket. webmock liest
  # den Body selbst ein und verdeckte, wie Net::HTTP ihn wirklich schreibt.
  # Geprüft wird, dass Länge und Inhalt stimmen und wann ein Abriss als
  # „sicher nicht verschickt“ gilt.
  def with_local_server(handler, &block)
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      client = server.accept
      headers = {}
      while (line = client.gets) && line != "\r\n"
        key, value = line.split(':', 2)
        headers[key.downcase] = value.to_s.strip
      end
      handler.call(client, headers)
    ensure
      client&.close
    end
    connection = Net::HTTP.new('127.0.0.1', server.addr[1])
    connection.define_singleton_method(:use_ssl=) { |_value| nil }
    GraphMail::Token.fetch(SETTINGS)
    WebMock.disable!
    Net::HTTP.stub(:new, connection, &block)
  ensure
    WebMock.enable!
    thread&.join(5)
    server&.close
  end

  test 'echter Socket: die Anfrage kommt mit Länge und vollständig an' do
    stub_token
    received = nil
    respond = lambda do |client, headers|
      received = [headers, client.read(headers['content-length'].to_i)]
      client.write("HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\n\r\n")
    end
    mail = sample_mail
    mail.attachments['gross.bin'] = SecureRandom.random_bytes(200_000)

    with_local_server(respond) { delivery.first.deliver!(mail) }

    headers, body = received
    assert_nil headers['transfer-encoding']
    assert_equal body.bytesize, headers['content-length'].to_i
    assert_equal mail.message_id, Mail.new(Base64.strict_decode64(body)).message_id
  end

  test 'echter Socket: Abriss mitten im Hochladen ist vorübergehend' do
    stub_token
    hang_up = ->(client, _headers) { client.read(32_768) }
    mail = sample_mail
    mail.attachments['gross.bin'] = SecureRandom.random_bytes(3 * 1024 * 1024)
    instance, pauses = delivery

    with_local_server(hang_up) do
      assert_raises(GraphMail::TransientError) { instance.deliver!(mail) }
    end
    assert_equal 2, pauses.size
  end

  # Eine kleine Mail passt in den Puffer des Betriebssystems: Das Schreiben
  # gelingt, erst die Antwort bleibt aus. Ob Graph sie verarbeitet hat, ist
  # dann offen.
  test 'echter Socket: kleine Mail ganz geschrieben, Antwort bleibt aus: unklar' do
    stub_token
    silent = ->(_client, _headers) {}

    with_local_server(silent) do
      assert_raises(GraphMail::AmbiguousError) { delivery.first.deliver!(sample_mail) }
    end
  end

  test 'sonstige Statuscodes und kaputte Antworten sind unklar' do
    [->(stub) { stub.to_return(status: 302) }, ->(stub) { stub.to_raise(Net::HTTPBadResponse) }].each do |outcome|
      WebMock.reset!
      GraphMail::Token.reset!
      stub_token
      send = outcome.call(stub_request(:post, SEND_URL))

      assert_raises(GraphMail::AmbiguousError) { delivery.first.deliver!(sample_mail) }
      assert_requested send, times: 1
    end
  end

  test 'Retry-After als HTTP-Datum, in der Vergangenheit und unlesbar' do
    now = Time.now
    {
      (now + 3).httpdate => [3, 4],
      (now - 60).httpdate => [0, 0],
      'demnächst' => [GraphMail::Delivery::DEFAULT_INLINE_WAIT, GraphMail::Delivery::DEFAULT_INLINE_WAIT]
    }.each do |header, (min, max)|
      WebMock.reset!
      GraphMail::Token.reset!
      stub_token
      stub_request(:post, SEND_URL).to_return(status: 429, headers: { 'Retry-After' => header }).then.to_return(status: 202)
      instance, pauses = delivery

      instance.deliver!(sample_mail)

      assert_equal 1, pauses.size, header
      assert_includes min..max, pauses.first, header
    end
  end

  # Der wahrscheinlichste Ernstfall: Das Secret ist abgelaufen. Mehrere
  # Aufrufer fangen Versandfehler ab, Sentry ist dann das einzige Signal.
  test 'abgelaufenes Secret: dauerhaft, ohne Versandanfrage, ohne Pause, an Sentry' do
    stub_request(:post, TOKEN_URL).to_return(
      status: 401, body: { error: 'invalid_client', error_codes: [7_000_222] }.to_json
    )
    send = stub_request(:post, SEND_URL).to_return(status: 202)
    reported = []
    instance, pauses = delivery

    Sentry.stub(:initialized?, true) do
      Sentry.stub(:capture_exception, ->(error, *) { reported << error }) do
        error = assert_raises(GraphMail::PermanentError) { instance.deliver!(sample_mail) }
        assert_match 'AADSTS7000222', error.message
      end
    end

    assert_not_requested send
    assert_empty pauses
    assert_equal [GraphMail::PermanentError], reported.map(&:class)
  end

  test 'jeder dauerhafte und unklare Fall geht an Sentry' do
    cases = {
      'zweimal 401' => [->(stub) { stub.to_return(status: 401) }, GraphMail::PermanentError],
      '403' => [->(stub) { stub.to_return(status: 403) }, GraphMail::PermanentError],
      'ReadTimeout' => [->(stub) { stub.to_raise(Net::ReadTimeout) }, GraphMail::AmbiguousError],
      '500' => [->(stub) { stub.to_return(status: 500) }, GraphMail::AmbiguousError]
    }

    cases.each do |label, (outcome, error_class)|
      WebMock.reset!
      GraphMail::Token.reset!
      stub_token
      outcome.call(stub_request(:post, SEND_URL))
      reported = []

      Sentry.stub(:initialized?, true) do
        Sentry.stub(:capture_exception, ->(error, *) { reported << error.class }) do
          assert_raises(error_class, label) { delivery.first.deliver!(sample_mail) }
        end
      end

      assert_equal [error_class], reported, label
    end
  end

  test 'kein Token: vorübergehend ohne Versandanfrage' do
    stub_request(:post, TOKEN_URL).to_return(status: 503)
    send = stub_request(:post, SEND_URL).to_return(status: 202)

    assert_raises(GraphMail::TransientError) { delivery.first.deliver!(sample_mail) }
    assert_not_requested send
  end
end
