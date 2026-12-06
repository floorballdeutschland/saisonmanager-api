require 'test_helper'
require_relative 'transfer_request_test_helpers'

module Admin
  # Zustimmung oder Ablehnung durch die Person selbst, ueber den Link in ihrer
  # Mail und ohne Anmeldung. Mail-Scanner und Link-Vorschauen rufen Links vorab
  # ab: Ein GET darf deshalb nichts entscheiden, erst der POST der
  # Bestaetigungsseite wirkt. Eigene Datei wegen Metrics/ClassLength der
  # Haupttestklasse (siehe TransferRequestTestHelpers).
  class TransferRequestsPlayerConfirmationTest < ActionDispatch::IntegrationTest
    include TransferRequestTestHelpers

    setup do
      setup_transfer_request_world
      @tr = create_transfer_request(status: 'pending_player')
      @token = @tr.player_confirmation_token
    end

    def confirm(decision, token: @token)
      post '/api/v2/admin/transfer_requests/player_confirmation', params: { token:, decision: }, as: :json
    end

    # --- GET aus alten Mails: nur weiterleiten ---------------------------------

    test 'GET player_approve aendert nichts und leitet zur Bestaetigungsseite' do
      assert_no_emails do
        get '/api/v2/admin/transfer_requests/player_approve', params: { token: @token }
      end

      assert_response :redirect
      location = URI.parse(response.location)
      assert_equal '/transfer-bestaetigung', location.path
      query = Rack::Utils.parse_query(location.query)
      assert_equal({ 'token' => @token, 'decision' => 'approve' }, query)
      assert_equal 'pending_player', @tr.reload.status
      assert_nil @tr.player_approved_at
    end

    test 'GET player_reject aendert nichts und leitet zur Bestaetigungsseite' do
      assert_no_emails do
        get '/api/v2/admin/transfer_requests/player_reject', params: { token: @token }
      end

      assert_response :redirect
      query = Rack::Utils.parse_query(URI.parse(response.location).query)
      assert_equal 'reject', query['decision']
      assert_equal 'pending_player', @tr.reload.status
      assert_not_nil @tr.player_confirmation_token_digest
    end

    test 'GET ohne Token leitet auf den Fehlerhinweis' do
      get '/api/v2/admin/transfer_requests/player_approve'

      assert_response :redirect
      assert_match 'result=error', response.location
    end

    # --- Vorschau --------------------------------------------------------------

    test 'Vorschau zeigt den Vorgang ohne Geburtsdatum und Adressen und aendert nichts' do
      get '/api/v2/admin/transfer_requests/player_confirmation', params: { token: @token }

      assert_response :success
      body = response.parsed_body
      assert_equal 'pending', body['state']
      assert_equal @former_club.name, body['former_club_name']
      assert_equal @requesting_club.name, body['requesting_club_name']
      assert_equal @player.first_name, body['player_first_name']
      assert_equal %w[effective_date former_club_name player_first_name request_type requesting_club_name state],
                   body.keys.sort
      assert_equal 'pending_player', @tr.reload.status
    end

    test 'Vorschau meldet einen schon bestaetigten Antrag' do
      @tr.update_columns(status: 'pending_lv')
      get '/api/v2/admin/transfer_requests/player_confirmation', params: { token: @token }

      assert_equal 'already_approved', response.parsed_body['state']
    end

    test 'Vorschau mit leerem oder falschem Token findet nichts' do
      @tr.update_columns(player_confirmation_token_digest: nil)
      get '/api/v2/admin/transfer_requests/player_confirmation', params: { token: '' }
      assert_response :not_found

      get '/api/v2/admin/transfer_requests/player_confirmation'
      assert_response :not_found
    end

    # --- POST: die eigentliche Entscheidung -----------------------------------

    test 'POST approve stimmt zu und informiert Verband, Vereine und Person' do
      # Drei Sendungen: an den Landesverband, an die Vereine und -- davon
      # getrennt -- an die Person selbst (TransferRequestMailer::AUDIENCES).
      assert_emails 3 do
        confirm('approve')
      end

      assert_response :success
      assert_equal 'approved', response.parsed_body['result']
      assert_equal 'pending_lv', @tr.reload.status
      assert_not_nil @tr.player_approved_at
    end

    test 'POST reject lehnt ab, informiert die Vereine und entwertet den Link' do
      assert_emails 1 do
        confirm('reject')
      end

      assert_response :success
      assert_equal 'rejected', response.parsed_body['result']
      assert_equal 'rejected_by_player', @tr.reload.status
      assert_nil @tr.player_confirmation_token_digest
    end

    test 'POST auf einen schon bestaetigten Antrag meldet already_approved' do
      @tr.update_columns(status: 'pending_lv')

      assert_no_emails { confirm('approve') }

      assert_response :conflict
      assert_equal 'already_approved', response.parsed_body['result']
    end

    test 'POST mit falschem Token aendert nichts' do
      assert_no_emails { confirm('approve', token: 'falsch') }

      assert_response :not_found
      assert_equal 'error', response.parsed_body['result']
      assert_equal 'pending_player', @tr.reload.status
    end

    # Ein beendeter Antrag hat keinen Digest mehr. Ein leeres Token darf ihn
    # trotzdem nicht treffen.
    test 'POST mit leerem Token trifft keinen Antrag ohne Digest' do
      @tr.update_columns(player_confirmation_token_digest: nil)

      assert_no_emails do
        confirm('approve', token: '')
        assert_response :not_found
        confirm('approve', token: nil)
        assert_response :not_found
      end
      assert_equal 'pending_player', @tr.reload.status
    end

    test 'POST mit unbekannter Entscheidung aendert nichts' do
      confirm('vielleicht')

      assert_response :unprocessable_entity
      assert_equal 'pending_player', @tr.reload.status
    end

    # Die Mail traegt nur Links auf die Bestaetigungsseite im Frontend, nicht
    # mehr auf den API-Endpunkt, der beim Abruf entschied.
    test 'die Mail verlinkt die Bestaetigungsseite mit einem gueltigen Token' do
      mail = TransferRequestMailer.player_confirmation_request(@tr)
      body = mail.body.decoded

      assert_not_includes body, '/api/v2/admin/transfer_requests/player_'
      href = body[%r{href="([^"]*/transfer-bestaetigung\?[^"]*decision=approve[^"]*)"}, 1]
      assert href, 'Zustimm-Link fehlt'
      token = Rack::Utils.parse_query(URI.parse(CGI.unescapeHTML(href)).query)['token']
      assert_equal @tr, TransferRequest.find_by_player_confirmation_token(token)
      assert_nil TransferRequest.find_by_player_confirmation_token(@token), 'neue Mail entwertet den alten Link'
    end

    # Eine in der Verwaltung gepflegte Vorlage ersetzt das ERB-View. Ihre Links
    # kommen aus den Platzhaltern und muessen ebenfalls auf die Seite zeigen.
    test 'eine gepflegte Vorlage bekommt die Links als Platzhalter' do
      EmailTemplate.create!(mailer_class: 'TransferRequestMailer', action_name: 'player_confirmation_request',
                            body: '<p><a href="{{approve_url}}">Ja</a> <a href="{{reject_url}}">Nein</a></p>')

      body = TransferRequestMailer.player_confirmation_request(@tr).body.decoded

      assert_match %r{href="[^"]*/transfer-bestaetigung\?decision=approve&amp;token=}, body
      assert_match %r{href="[^"]*/transfer-bestaetigung\?decision=reject&amp;token=}, body
    end
  end
end
