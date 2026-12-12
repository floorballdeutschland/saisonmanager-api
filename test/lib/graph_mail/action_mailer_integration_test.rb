require 'test_helper'
require_relative 'graph_mail_test_support'

# Die Delivery Method im echten Zusammenspiel mit ActionMailer, dem
# Zustellauftrag und den Observern.
class GraphMailActionMailerIntegrationTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include GraphMailTestSupport

  setup do
    @original_delivery_method = ActionMailer::Base.delivery_method
    @original_settings = ActionMailer::Base.graph_settings
    ActionMailer::Base.delivery_method = :graph
    ActionMailer::Base.graph_settings = SETTINGS
    # Keine echten Pausen in der Delivery Method.
    GraphMail::Delivery.class_eval do
      alias_method :__pause_original, :pause
      define_method(:pause) { |_seconds| nil }
    end
  end

  teardown do
    ActionMailer::Base.delivery_method = @original_delivery_method
    ActionMailer::Base.graph_settings = @original_settings
    GraphMail::Delivery.class_eval do
      alias_method :pause, :__pause_original
      remove_method :__pause_original
    end
  end

  test 'deliver_now über :graph verschickt und setzt die Mailer-Kopfzeilen' do
    stub_token
    captured = nil
    stub_request(:post, SEND_URL).to_return do |request|
      captured = sent_mime(request)
      { status: 202 }
    end

    TestMailer.send_test('schiri@example.org').deliver_now

    assert_equal ['schiri@example.org'], captured.to
    assert_equal ['system@saisonmanager.de'], captured.from
    assert_equal 'TestMailer', captured['X-Mailer-Class'].value
  end

  # Mail::Message#deliver ruft die Observer erst nach der Delivery Method
  # auf. EmailLog bekommt also nur, was Graph angenommen hat.
  test 'Observer laufen nach erfolgreichem Versand, nicht nach einem Fehler' do
    observed = []
    observer = Class.new { define_singleton_method(:delivered_email) { |mail| observed << mail.to } }
    Mail.register_observer(observer)

    stub_token
    stub_request(:post, SEND_URL).to_return({ status: 202 }, { status: 403 })

    TestMailer.send_test('eins@example.org').deliver_now
    assert_raises(GraphMail::PermanentError) { TestMailer.send_test('zwei@example.org').deliver_now }

    assert_equal [['eins@example.org']], observed
  ensure
    Mail.unregister_observer(observer)
  end

  test 'deliver_later: TransientError wird vom Zustellauftrag wiederholt' do
    stub_token
    # Drei Anfragen je Versuch in der Delivery Method, dann der Job.
    send = stub_request(:post, SEND_URL)
           .to_return({ status: 503 }, { status: 503 }, { status: 503 }, { status: 202 })

    perform_enqueued_jobs do
      TestMailer.send_test('schiri@example.org').deliver_later
    end

    assert_requested send, times: 4
  end

  test 'deliver_later: AmbiguousError und PermanentError werden nicht wiederholt' do
    [[504, GraphMail::AmbiguousError], [403, GraphMail::PermanentError]].each do |status, error_class|
      WebMock.reset!
      GraphMail::Token.reset!
      stub_token
      send = stub_request(:post, SEND_URL).to_return(status: status)

      assert_raises(error_class) do
        RetryingMailDeliveryJob.perform_now('TestMailer', 'send_test', 'deliver_now', args: ['schiri@example.org'])
      end

      assert_requested send, times: 1
      assert_no_enqueued_jobs
    end
  end
end
