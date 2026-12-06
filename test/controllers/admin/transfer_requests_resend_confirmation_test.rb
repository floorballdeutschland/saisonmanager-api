require 'test_helper'
require_relative 'transfer_request_test_helpers'

module Admin
  # POST /api/v2/admin/transfer_requests/:id/resend_player_confirmation (#916)
  #
  # Scheiterte der Versand der Bestaetigungsmail endgueltig, blieb der Antrag auf
  # „wartet auf Spieler*in" stehen, ohne dass die Person einen Link hatte. Eigene Datei
  # wegen Metrics/ClassLength der Haupttestklasse (siehe TransferRequestTestHelpers).
  class TransferRequestsResendConfirmationTest < ActionDispatch::IntegrationTest
    include TransferRequestTestHelpers

    setup do
      setup_transfer_request_world
      @tr = create_transfer_request(status: 'pending_player')
    end

    def resend(request = @tr)
      post "/api/v2/admin/transfer_requests/#{request.id}/resend_player_confirmation"
    end

    # Den alten Link kennt niemand mehr, in der Datenbank steht nur sein Digest.
    # Die erneute Mail traegt deshalb einen neuen Link, der alte verfaellt.
    test 'sendet die Bestaetigungsmail sofort erneut, mit neuem Link' do
      alter_token = @tr.player_confirmation_token
      assert alter_token.present?
      login(@sbk)

      assert_emails 1 do
        resend
      end

      assert_response :success
      assert_equal 'pending_player', response.parsed_body['status']
      mail = ActionMailer::Base.deliveries.last
      assert_equal [@player.email], mail.to
      body = mail.body.decoded
      assert_not_includes body, alter_token
      neuer_token = body[/token=([A-Za-z0-9_-]+)/, 1]
      assert_equal @tr, TransferRequest.find_by_player_confirmation_token(neuer_token)
      assert_nil TransferRequest.find_by_player_confirmation_token(alter_token)
    end

    test 'VM beider Vereine und Admin duerfen, eine fremde SBK nicht' do
      [@vm_former, @vm_requesting, @admin].each do |user|
        @tr.update_columns(player_confirmation_resent_at: nil) # Drossel je Antrag
        login(user)
        resend
        assert_response :success, user.user_name
      end

      other_go = GameOperation.create!(name: 'Fremd', short_name: 'FR', state_association: StateAssociation.create!(name: 'LV fremd', short_name: 'LVF'))
      login(create_user_sbk(game_operation_id: other_go.id))
      assert_no_emails { resend }
      assert_response :forbidden
    end

    test 'nur im Status wartet auf Spieler*in' do
      tr = create_transfer_request(status: 'pending_club', request_type: 'release')
      login(@sbk)

      assert_no_emails { resend(tr) }

      assert_response :unprocessable_entity
      assert_match(/wartet nicht/, response.parsed_body['error'])
    end

    test 'ohne E-Mailadresse am Profil wird nichts versendet' do
      @player.update_column(:email, nil)
      login(@sbk)

      assert_no_emails { resend }

      assert_response :unprocessable_entity
      assert_match(/keine E-Mailadresse/, response.parsed_body['error'])
    end

    test 'scheitert der Versand, steht der Fehler in der Antwort' do
      login(@sbk)
      failing = Object.new
      def failing.deliver_now = raise(Net::SMTPServerBusy, '421 Service not available')

      TransferRequestMailer.stub(:player_confirmation_request, failing) { resend }

      assert_response :bad_gateway
      assert_match(/nicht versendet/, response.parsed_body['error'])
      assert_equal 'pending_player', @tr.reload.status
    end

    # Gerendert (und damit der neue Digest geschrieben) wird vor der Zustellung.
    # Scheitert erst die Zustellung, muss der Link aus der ersten Mail weiter gelten.
    test 'scheitert die Zustellung, gilt der bisherige Link weiter' do
      erster_link = @tr.player_confirmation_token
      login(@sbk)
      original = TransferRequestMailer.method(:player_confirmation_request)
      rendert_dann_scheitert = lambda do |tr|
        original.call(tr).message # rendert, schreibt den neuen Digest
        failing = Object.new
        def failing.deliver_now = raise(Net::SMTPServerBusy, '421 Service not available')
        failing
      end

      TransferRequestMailer.stub(:player_confirmation_request, rendert_dann_scheitert) { resend }

      assert_response :bad_gateway
      assert_equal @tr, TransferRequest.find_by_player_confirmation_token(erster_link)
    end

    test 'haelt fest, wer erneut gesendet hat, und drosselt den naechsten Versuch' do
      login(@vm_requesting)
      assert_emails(1) { resend }
      assert_response :success
      assert_equal @vm_requesting.id, @tr.reload.player_confirmation_resent_by
      assert_not_nil response.parsed_body['player_confirmation_resent_at']

      assert_no_emails { resend }
      assert_response :too_many_requests

      @tr.update_columns(player_confirmation_resent_at: 11.minutes.ago)
      assert_emails(1) { resend }
      assert_response :success
    end

    test 'ein abgelaufener Antrag bekommt keine neue Mail' do
      @tr.update_columns(created_at: (TransferRequest::EXPIRE_AFTER_DAYS + 1).days.ago)
      login(@sbk)

      assert_no_emails { resend }

      assert_response :unprocessable_entity
      assert_match(/abgelaufen/, response.parsed_body['error'])
    end

    test 'ohne Bestaetigungslink wird nichts versendet' do
      @tr.update_columns(player_confirmation_token_digest: nil)
      login(@sbk)

      assert_no_emails { resend }

      assert_response :unprocessable_entity
    end
  end
end
