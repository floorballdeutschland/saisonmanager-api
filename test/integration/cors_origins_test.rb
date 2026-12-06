require 'test_helper'

# Der lokale Dev-Server darf in production keine Herkunft mit Anmeldecookie sein.
class CorsOriginsTest < ActionDispatch::IntegrationTest
  test 'production erlaubt localhost nicht' do
    origins = CorsOrigins.for('production')

    assert_includes origins, 'https://saisonmanager.de'
    assert_includes origins, 'https://sr.floorball.de'
    assert(origins.none? { |o| o.include?('localhost') }, "localhost in production: #{origins}")
  end

  test 'development und test erlauben den lokalen Dev-Server' do
    assert_includes CorsOrigins.for('development'), 'http://localhost:4200'
    assert_includes CorsOrigins.for('test'), 'http://localhost:4200'
  end

  # Die Middleware liest wirklich aus CorsOrigins: eine erlaubte Herkunft bekommt
  # den Header, eine fremde nicht.
  test 'Preflight: erlaubte Herkunft bekommt ACAO, fremde nicht' do
    options '/api/v2/version', headers: { 'Origin' => 'https://saisonmanager.de',
                                          'Access-Control-Request-Method' => 'GET' }
    assert_equal 'https://saisonmanager.de', response.headers['Access-Control-Allow-Origin']

    options '/api/v2/version', headers: { 'Origin' => 'https://example.com',
                                          'Access-Control-Request-Method' => 'GET' }
    assert_nil response.headers['Access-Control-Allow-Origin']
  end
end
