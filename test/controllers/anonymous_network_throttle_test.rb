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
  # ausbremsen. Die Anmeldung selbst ist noch anonym und zaehlt einmal.
  test 'angemeldete Nutzer zaehlen nicht' do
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

  # Overlays fragen im Sekundentakt und haben den eigenen Topf 'overlay/token'.
  # Ein voller Liveticker in derselben Halle darf die Anzeigetafel nicht
  # anhalten.
  test 'Overlay-Abrufe zaehlen nicht in den Topf' do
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
end
