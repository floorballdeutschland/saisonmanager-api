require 'test_helper'
require_relative 'transfer_request_test_helpers'

# Transfers, die zwischen 01.05. und 31.07. beantragt werden, werden frühestens
# zum 01.08. vollzogen (§ 7.24.a LZO, api#891 Abschnitt 5). Maßgeblich ist der
# Antragszeitpunkt, die Direktzuweisung ist ausgenommen.
module Admin
  class TransferEffectiveDateTest < ActionDispatch::IntegrationTest
    include TransferRequestTestHelpers

    setup do
      setup_transfer_request_world
      # Die Factory schaltet das Antragsfenster ab; hier gelten die echten
      # Termine (Beginn der Transferperiode 01.05., Vollzug 01.08.).
      Setting.first.update!(deadlines: Setting.first.deadlines.merge('transfer_period_start' => '05-01',
                                                                     'transfer_effective_date' => '08-01'))
      Setting.flush_current_cache
    end

    def antrag(beantragt_am, effective_date: nil)
      tr = create_transfer_request(status: 'pending_lv', effective_date:)
      tr.update_columns(created_at: beantragt_am)
      tr
    end

    def genehmigen(antrag)
      login(@sbk)
      patch "/api/v2/admin/transfer_requests/#{antrag.id}/approve_lv"
      assert_response :success
      antrag.reload
    end

    test 'Antrag 15.07., Genehmigung 20.07. ohne Wunschdatum → geplant zum 01.08.' do
      tr = antrag(Time.zone.local(2027, 7, 15, 10))
      travel_to Time.zone.local(2027, 7, 20, 10) do
        genehmigen(tr)
        assert_equal 'scheduled', tr.status
        assert_equal Date.new(2027, 8, 1), tr.effective_date
      end
    end

    test 'Antrag 15.07. mit Wunschdatum 20.08. → 20.08.' do
      tr = antrag(Time.zone.local(2027, 7, 15, 10), effective_date: Date.new(2027, 8, 20))
      travel_to Time.zone.local(2027, 7, 20, 10) do
        genehmigen(tr)
        assert_equal 'scheduled', tr.status
        assert_equal Date.new(2027, 8, 20), tr.effective_date
      end
    end

    test 'Antrag 15.07., Genehmigung 05.08. → sofort' do
      tr = antrag(Time.zone.local(2027, 7, 15, 10))
      travel_to Time.zone.local(2027, 8, 5, 10) do
        genehmigen(tr)
        assert_equal 'approved', tr.status
      end
    end

    test 'Antrag 10.01., Genehmigung 03.05. → sofort' do
      tr = antrag(Time.zone.local(2027, 1, 10, 10))
      travel_to Time.zone.local(2027, 5, 3, 10) do
        genehmigen(tr)
        assert_equal 'approved', tr.status
      end
    end

    test 'Antrag am 30.04. um 23:30 Uhr deutscher Zeit liegt außerhalb, 00:30 Uhr am 01.05. innerhalb' do
      vorher = TransferRequest.new(request_type: 'transfer', created_at: Time.zone.local(2027, 4, 30, 21, 30))
      assert_nil vorher.earliest_effective_date # 23:30 MESZ
      danach = TransferRequest.new(request_type: 'transfer', created_at: Time.zone.local(2027, 4, 30, 22, 30))
      assert_equal Date.new(2027, 8, 1), danach.earliest_effective_date # 00:30 MESZ am 01.05.
    end

    test 'geänderte Termine in den Fristen wirken' do
      Setting.first.update!(deadlines: Setting.first.deadlines.merge('transfer_effective_date' => '08-15'))
      Setting.flush_current_cache
      tr = antrag(Time.zone.local(2027, 6, 1, 10))
      assert_equal Date.new(2027, 8, 15), tr.earliest_effective_date
    end

    test 'Freigaben sind ausgenommen' do
      tr = create_transfer_request(status: 'pending_lv', request_type: 'release')
      tr.update_columns(created_at: Time.zone.local(2027, 7, 15, 10))
      assert_nil tr.reload.earliest_effective_date
    end

    test 'Direktzuweisung im Juni → sofort' do
      travel_to Time.zone.local(2027, 6, 10, 10) do
        login(@sbk)
        post '/api/v2/admin/transfer_requests/direct_assign', params: {
          player_id: @player.id, requesting_club_id: @requesting_club.id
        }
        assert_response :success
        tr = TransferRequest.where(player_id: @player.id).order(:id).last
        assert_equal 'approved', tr.status
      end
    end

    test 'der nächtliche Lauf vollzieht am 01.08.' do
      tr = antrag(Time.zone.local(2027, 7, 15, 10))
      travel_to(Time.zone.local(2027, 7, 20, 10)) { genehmigen(tr) }
      assert_equal [], TransferRequest.due_for_execution(Date.new(2027, 7, 31)).where(id: tr.id).to_a
      assert_equal [tr], TransferRequest.due_for_execution(Date.new(2027, 8, 1)).where(id: tr.id).to_a
    end

    test 'späterer Beginn der Transferperiode verschiebt das Antragsfenster' do
      Setting.first.update!(deadlines: Setting.first.deadlines.merge('transfer_period_start' => '05-15'))
      Setting.flush_current_cache
      vorher = TransferRequest.new(request_type: 'transfer', created_at: Time.zone.local(2027, 5, 10, 10))
      assert_nil vorher.earliest_effective_date
      danach = TransferRequest.new(request_type: 'transfer', created_at: Time.zone.local(2027, 5, 20, 10))
      assert_equal Date.new(2027, 8, 1), danach.earliest_effective_date
    end
  end
end
