require 'test_helper'
require_relative '../support/obsolete_series_game'

# feedback#82: Lesetoken fuer eigene Overlays, eines je Verein und Spieltag,
# auch fuer die Gastmannschaft. Liest die Overlay-Endpunkte, schreibt nichts
# und sieht den Steuerzustand des Ausrichters nicht.
class GameDayOverlayReadLinksControllerTest < ActionDispatch::IntegrationTest
  include ObsoleteSeriesGame

  setup do
    create(:setting)
    @go = create(:game_operation)
    @league = create(:league, game_operation: @go)
    @host = create(:club)
    @guest_club = create(:club)
    @other_club = create(:club)
    @game_day = create(:game_day, league: @league, club: @host)
    @home = create(:team, league: @league, club: @host)
    @guest = create(:team, league: @league, club: @guest_club)
    @second_guest = create(:team, league: @league, club: @other_club)
    @game = create(:game, game_day: @game_day, home_team: @home, guest_team: @guest, start_time: '12:00')
    @late_game = create(:game, game_day: @game_day, home_team: @home, guest_team: @second_guest,
                               start_time: '15:00')
  end

  def url(team = @guest)
    "/api/v2/user/game_days/#{@game_day.id}/teams/#{team.id}/overlay_read_link"
  end

  test 'Vereinsmanager der Gastmannschaft bekommt Token und Adressen je Spiel' do
    login(create(:user, :vm, club_id: @guest_club.id))

    post url

    assert_response :created
    body = response.parsed_body
    assert body['token'].present?
    assert_equal([@game.id], body['games'].map { |g| g['id'] })
    assert_includes body['games'].first['overlay_url'], "token=#{body['token']}&game_id=#{@game.id}"
    assert_equal @guest_club.id, GameDayOverlayReadLink.sole.club_id
  end

  # Ein Spiel einer entschiedenen Serie findet nicht statt (#1010).
  test 'wer nur ein entfallendes Serienspiel hat, bekommt keinen Lese-Link' do
    make_series_obsolete!(@game)
    login(create(:user, :vm, club_id: @guest_club.id))

    post url

    assert_response :unprocessable_entity
    assert_equal 0, GameDayOverlayReadLink.count
  end

  test 'Teammanager der Gastmannschaft darf' do
    login(create(:user, :tm, team_id: @guest.id))

    post url

    assert_response :created
  end

  test 'SBK des Spielbetriebs darf' do
    login(create(:user, :sbk_scoped, game_operation_id: @go.id))

    post url

    assert_response :created
  end

  test 'ein fremder Vereinsmanager darf nicht' do
    login(create(:user, :vm, club_id: @other_club.id))

    post url

    assert_response :forbidden
    assert_equal 0, GameDayOverlayReadLink.count
  end

  test 'eine Mannschaft, die an dem Spieltag nicht spielt, bekommt keins' do
    login(create(:user, :admin))
    stranger = create(:team, league: @league, club: @guest_club)

    post url(stranger)

    assert_response :unprocessable_entity
  end

  test 'neu erzeugen entwertet nur das Token desselben Vereins' do
    login(create(:user, :admin))
    post url
    first = response.parsed_body['token']
    post url(@second_guest)
    other = response.parsed_body['token']

    post url
    assert_response :created

    get '/api/v2/public/overlay/live', params: { token: first }
    assert_response :gone
    get '/api/v2/public/overlay/live', params: { token: other }
    assert_response :success
  end

  test 'Steuer-Token des Ausrichters und Lesetoken bestehen nebeneinander' do
    admin = create(:user, :admin)
    login(admin)
    post url
    read_token = response.parsed_body['token']

    post "/api/v2/user/game_days/#{@game_day.id}/overlay_link"
    assert_response :created
    delete "/api/v2/user/game_days/#{@game_day.id}/overlay_link"

    get '/api/v2/public/overlay/live', params: { token: read_token }
    assert_response :success
  end

  test 'das Lesetoken liest die Spiele des Spieltags, aber nicht den Steuerzustand' do
    login(create(:user, :admin))
    post url
    read_token = response.parsed_body['token']
    link, control_token = GameDayOverlayLink.generate!(game_day: @game_day, created_by: create(:user, :admin))
    link.update!(state: { 'active_game_id' => @late_game.id, 'clock' => { 'running' => true } })

    get '/api/v2/public/overlay/live', params: { token: read_token }
    assert_response :success
    body = response.parsed_body
    assert_equal({}, body['state'])
    # Nicht das vom Dock gewaehlte Spiel, sondern das erste des Spieltags.
    assert_equal @game.id, body['game_id']

    get '/api/v2/public/overlay/live', params: { token: read_token, game_id: @late_game.id }
    assert_equal @late_game.id, response.parsed_body['game_id']

    get '/api/v2/public/overlay/live', params: { token: control_token }
    assert_equal @late_game.id, response.parsed_body['game_id']
  end

  test 'das Lesetoken darf den Steuerzustand nicht schreiben' do
    _link, read_token = GameDayOverlayReadLink.generate!(game_day: @game_day, club: @guest_club,
                                                         created_by: create(:user, :admin))

    control, = GameDayOverlayLink.generate!(game_day: @game_day, created_by: create(:user, :admin))
    control.update!(state: { 'scoreboard_visible' => true })

    post '/api/v2/public/overlay/state', params: { token: read_token, state: { scoreboard_visible: false } },
                                         as: :json

    assert_response :forbidden
    assert_includes response.parsed_body['message'], 'nur zum Lesen'
    assert_equal({ 'scoreboard_visible' => true }, control.reload.state)
  end

  test 'Status und Zurueckziehen' do
    login(create(:user, :vm, club_id: @guest_club.id))
    get url
    assert_equal false, response.parsed_body['active']

    post url
    token = response.parsed_body['token']
    get url
    assert_equal true, response.parsed_body['active']
    assert_nil response.parsed_body['token']

    delete url
    get '/api/v2/public/overlay/live', params: { token: }
    assert_response :gone
  end

  test 'eine Datumsaenderung am Spieltag zieht das Fenster mit' do
    @game_day.update!(date: (Date.current + 3).iso8601)
    link, = GameDayOverlayReadLink.generate!(game_day: @game_day, club: @guest_club,
                                             created_by: create(:user, :admin))

    new_date = Date.current + 20
    @game_day.update!(date: new_date.iso8601)

    zone = GameDayLinkWindow::ZONE
    expected = zone.local(new_date.year, new_date.month, new_date.day).next_day.end_of_day
    assert_in_delta expected.to_f, link.reload.expires_at.to_f, 1
    assert_in_delta (zone.local(new_date.year, new_date.month, new_date.day) - 7.days).to_f,
                    link.valid_from.to_f, 1
  end

  test 'SBK eines anderen Spielbetriebs darf nicht' do
    login(create(:user, :sbk_scoped, game_operation_id: create(:game_operation).id))

    post url

    assert_response :forbidden
  end

  test 'Teammanager einer anderen Mannschaft darf nicht' do
    login(create(:user, :tm, team_id: @second_guest.id))

    post url

    assert_response :forbidden
  end

  test 'ohne Anmeldung gibt es nichts' do
    post url

    assert_response :unauthorized
  end

  test 'ein fremder Vereinsmanager kann ein Token weder abfragen noch zurueckziehen' do
    _link, token = GameDayOverlayReadLink.generate!(game_day: @game_day, club: @guest_club,
                                                    created_by: create(:user, :admin))
    login(create(:user, :vm, club_id: @other_club.id))

    get url
    assert_response :forbidden
    delete url
    assert_response :forbidden

    get '/api/v2/public/overlay/live', params: { token: }
    assert_response :success
  end

  # Spielgemeinschaft: Der VM des Partnervereins darf, das Token haengt aber
  # am Stammverein der Mannschaft, damit es eines je Verein bleibt.
  test 'Vereinsmanager des Partnervereins einer Spielgemeinschaft erzeugt das Token des Stammvereins' do
    partner = create(:club)
    @guest.update!(syndicate: true, syndicate_clubs: [partner.id])
    login(create(:user, :vm, club_id: partner.id))

    post url

    assert_response :created
    assert_equal @guest_club.id, GameDayOverlayReadLink.sole.club_id
  end

  test 'ein Spieltag mit Lesetoken laesst sich loeschen' do
    GameDayOverlayReadLink.generate!(game_day: @game_day, club: @guest_club, created_by: create(:user, :admin))
    @game_day.games.destroy_all

    assert_difference -> { GameDayOverlayReadLink.count }, -1 do
      @game_day.destroy!
    end
  end

  private

  def login(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
    assert_response :success
  end
end
