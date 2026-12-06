require 'test_helper'

# Attribute des Anmeldecookies (user_id). Eigene Datei, weil
# sessions_controller_test.rb sich um den Ablauf des Logins kuemmert.
class SessionCookieTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting)
    @user = create(:user, :admin)
  end

  def login_cookie_line
    post '/api/v2/login', params: { username: @user.user_name, password: 'password123' }, as: :json
    assert_response :ok
    Array(response.headers['Set-Cookie']).join("\n").lines.find { |l| l.start_with?('user_id=') }
  end

  test 'das Anmeldecookie ist httponly und SameSite=Lax' do
    line = login_cookie_line

    assert line, 'Anmeldecookie fehlt'
    assert_match(/httponly/i, line)
    assert_match(/samesite=lax/i, line)
    refute_match(/;\s*secure/i, line, 'lokal (http) ohne Secure, sonst schickt der Browser es nicht')
  end

  test 'in production ist das Anmeldecookie Secure' do
    # Ueber https wie Staging und Prod: ein Secure-Cookie schreibt Rails ueber
    # http gar nicht erst.
    https!
    Rails.stub(:env, ActiveSupport::EnvironmentInquirer.new('production')) do
      assert_match(/;\s*secure/i, login_cookie_line)
    end
  end

  # Der Ablauf gilt nicht nur im Browser: Rails bettet ihn in den signierten
  # Wert ein. Ein aufbewahrter Cookie-Wert wird nach 7 Tagen abgewiesen, auch
  # wenn ihn jemand von Hand mitschickt.
  test 'ein aufbewahrter Cookie-Wert verfaellt serverseitig nach 7 Tagen' do
    login_cookie_line
    value = cookies['user_id']
    assert value.present?

    get '/api/v2/admin/leagues.json', headers: { 'Cookie' => "user_id=#{value}" }
    assert_response :success

    travel 8.days do
      get '/api/v2/admin/leagues.json', headers: { 'Cookie' => "user_id=#{value}" }
      assert_response :unauthorized
    end
  end
end
