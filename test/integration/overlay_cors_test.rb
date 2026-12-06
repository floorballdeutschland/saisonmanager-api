require 'test_helper'

# feedback#82: Eigene Overlays von Vereinen fragen die Overlay-Endpunkte aus dem
# Browser ab, von fremder Adresse oder als lokale Datei (Origin `null`). Lesen
# muss gehen, ohne Anmeldecookie; schreiben und alles ausserhalb des Overlays
# bleibt fuer fremde Herkuenfte zu.
class OverlayCorsTest < ActionDispatch::IntegrationTest
  FREMD = 'https://verein.example'.freeze

  setup do
    create(:setting)
    user = create(:user, :admin)
    league = create(:league)
    game_day = create(:game_day, league: league)
    create(:game, game_day: game_day,
                  home_team: create(:team, league: league),
                  guest_team: create(:team, league: league),
                  start_time: '18:00')
    _link, @token = GameDayOverlayLink.generate!(game_day: game_day, created_by: user)
  end

  test 'fremde Herkunft liest den Live-Stand ohne Credentials' do
    get '/api/v2/public/overlay/live', params: { token: @token }, headers: { 'Origin' => FREMD }

    assert_response :success
    assert_equal '*', response.headers['Access-Control-Allow-Origin']
    assert_nil response.headers['Access-Control-Allow-Credentials']
  end

  test 'eine lokale Datei in OBS (Origin null) darf ebenfalls lesen' do
    get '/api/v2/public/overlay/live', params: { token: @token }, headers: { 'Origin' => 'null' }

    assert_equal '*', response.headers['Access-Control-Allow-Origin']
  end

  test 'der Vorabcheck fuer GET wird fuer fremde Herkunft beantwortet' do
    options '/api/v2/public/overlay/table',
            headers: { 'Origin' => FREMD, 'Access-Control-Request-Method' => 'GET' }

    assert_equal '*', response.headers['Access-Control-Allow-Origin']
  end

  test 'der Vorabcheck fuer ein JSON-POST auf den Steuerzustand wird verweigert' do
    options '/api/v2/public/overlay/state',
            headers: { 'Origin' => FREMD, 'Access-Control-Request-Method' => 'POST',
                       'Access-Control-Request-Headers' => 'content-type' }

    assert_nil response.headers['Access-Control-Allow-Origin']
  end

  # Ein Formular-POST braucht keinen Vorabcheck, der Browser schickt es von
  # jeder Seite aus ab. Er darf den Zustand trotzdem nicht aendern.
  test 'ein Formular-POST von fremder Seite aendert den Steuerzustand nicht' do
    post '/api/v2/public/overlay/state',
         params: { token: @token, state: { scoreboard_visible: 'false' } },
         headers: { 'Origin' => FREMD }

    assert_response :unsupported_media_type
    assert_equal({}, GameDayOverlayLink.sole.state)
  end

  test 'das Bedienfeld schreibt weiter per JSON' do
    post '/api/v2/public/overlay/state',
         params: { token: @token, state: { scoreboard_visible: false } }, as: :json

    assert_response :success
    assert_equal({ 'scoreboard_visible' => false }, GameDayOverlayLink.sole.state)
  end

  test 'ausserhalb des Overlays bleibt eine fremde Herkunft gesperrt' do
    get '/api/v2/version', headers: { 'Origin' => FREMD }

    assert_nil response.headers['Access-Control-Allow-Origin']
  end

  test 'die eigene Domain behaelt am Overlay ihre Freigabe mit Credentials' do
    get '/api/v2/public/overlay/live', params: { token: @token },
                                       headers: { 'Origin' => 'https://saisonmanager.de' }

    assert_equal 'https://saisonmanager.de', response.headers['Access-Control-Allow-Origin']
    assert_equal 'true', response.headers['Access-Control-Allow-Credentials']
  end
end
