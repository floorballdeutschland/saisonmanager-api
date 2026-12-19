require 'test_helper'
require_relative 'transfer_request_test_helpers'

# Transferperiode (SPO § 2, api#1062): Transferanträge nur vom 01.05. bis 15.01.
# Freigaben sind jederzeit möglich, der Admin darf übergehen.
module Admin
  class TransferPeriodTest < ActionDispatch::IntegrationTest
    include TransferRequestTestHelpers

    setup do
      setup_transfer_request_world
      # Die Test-Vorgabe hält die Periode ganzjährig offen, hier gilt die echte.
      Setting.first.update!(deadlines: {})
    end

    def post_request(request_type)
      post '/api/v2/admin/transfer_requests', params: {
        player_id: @player.id, requesting_club_id: @requesting_club.id, request_type:
      }
    end

    test 'Transferantrag am 20.02. wird abgewiesen' do
      travel_to Time.zone.local(2027, 2, 20, 12) do
        login(@vm_requesting)
        post_request('transfer')
        assert_response :unprocessable_entity
        assert_match(/Transferperiode endet am 15\.01\. \(SPO § 2\)/, response.parsed_body['error'])
      end
    end

    test 'Freigabe am 20.02. ist möglich' do
      travel_to Time.zone.local(2027, 2, 20, 12) do
        login(@vm_requesting)
        post_request('release')
        assert_response :created
      end
    end

    test 'Admin übergeht die Periode' do
      travel_to Time.zone.local(2027, 2, 20, 12) do
        login(@admin)
        post_request('transfer')
        assert_response :created
      end
    end

    test 'am 15.01. ist ein Transferantrag noch möglich, am 01.05. wieder' do
      [Time.zone.local(2027, 1, 15, 22, 30), Time.zone.local(2027, 4, 30, 22, 30)].each do |zeit|
        travel_to zeit do
          # 15.01. 23:30 Uhr und 01.05. 00:30 Uhr deutscher Zeit
          login(@vm_requesting)
          post_request('transfer')
          assert_response :created, "#{zeit} sollte offen sein"
          TransferRequest.where(player_id: @player.id).delete_all
        end
      end
    end

    test 'am 16.01. um 00:30 Uhr deutscher Zeit ist die Periode zu' do
      travel_to Time.zone.local(2027, 1, 15, 23, 30) do
        login(@vm_requesting)
        post_request('transfer')
        assert_response :unprocessable_entity
      end
    end

    test 'die Suche meldet die gesperrte Antragsart mit Grund' do
      travel_to Time.zone.local(2027, 3, 1, 12) do
        login(@vm_requesting)
        get '/api/v2/admin/transfer_requests/search_player', params: {
          first_name: @player.first_name, last_name: @player.last_name, birthdate: @player.birthdate.to_s,
          requesting_club_id: @requesting_club.id
        }
        assert_response :success
        assert_equal ['transfer'], response.parsed_body['blocked_request_types']
      end
    end
  end
end
