require 'test_helper'
require_relative 'graph_mail_test_support'

class GraphMailTokenTest < ActiveSupport::TestCase
  include GraphMailTestSupport

  test 'das Token wird geholt und danach aus dem Cache genommen' do
    token = stub_token(token: 'abc')

    assert_equal 'abc', GraphMail::Token.fetch(SETTINGS)
    assert_equal 'abc', GraphMail::Token.fetch(SETTINGS)
    assert_requested token, times: 1
  end

  test 'die Anfrage nutzt Client Credentials mit dem Graph-Scope' do
    token = stub_request(:post, TOKEN_URL)
            .with(body: { 'client_id' => 'client-test', 'client_secret' => 'geheim-test',
                          'scope' => 'https://graph.microsoft.com/.default', 'grant_type' => 'client_credentials' })
            .to_return(status: 200, body: { access_token: 'abc', expires_in: 3599 }.to_json)

    GraphMail::Token.fetch(SETTINGS)

    assert_requested token
  end

  test 'kurz vor Ablauf wird erneuert' do
    # 310 Sekunden Gültigkeit, 300 Sekunden Abstand: erneuert wird nach
    # frühestens 60 Sekunden (Untergrenze), nicht nach 10.
    stub_request(:post, TOKEN_URL)
      .to_return({ status: 200, body: { access_token: 'eins', expires_in: 310 }.to_json },
                 { status: 200, body: { access_token: 'zwei', expires_in: 3599 }.to_json })
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    Process.stub(:clock_gettime, start) { assert_equal 'eins', GraphMail::Token.fetch(SETTINGS) }
    Process.stub(:clock_gettime, start + 30) { assert_equal 'eins', GraphMail::Token.fetch(SETTINGS) }
    Process.stub(:clock_gettime, start + 61) { assert_equal 'zwei', GraphMail::Token.fetch(SETTINGS) }
  end

  test 'nach dem Verwerfen wird neu geholt, ein fremdes Token wird nicht verworfen' do
    stub_request(:post, TOKEN_URL)
      .to_return({ status: 200, body: { access_token: 'eins', expires_in: 3599 }.to_json },
                 { status: 200, body: { access_token: 'zwei', expires_in: 3599 }.to_json })

    assert_equal 'eins', GraphMail::Token.fetch(SETTINGS)
    GraphMail::Token.invalidate(SETTINGS, 'anderes')
    assert_equal 'eins', GraphMail::Token.fetch(SETTINGS)
    GraphMail::Token.invalidate(SETTINGS, 'eins')
    assert_equal 'zwei', GraphMail::Token.fetch(SETTINGS)
  end

  test 'abgelaufenes Secret ist dauerhaft, mit Hinweis und ohne Secret in der Meldung' do
    body = { error: 'invalid_client', error_codes: [7_000_222],
             error_description: 'AADSTS7000222: The provided client secret keys are expired. Trace ID: 123' }
    stub_request(:post, TOKEN_URL).to_return(status: 401, body: body.to_json)

    error = assert_raises(GraphMail::PermanentError) { GraphMail::Token.fetch(SETTINGS) }

    assert_match 'invalid_client', error.message
    assert_match 'AADSTS7000222', error.message
    assert_match 'abgelaufen', error.message
    assert_no_match 'geheim-test', error.message
    assert_no_match 'Trace ID', error.message
  end

  test '5xx, 429 und Netzwerkfehler sind vorübergehend' do
    [{ status: 500 }, { status: 503 }, { status: 429 }].each do |response|
      WebMock.reset!
      stub_request(:post, TOKEN_URL).to_return(response)
      assert_raises(GraphMail::TransientError) { GraphMail::Token.fetch(SETTINGS) }
    end

    [Net::OpenTimeout, Net::ReadTimeout, SocketError, Errno::ECONNREFUSED].each do |error|
      WebMock.reset!
      stub_request(:post, TOKEN_URL).to_raise(error)
      assert_raises(GraphMail::TransientError) { GraphMail::Token.fetch(SETTINGS) }
    end
  end

  test 'Antwort ohne Token ist dauerhaft' do
    stub_request(:post, TOKEN_URL).to_return(status: 200, body: '{}')

    assert_raises(GraphMail::PermanentError) { GraphMail::Token.fetch(SETTINGS) }
  end
end
