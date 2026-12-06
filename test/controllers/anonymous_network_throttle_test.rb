require 'test_helper'
require 'minitest/mock'

# Obergrenze je Netz ueber alle anonymen Abrufe
# (config/initializers/rack_attack.rb, Topf 'anonymous/net').
#
# Die echte Grenze liegt bei Tausenden Abrufen pro Minute. Damit die Tests
# nicht Tausende Requests schicken, setzen sie sie ueber
# PublicSession.anonymous_limit_per_network herab; die Konstante selbst prueft
# der letzte Test.
#
# Fester Cache-Store aus dem test_helper, travel_to auf den Minutenanfang wie
# in den uebrigen Throttle-Tests. Gezaehlt wird vor dem Router, ein 401 ohne
# Sitzung zaehlt also genauso wie ein erfolgreicher Abruf.
class AnonymousNetworkThrottleTest < ActionDispatch::IntegrationTest
  PUBLIC_PATH = '/api/v2/game_operations'.freeze
  LIMIT = 5

  setup do
    create(:setting)
  end

  def with_low_limit(&)
    PublicSession.stub(:anonymous_limit_per_network, LIMIT) do
      travel_to(Time.zone.now.beginning_of_minute, &)
    end
  end

  def fetch(ip: '203.0.113.7', headers: {})
    get PUBLIC_PATH, headers: headers, env: { 'REMOTE_ADDR' => ip }
  end

  test 'anonyme Abrufe eines Netzes werden nach der Grenze gedrosselt' do
    with_low_limit do
      LIMIT.times { fetch }
      assert_not_equal 429, response.status

      fetch

      assert_response :too_many_requests
      assert response.headers['Retry-After'].present?
    end
  end

  # Der eigentliche Anlass: Jede Sitzung hat ihren eigenen Topf, ein Wechsel
  # der Sitzung darf die Grenze je Netz aber nicht zuruecksetzen.
  test 'frische Sitzungen umgehen die Grenze je Netz nicht' do
    with_low_limit do
      LIMIT.times do
        cookies.delete(PublicSession::COOKIE_NAME)
        cookies[PublicSession::COOKIE_NAME] = PublicSession.issue.first
        fetch
      end
      assert_response :success

      cookies[PublicSession::COOKIE_NAME] = PublicSession.issue.first
      fetch

      assert_response :too_many_requests
    end
  end

  test 'Adressen aus demselben IPv6-/64 teilen sich den Topf' do
    with_low_limit do
      LIMIT.times { |i| fetch(ip: "2001:db8:1:2::#{i + 1}") }
      fetch(ip: '2001:db8:1:2:ffff::1')
      assert_response :too_many_requests

      fetch(ip: '2001:db8:1:3::1')

      assert_not_equal 429, response.status
    end
  end

  test 'ein anderes Netz bleibt unberuehrt' do
    with_low_limit do
      (LIMIT + 1).times { fetch }
      assert_response :too_many_requests

      fetch(ip: '198.51.100.9')

      assert_not_equal 429, response.status
    end
  end

  # Prerender und Lasttests laufen mit einem Key ohne Grenze und duerfen hier
  # nicht hineinlaufen.
  test 'ein gueltiger API-Key ohne Grenze zaehlt nicht' do
    raw_key, = ApiKey.generate(name: 'Prerender')
    with_low_limit do
      (LIMIT * 3).times { fetch(headers: { 'HTTP_X_API_KEY' => raw_key }) }

      assert_response :success
    end
  end

  test 'ein erfundener API-Key umgeht die Grenze nicht' do
    with_low_limit do
      LIMIT.times { fetch(headers: { 'HTTP_X_API_KEY' => 'quatsch' }) }
      fetch(headers: { 'HTTP_X_API_KEY' => 'quatsch' })

      assert_response :too_many_requests
    end
  end

  # Admins hinter dem Vereins-NAT sollen die Zuschauer derselben Adresse nicht
  # ausbremsen; sie zaehlt 'user/id' (Tests weiter unten).
  test 'angemeldete Nutzer zaehlen nicht in den Netz-Topf' do
    user = create(:user, :admin)
    with_low_limit do
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' },
                            env: { 'REMOTE_ADDR' => '203.0.113.7' }
      assert_response :success

      (LIMIT * 3).times { fetch }

      assert_response :success
    end
  end

  test 'ein gefaelschtes Anmelde-Cookie umgeht die Grenze nicht' do
    with_low_limit do
      cookies['user_id'] = '1'
      LIMIT.times { fetch }
      fetch

      assert_response :too_many_requests
    end
  end

  # Overlays fragen im Sekundentakt und haben eigene Toepfe ('overlay/net',
  # 'overlay/token'). Ein voller Liveticker in derselben Halle darf die
  # Anzeigetafel nicht anhalten.
  test 'Overlay-Abrufe zaehlen nicht in den Netz-Topf' do
    with_low_limit do
      (LIMIT * 3).times do
        get '/api/v2/public/overlay/live', params: { token: 'x' }, env: { 'REMOTE_ADDR' => '203.0.113.7' }
      end
      assert_not_equal 429, response.status

      fetch

      assert_not_equal 429, response.status
    end
  end

  test 'Pfade ausserhalb von /api/v2 zaehlen nicht' do
    with_low_limit do
      (LIMIT * 3).times { get '/calendar/teams/0.ics', env: { 'REMOTE_ADDR' => '203.0.113.7' } }

      fetch

      assert_not_equal 429, response.status
    end
  end

  test 'die echte Grenze traegt einen vollen Liveticker hinter einer Adresse' do
    assert_equal PublicSession::ANONYMOUS_LIMIT_PER_NETWORK_PER_MINUTE, PublicSession.anonymous_limit_per_network
    assert_operator PublicSession.anonymous_limit_per_network, :>=, 1200
  end

  # --- Anmeldung und Sekretariat bei ausgeschoepftem Netz-Topf -------------

  def exhaust_network
    (LIMIT + 1).times { fetch }
    assert_response :too_many_requests
  end

  # Ein volles Hallen-WLAN (oder ein absichtlich ausgeschoepfter Topf) darf
  # niemanden am Anmelden hindern. Die Anmeldung hat eigene, engere Toepfe.
  test 'die Anmeldung zaehlt nicht in den Netz-Topf' do
    user = create(:user, :admin)
    with_low_limit do
      exhaust_network

      post '/api/v2/login', params: { username: user.user_name, password: 'password123' },
                            env: { 'REMOTE_ADDR' => '203.0.113.7' }

      assert_response :success
    end
  end

  test 'das Einloesen des Sekretariats-Codes zaehlt nicht in den Netz-Topf' do
    with_low_limit do
      exhaust_network

      post '/api/v2/public/secretary/redeem', params: { code: '2345ABCD' }, env: { 'REMOTE_ADDR' => '203.0.113.7' }

      assert_not_equal 429, response.status
    end
  end

  def secretary_token
    _link, raw_token, = GameDaySecretaryLink.generate!(game_days: [create(:game_day)], created_by: create(:user))
    assert GameDaySecretaryLink.find_by_token(raw_token), 'Vorbedingung: Token gilt'
    raw_token
  end

  # Das Tablet am Spieltisch darf nicht an den Zuschauern derselben Halle
  # scheitern.
  test 'ein gueltiger Sekretariats-Token zaehlt nicht in den Netz-Topf' do
    token = secretary_token
    with_low_limit do
      exhaust_network

      fetch(headers: { 'X-Secretary-Token' => token })

      assert_not_equal 429, response.status
    end
  end

  test 'ein erfundener Sekretariats-Token umgeht den Netz-Topf nicht' do
    with_low_limit do
      exhaust_network

      fetch(headers: { 'X-Secretary-Token' => 'erfunden' })

      assert_response :too_many_requests
    end
  end

  test 'ein gueltiger Sekretariats-Token hat seine eigene Grenze' do
    token = secretary_token
    Rack::Attack.stub(:secretary_token_limit_per_minute, LIMIT) do
      with_low_limit do
        LIMIT.times { fetch(headers: { 'X-Secretary-Token' => token }) }
        assert_not_equal 429, response.status

        fetch(headers: { 'X-Secretary-Token' => token })

        assert_response :too_many_requests
      end
    end
  end

  # --- Angemeldete je Konto ('user/id') ------------------------------------

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' },
                          env: { 'REMOTE_ADDR' => '203.0.113.7' }
    assert_response :success
  end

  # Ein gueltig signiertes Cookie ist kein Freibrief: Jedes Konto, auch das
  # eines Vereins- oder Teammanagers, hat seine eigene Grenze.
  test 'Angemeldete werden je Konto gedrosselt' do
    user = create(:user, :admin)
    Rack::Attack.stub(:user_limit_per_minute, LIMIT) do
      with_low_limit do
        login_as(user)
        LIMIT.times { fetch }
        assert_response :success

        fetch

        assert_response :too_many_requests
      end
    end
  end

  test 'ein zweites Konto hinter derselben Adresse bleibt unberuehrt' do
    first = create(:user, :admin)
    second = create(:user, :admin)
    Rack::Attack.stub(:user_limit_per_minute, LIMIT) do
      with_low_limit do
        login_as(first)
        (LIMIT + 1).times { fetch }
        assert_response :too_many_requests

        cookies.delete('user_id')
        login_as(second)
        fetch

        assert_response :success
      end
    end
  end

  test 'die echte Kontogrenze liegt ueber der Grenze je Sitzung' do
    assert_operator Rack::Attack.user_limit_per_minute, :>=, PublicSession::RATE_LIMIT_PER_MINUTE
  end

  # --- Overlays je Netz ('overlay/net') ------------------------------------

  # 'overlay/token' zaehlt je Token-Wert; wechselnde, erfundene Tokens liefen
  # dort jedes Mal in einen frischen Topf.
  test 'Overlay-Abrufe mit wechselnden Tokens werden je Netz gedrosselt' do
    Rack::Attack.stub(:overlay_limit_per_network, LIMIT) do
      with_low_limit do
        LIMIT.times { |i| get '/api/v2/public/overlay/live', params: { token: "t#{i}" }, env: { 'REMOTE_ADDR' => '2001:db8:1:2::1' } }
        assert_not_equal 429, response.status

        get '/api/v2/public/overlay/live', params: { token: 'neu' }, env: { 'REMOTE_ADDR' => '2001:db8:1:2::2' }
        assert_response :too_many_requests

        get '/api/v2/public/overlay/live', params: { token: 'neu' }, env: { 'REMOTE_ADDR' => '2001:db8:1:3::1' }

        assert_not_equal 429, response.status
      end
    end
  end

  test 'die echte Overlay-Grenze traegt mehrere Regie-Rechner im Sekundentakt' do
    assert_operator Rack::Attack.overlay_limit_per_network, :>=, 4 * 300
  end
end
