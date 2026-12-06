require 'test_helper'

# Die adressbezogenen Toepfe in config/initializers/rack_attack.rb zaehlen IPv6
# je /64 (PublicSession.issuer_key). Bis 12/2026 taten das nur Mail-Ausloeser,
# Anmeldung, API-Key-Antrag und Sitzungsausgabe; die uebrigen zaehlten jede
# Adresse einzeln, und ein Anschluss mit einem ganzen /64 hatte damit
# beliebig viele Toepfe. Hier stellvertretend die Toepfe, bei denen es am
# meisten zaehlt: Mailversand an frei gewaehlte Adressen und Einmal-Links.
# Den Sekretariats-Code prueft SecretaryCodeThrottleTest.
class Ipv6NetworkThrottleTest < ActionDispatch::IntegrationTest
  NET = '2001:db8:1:2'.freeze
  OTHER_NET_IP = '2001:db8:1:3::1'.freeze

  def hammer(times)
    travel_to(Time.zone.now.beginning_of_minute) do
      times.times { |i| yield "#{NET}::#{i + 1}" }
      yield "#{NET}:ffff::1"
      assert_response :too_many_requests

      yield OTHER_NET_IP
      assert_not_equal 429, response.status
    end
  end

  test 'Kursanmeldung zaehlt je /64' do
    hammer(10) do |ip|
      post '/api/v2/public/referee_courses/0/registrations', params: {}, env: { 'REMOTE_ADDR' => ip }
    end
  end

  test 'Links aus den Kursmails zaehlen je /64' do
    hammer(30) do |ip|
      get '/api/v2/public/course_registrations/confirm/unbekannt', env: { 'REMOTE_ADDR' => ip }
    end
  end

  test 'Protest-Upload-Links zaehlen je /64' do
    hammer(30) do |ip|
      get '/api/v2/protests/unbekannt', env: { 'REMOTE_ADDR' => ip }
    end
  end

  test 'Feedback-Einmal-Links zaehlen je /64' do
    hammer(30) do |ip|
      get '/api/v2/referee_feedback_invitations/unbekannt', env: { 'REMOTE_ADDR' => ip }
    end
  end
end
