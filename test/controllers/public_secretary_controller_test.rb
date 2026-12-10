require 'test_helper'
require_relative '../support/obsolete_series_game'

class PublicSecretaryControllerTest < ActionDispatch::IntegrationTest
  include ObsoleteSeriesGame

  setup do
    @user = User.create!(
      user_name: "secretary_test_user_#{SecureRandom.hex(4)}",
      first_name: 'Max',
      last_name: 'Mustermann',
      password: 'password123'
    )
    @go = GameOperation.create!(name: 'Test GO', short_name: 'TGO')
    @league = League.create!(
      game_operation: @go,
      name: 'Testliga',
      season_id: '1',
      table_modus: 'classic'
    )
    @club = Club.create!
    @arena = Arena.create!(name: 'Testhalle', city: 'Teststadt')
    @game_day = GameDay.create!(league: @league, arena: @arena, club: @club, number: 1, date: '2026-01-01')
    @home = Team.create!(league: @league, club: @club, name: 'Heim')
    @guest = Team.create!(league: @league, club: @club, name: 'Gast')
    @game = Game.create!(game_day: @game_day, home_team: @home, guest_team: @guest)
  end

  test 'die Sekretariatsseite laesst ein entfallendes Serienspiel weg (#1010)' do
    entfaellt = make_series_obsolete!(
      Game.create!(game_day: @game_day, home_team: create(:team, league: @league, club: @club),
                   guest_team: create(:team, league: @league, club: @club), start_time: '20:00')
    )
    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    ids = JSON.parse(response.body)['games'].map { |g| g['id'] }
    assert_includes ids, @game.id
    assert_not_includes ids, entfaellt.id
  end

  test 'GET /public/secretary mit gültigem Token liefert 200 und created_by als fullname-String' do
    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal 'Max Mustermann', body['created_by'],
                 'created_by muss user.fullname sein (Regression: zuvor wurde user.name aufgerufen → NoMethodError → 500)'
    assert_equal @game_day.id, body.dig('game_day', 'id')
    assert_kind_of Array, body['games']
    assert_kind_of Hash, body['license_lists']
  end

  test 'GET /public/secretary liefert league_id und Verbands-Slug für den Link zur Spielseite' do
    # Kurzname mit Punkt und Leerzeichen: nur so ist der Test trennscharf,
    # denn slug ("1-fbl") weicht hier von short_name.downcase ("1. fbl") ab.
    @go.update!(short_name: '1. FBL', path: nil)
    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    game_day = JSON.parse(response.body)['game_day']
    assert_equal @league.id, game_day['league_id']
    assert_equal '1-fbl', game_day['game_operation_slug']
  end

  test 'GET /public/secretary liefert valid_until je Lizenz mit aus' do
    player = create(:player, with_licenses: [{ team: @home, status: License::APPROVED }])
    player.licenses.first['valid_until'] = '2026-07-31'
    player.save!

    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    entry = JSON.parse(response.body).dig('license_lists', @home.id.to_s, 'players').first
    assert_equal '2026-07-31', entry['valid_until']
  end

  test 'GET /public/secretary sortiert die Lizenzliste nach Nachnamen' do
    %w[Zander Abele Mueller].each_with_index do |last_name, i|
      create(:player, first_name: %w[Anton Xaver Berta][i], last_name:,
                      with_licenses: [{ team: @home, status: License::APPROVED }])
    end
    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    names = JSON.parse(response.body).dig('license_lists', @home.id.to_s, 'players').map { |p| p['name'] }
    assert_equal ['Xaver Abele', 'Berta Mueller', 'Anton Zander'], names
  end

  test 'GET /public/secretary sortiert Umlaute nicht ans Ende' do
    [%w[Anna Ötztaler], %w[Bea Zander], %w[Cem Ahrens]].each do |first_name, last_name|
      create(:player, first_name:, last_name:,
                      with_licenses: [{ team: @home, status: License::APPROVED }])
    end
    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    names = JSON.parse(response.body).dig('license_lists', @home.id.to_s, 'players').map { |p| p['name'] }
    assert_equal ['Cem Ahrens', 'Anna Ötztaler', 'Bea Zander'], names
  end

  test 'GET /public/secretary nennt je Lizenzliste die Liga des Spieltags' do
    other_league = League.create!(game_operation: @go, name: 'U13', season_id: '1', table_modus: 'classic')
    other_day = GameDay.create!(league: other_league, arena: @arena, club: @club, number: 1,
                                date: '2026-01-01')
    u13_home = Team.create!(league: other_league, club: @club, name: 'U13 Heim')
    u13_guest = Team.create!(league: other_league, club: @club, name: 'U13 Gast')
    Game.create!(game_day: other_day, home_team: u13_home, guest_team: u13_guest)

    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day, other_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    lists = JSON.parse(response.body)['license_lists']
    assert_equal 'Testliga', lists[@home.id.to_s]['league_name']
    assert_equal @league.id, lists[@home.id.to_s]['league_id']
    assert_equal 'U13', lists[u13_home.id.to_s]['league_name']
    assert_equal other_league.id, lists[u13_home.id.to_s]['league_id']
  end

  test 'GET /public/secretary nennt die Liga des Spieltags, nicht die Stammliga der Mannschaft' do
    # Pokalspiel in derselben Halle: Die Mannschaft ist in der Testliga
    # beheimatet, tritt hier aber im Pokal an.
    cup = League.create!(game_operation: @go, name: 'Pokal', season_id: '1', table_modus: 'classic')
    cup_day = GameDay.create!(league: cup, arena: @arena, club: @club, number: 1, date: '2026-01-02')
    Game.create!(game_day: cup_day, home_team: @home, guest_team: @guest)

    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [cup_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    assert_equal @league.id, @home.league_id
    assert_equal 'Pokal', JSON.parse(response.body).dig('license_lists', @home.id.to_s, 'league_name')
  end

  # Zwei Ligen am selben Tag in derselben Halle: Die Mannschaft gehoert unter
  # BEIDE Ueberschriften. Mit nur einer Liga fehlte ihre Lizenzliste unter der
  # zweiten vollstaendig, und das Sekretariat des zweiten Spiels suchte sie dort
  # vergeblich -- in der flachen Liste vorher war sie wenigstens auffindbar.
  test 'GET /public/secretary nennt alle Ligen einer Mannschaft des Tages' do
    cup = League.create!(game_operation: @go, name: 'Pokal', season_id: '1', table_modus: 'classic')
    cup_day = GameDay.create!(league: cup, arena: @arena, club: @club, number: 1, date: '2026-01-01')
    Game.create!(game_day: cup_day, home_team: @home, guest_team: @guest, start_time: '14:00')

    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day, cup_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    eintrag = JSON.parse(response.body).dig('license_lists', @home.id.to_s)
    namen = eintrag['leagues'].map { |l| l['name'] }
    assert_includes namen, 'Testliga'
    assert_includes namen, 'Pokal'
    # league_id bleibt abwaertskompatibel die erste der Ligen, damit aeltere
    # Leser der Antwort weiter etwas Sinnvolles bekommen.
    assert_equal eintrag['leagues'].first['id'], eintrag['league_id']
  end

  # Der Normalfall bleibt eine einzige Liga, und die steht auch in `leagues`.
  test 'GET /public/secretary fuehrt auch bei einer Liga die Liste leagues' do
    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :success
    eintrag = JSON.parse(response.body).dig('license_lists', @home.id.to_s)
    assert_equal([@league.id], eintrag['leagues'].map { |l| l['id'] })
  end

  test 'GET /public/secretary ohne Token liefert 400' do
    get '/api/v2/public/secretary'
    assert_response :bad_request
    assert_equal 'Kein Token angegeben.', JSON.parse(response.body)['message']
  end

  test 'GET /public/secretary mit ungültigem Token liefert 410' do
    get '/api/v2/public/secretary', params: { token: 'nicht_existierender_token' }
    assert_response :gone
    assert_equal 'Dieser Link ist ungültig oder abgelaufen.', JSON.parse(response.body)['message']
  end

  test 'GET /public/secretary mit abgelaufenem Token liefert 410' do
    _link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)
    GameDaySecretaryLink.covering([@game_day.id]).first.update_column(:expires_at, 1.hour.ago)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :gone
  end

  # Ein vorab ausgedruckter Zugang (Feedback #70) wird gern gleich
  # ausprobiert. „Ungültig" hieße, sich einen neuen geben zu lassen, und der
  # entwertet den gedruckten. Deshalb 403 mit dem Beginn statt 410.
  test 'GET /public/secretary vor dem Fenster sagt, ab wann der Link gilt' do
    @game_day.update!(date: 10.days.from_now.to_date.iso8601)
    link, raw_token = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    get '/api/v2/public/secretary', params: { token: raw_token }

    assert_response :forbidden
    body = JSON.parse(response.body)
    assert_equal link.valid_from.iso8601, body['valid_from']
    assert_match(/\ADieser Zugang gilt erst ab \d{2}\.\d{2}\.\d{4}, \d{2}:\d{2} Uhr\.\z/, body['message'])
    assert_nil body['games'], 'vor dem Fenster darf nichts vom Spieltag herausgehen'
  end

  test 'POST /public/secretary/redeem vor dem Fenster sagt, ab wann der Code gilt' do
    @game_day.update!(date: 10.days.from_now.to_date.iso8601)
    link, _raw_token, raw_code = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    post '/api/v2/public/secretary/redeem', params: { code: raw_code }

    assert_response :forbidden
    body = JSON.parse(response.body)
    assert_equal link.valid_from.iso8601, body['valid_from']
    assert_nil body['token']
  end

  # --- Kurzcode --------------------------------------------------------------
  #
  # Am Spieltisch steht ein Vereinsrechner ohne Benutzerkonto. Der Link kommt
  # dort nicht an, er wird abgetippt -- und 43 Zeichen tippt niemand ab.

  test 'POST /public/secretary/redeem tauscht den Code gegen einen brauchbaren Token' do
    _link, _raw_token, raw_code = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)

    post '/api/v2/public/secretary/redeem', params: { code: raw_code }

    assert_response :success
    token = JSON.parse(response.body)['token']

    get '/api/v2/public/secretary', params: { token: token }

    assert_response :success
    assert_equal @game_day.id, JSON.parse(response.body).dig('game_day', 'id')
  end

  test 'POST /public/secretary/redeem nimmt den Code so an, wie er abgetippt wird' do
    _link, _raw_token, raw_code = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)
    typed = "#{raw_code[0, 4]}-#{raw_code[4, 4]}".downcase

    post '/api/v2/public/secretary/redeem', params: { code: typed }

    assert_response :success
  end

  test 'POST /public/secretary/redeem meldet einen unbekannten Code als ungueltig' do
    post '/api/v2/public/secretary/redeem', params: { code: '2345ABCD' }

    assert_response :gone
    assert_equal 'Dieser Code ist ungültig oder abgelaufen.', JSON.parse(response.body)['message']
  end

  test 'POST /public/secretary/redeem meldet einen abgelaufenen Code als ungueltig' do
    link, _raw_token, raw_code = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)
    link.update!(expires_at: 1.minute.ago)

    post '/api/v2/public/secretary/redeem', params: { code: raw_code }

    assert_response :gone
  end

  # Fehlendes Feld ist ein kaputter Aufruf, kein falscher Code. Genauso
  # unterscheidet `show` es beim Token.
  test 'POST /public/secretary/redeem meldet ein fehlendes Feld getrennt' do
    post '/api/v2/public/secretary/redeem', params: { code: '' }

    assert_response :bad_request
    assert_equal 'Kein Code angegeben.', JSON.parse(response.body)['message']

    post '/api/v2/public/secretary/redeem'

    assert_response :bad_request
  end

  # Sonst nimmt redeem den Code an und die Folgeseite meldet eine Sekunde
  # spaeter das Gegenteil.
  test 'POST /public/secretary/redeem weist einen Code ohne Spieltage ab' do
    link, _raw_token, raw_code = GameDaySecretaryLink.generate!(game_days: [@game_day], created_by: @user)
    link.game_day_secretary_link_game_days.delete_all

    post '/api/v2/public/secretary/redeem', params: { code: raw_code }

    assert_response :gone
  end
end
