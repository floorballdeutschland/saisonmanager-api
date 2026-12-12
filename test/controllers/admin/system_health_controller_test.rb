require 'test_helper'

module Admin
  class SystemHealthControllerTest < ActionDispatch::IntegrationTest
    setup do
      create(:setting)
      @admin = create(:user, :admin)
      @go = create(:game_operation)
    end

    test 'Nicht-Admin bekommt keinen Zugriff' do
      login(create(:user, :sbk_scoped, game_operation_id: @go.id))
      get '/api/v2/admin/system_health'
      assert_response :forbidden
    end

    test 'Admin bekommt Platten-, Upload- und Datenbankkennzahlen' do
      login(@admin)
      get '/api/v2/admin/system_health'

      assert_response :success
      body = response.parsed_body

      assert_includes SystemHealth::STATUSES, body['status']
      assert_equal SystemHealth::WARNING_PERCENT, body['thresholds']['warning_percent']
      assert_equal SystemHealth::CRITICAL_PERCENT, body['thresholds']['critical_percent']

      # Der Disk-Service ist im Test ein lokales Verzeichnis, `df` liefert also
      # echte Werte. Nur die Struktur prüfen, nicht die Zahlen.
      assert body['disk'].key?('used_percent')
      assert_equal 0, body['uploads']['blob_count']
      assert body['database']['size_bytes'].positive?
      assert_equal SystemHealth::HISTORY_MONTHS, body['growth']['months'].size
      assert_equal SAISONMANAGER_VERSION, body['operations']['version']
    end

    test 'Der gemessene Verlauf kommt aus den Tageswerten' do
      DailyMetric.set!(SystemHealth::DISK_METRIC_KEY, 42, Date.current - 1)
      DailyMetric.set!(SystemHealth::DISK_METRIC_KEY, 43, Date.current)

      login(@admin)
      get '/api/v2/admin/system_health'

      assert_response :success
      history = response.parsed_body['disk']['history']
      assert_equal([42, 43], history.map { |h| h['used_percent'] })
    end

    test 'Uploads werden nach Art aufgeschluesselt und Verwaiste ausgewiesen' do
      club = create(:club)
      club.logo.attach(io: StringIO.new('x' * 2048), filename: 'logo.png', content_type: 'image/png')
      ActiveStorage::Blob.create_and_upload!(io: StringIO.new('y' * 512), filename: 'waise.pdf')

      login(@admin)
      get '/api/v2/admin/system_health'

      assert_response :success
      uploads = response.parsed_body['uploads']
      assert_equal 2, uploads['blob_count']
      assert_equal 1, uploads['unattached_count']

      logo_row = uploads['by_kind'].find { |row| row['name'] == 'logo' }
      assert_equal 'Club', logo_row['record_type']
      assert_equal 1, logo_row['count']
      assert_equal 2048, logo_row['total_bytes']
    end

    test 'Die Kurzfassung liefert nur Platten- und Secret-Zustand' do
      login(@admin)
      get '/api/v2/admin/system_health/summary'

      assert_response :success
      body = response.parsed_body
      assert_equal %w[status used_percent free_bytes mail_secret].sort, body.keys.sort
      assert_includes SystemHealth::STATUSES, body['status']
      assert_equal %w[status expires_on days_left expiry_missing].sort, body['mail_secret'].keys.sort
    end

    # Der Platten-Streifen liest `status`, der Secret-Streifen `mail_secret`.
    # Ein kritisches Secret darf den Platten-Streifen nicht auslösen.
    test 'Die Kurzfassung trennt Platte und Secret' do
      login(@admin)
      disk = { status: 'ok', used_percent: 12.5, free_bytes: 1024 }
      with_env('GRAPH_SECRET_EXPIRES_ON' => (Date.current + 5).iso8601) do
        SystemHealth.stub(:uploads_disk, disk) { get '/api/v2/admin/system_health/summary' }
      end

      assert_response :success
      body = response.parsed_body
      assert_equal 'ok', body['status']
      assert_in_delta 12.5, body['used_percent']
      assert_equal 'critical', body['mail_secret']['status']
      assert_equal 5, body['mail_secret']['days_left']
      assert_equal (Date.current + 5).iso8601, body['mail_secret']['expires_on']
    end

    test 'Der Bericht nennt Versandweg und Ablauf des Graph-Secrets' do
      login(@admin)
      expires_on = (Date.current + 5).iso8601
      with_env('GRAPH_SECRET_EXPIRES_ON' => expires_on) do
        get '/api/v2/admin/system_health'
      end

      assert_response :success
      mail = response.parsed_body['mail']
      assert_equal expires_on, mail['secret_expires_on']
      assert_equal 5, mail['secret_days_left']
      assert_equal 'critical', mail['status']
      assert_equal 'critical', response.parsed_body['status']
    end

    test 'Die Kurzfassung ist ebenfalls Admin-Sache' do
      login(create(:user, :sbk_global))
      get '/api/v2/admin/system_health/summary'
      assert_response :forbidden
    end

    def login(user)
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
      assert_response :success
    end

    def with_env(values)
      saved = values.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
      values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
      yield
    ensure
      saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end
  end
end
