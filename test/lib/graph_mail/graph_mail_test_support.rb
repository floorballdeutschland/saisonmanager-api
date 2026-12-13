require 'webmock'

# webmock nur in den Graph-Tests: Beim Laden ausdrücklich aus, in setup an und
# in teardown wieder aus. Der Rest der Suite läuft so ohne Attrappe.
WebMock.disable!

module GraphMailTestSupport
  SETTINGS = {
    tenant_id: 'tenant-test',
    client_id: 'client-test',
    client_secret: 'geheim-test',
    sender: 'system@saisonmanager.de'
  }.freeze

  TOKEN_URL = 'https://login.microsoftonline.com/tenant-test/oauth2/v2.0/token'.freeze
  SEND_URL = 'https://graph.microsoft.com/v1.0/users/system%40saisonmanager.de/sendMail'.freeze

  def self.included(base)
    base.setup do
      WebMock.enable!
      WebMock.disable_net_connect!
      GraphMail::Token.reset!
    end
    base.teardown do
      WebMock.reset!
      WebMock.allow_net_connect!
      WebMock.disable!
      GraphMail::Token.reset!
    end
  end

  def stub_token(token: 'token-1', expires_in: 3599)
    stub_request(:post, TOKEN_URL)
      .to_return(status: 200, body: { access_token: token, expires_in: expires_in }.to_json,
                 headers: { 'Content-Type' => 'application/json' })
  end

  def stub_request(...)
    WebMock::API.stub_request(...)
  end

  # Mit Zählung, sonst meldet Minitest „Test is missing assertions“.
  def assert_requested(...)
    WebMock::API.assert_requested(...)
    self.assertions += 1
  end

  def assert_not_requested(...)
    WebMock::API.assert_not_requested(...)
    self.assertions += 1
  end

  # Delivery Method ohne echte Pausen. Gibt die angeforderten Pausen zurück.
  def delivery
    instance = GraphMail::Delivery.new(SETTINGS)
    pauses = []
    instance.define_singleton_method(:pause) { |seconds| pauses << seconds }
    [instance, pauses]
  end

  def sample_mail(from: 'system@saisonmanager.de', bcc: nil, attachment: false)
    mail = Mail.new
    mail.from = from
    mail.to = 'empfaenger@example.org'
    mail.bcc = bcc if bcc
    mail.subject = 'Ansetzung – Füchse'
    mail['X-Mailer-Class'] = 'RefereeMailer'
    mail['X-Mailer-Action'] = 'assignment_notification'
    mail.charset = 'UTF-8'
    mail.text_part = Mail::Part.new do
      content_type 'text/plain; charset=UTF-8'
      body 'Hallo, Umlaute äöüß.'
    end
    mail.attachments['ansetzung.ics'] = { mime_type: 'text/calendar', content: "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n" } if attachment
    mail
  end

  # Die an Graph geschickte Mail, wieder als Mail::Message.
  def sent_mime(request)
    Mail.new(Base64.strict_decode64(request.body))
  end
end
