require 'test_helper'

# Fristen #1062 Teil B: Ende der Lizenzierung (FD und LV), Tauschfrist am
# Eingangsdatum des Formulars, FD-Runden mit LV-Lizenzen samt Freigabe durch
# die SBK FD, Freigabe für den FD-Spielbetrieb, Antragsschluss vor dem Spieltag
# und Express-Schluss. Saison 18 = 2025/26, die Termine liegen also in 2026.
class LicenseDeadlinesPartBTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting, current_season_id: '18')
    Setting.flush_current_cache
    @fd = create(:game_operation, :national)
    @lv = create(:game_operation)
    @club = create(:club, game_operation: @lv)
    @club_b = create(:club, game_operation: @lv)
    @fbl = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '2fbl')
    @rl = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl')
    @vl = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'vl')
    @team_fd = create(:team, league: @fbl, club: @club)
    @team_lv = create(:team, league: @rl, club: @club)
    @team_vl = create(:team, league: @vl, club: @club_b)
    @admin = create(:user, :admin)
    @sbk_fd = create(:user, :sbk_scoped, game_operation_id: @fd.id)
    @sbk_lv = create(:user, :sbk_scoped, game_operation_id: @lv.id)
  end

  def login_as(user)
    post '/api/v2/logout' if @logged_in
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
    @logged_in = true
  end

  def request_license(player, team, express: false)
    post "/api/v2/user/players/#{player.id}/request_license",
         params: { team_id: team.id, express: }, as: :json
  end

  def lic(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def club_player(club = @club)
    create(:player, clubs: [{ 'club_id' => club.id, 'home_club' => true, 'created_at' => 1.year.ago.iso8601 }])
  end

  # --- Ende der Lizenzierung --------------------------------------------------

  test 'FD-Spielbetrieb: Antrag bis 28.02., danach nur Admin' do
    player = club_player
    login_as(@sbk_fd)
    travel_to(Time.find_zone('Europe/Berlin').local(2026, 3, 1, 0, 30)) do
      request_license(player, @team_fd)
      assert_response :unprocessable_entity
      assert_match(/endete am 28\.02\. \(SPO § 2\)/, response.parsed_body['message'])

      login_as(@admin)
      request_license(player, @team_fd)
      assert_response :success
    end
  end

  test 'FD-Spielbetrieb: Antrag am 28.02. 23:30 Uhr deutscher Zeit ist rechtzeitig' do
    player = club_player
    login_as(@sbk_fd)
    travel_to(Time.find_zone('Europe/Berlin').local(2026, 2, 28, 23, 30)) do
      request_license(player, @team_fd)
      assert_response :success
    end
  end

  test 'Landesverband: ohne Wert keine Frist, mit Wert nach Frist abgewiesen' do
    player = club_player
    login_as(@sbk_lv)
    travel_to(Time.zone.local(2026, 3, 15, 12)) do
      request_license(player, @team_lv)
      assert_response :success

      @lv.state_association.update!(license_deadline: '03-10')
      other = club_player
      request_license(other, @team_lv)
      assert_response :unprocessable_entity
      assert_match(/10\.03\./, response.parsed_body['message'])
    end
  end

  test 'Landesverband: Wert MM-TT, sonst ungültig' do
    sa = @lv.state_association
    sa.license_deadline = '31.03.'
    assert_not sa.valid?
    sa.license_deadline = '04-31'
    assert_not sa.valid?, 'Format passt, Tag gibt es nicht'
    assert_includes sa.errors[:license_deadline], 'ist kein gültiger Tag'
    sa.license_deadline = '02-29'
    assert sa.valid?, '29.02. bleibt erlaubt'
    sa.license_deadline = ''
    assert sa.valid?
    assert_nil sa.license_deadline

    sa.license_request_cutoff = 'Mi 23:59'
    assert_not sa.valid?
    sa.license_request_cutoff = '3-23:59'
    sa.express_request_cutoff = '24 Stunden'
    assert_not sa.valid?
    %w[5-12:00 24h].each do |value|
      sa.express_request_cutoff = value
      assert sa.valid?, value
    end
    sa.express_request_cutoff = ''
    sa.valid?
    assert_nil sa.express_request_cutoff, 'leer = bis Spielbeginn'
  end

  # --- Tauschfrist am Eingangsdatum ---------------------------------------------

  test 'Tausch durch die SBK nur mit Eingangsdatum, gemessen an der Tauschfrist' do
    travel_to(Time.zone.local(2026, 2, 20, 12))
    player = create(:player, with_licenses: [{ team: @team_lv }, { team: @team_vl, status: License::REQUESTED }])
    login_as(@sbk_lv)
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, @team_vl)['id'], license_status_id: License::APPROVED,
                   gf_role: 'zweitlizenz' }, as: :json
    assert_response :success

    travel_to(Time.zone.local(2026, 3, 2, 12))
    login_as(@sbk_lv)
    swap = lambda do |date|
      post "/api/v2/admin/players/#{player.id}/set_gf_license_role",
           params: { license_id: lic(player, @team_vl)['id'], gf_role: 'erstlizenz',
                     swap_form_received_on: date }.compact, as: :json
    end
    swap.call(nil)
    assert_response :unprocessable_entity
    assert_match(/Eingangsdatum/, response.parsed_body['message'])
    swap.call('2026-03-01')
    assert_response :unprocessable_entity
    assert_match(/nach der Tauschfrist/, response.parsed_body['message'])
    swap.call('2026-02-25')
    assert_response :success
    assert_equal '2026-02-25', GfLicensePairEvent.find_by(kind: 'swap').data['form_received_on']
  ensure
    travel_back
  end

  # --- Spielberechtigung --------------------------------------------------------

  test 'FD-Runde mit LV-Lizenzen: Antrag nach dem 28.02. → Hinweis, SBK FD erteilt die Spielberechtigung' do
    relegation = create(:league, game_operation: @fd, league_modus: 'playoff', league_class_id: '2fbl',
                                 continuation_type: 'relegation', league_ids_preround: [@rl.id])
    @team_lv.update_columns(cup_leagues: [relegation.id])
    late = create(:player, with_licenses: [{ team: @team_lv, created_at: '2026-03-10T10:00:00+01:00' }])
    early = create(:player, with_licenses: [{ team: @team_lv, created_at: '2026-02-10T10:00:00+01:00' }])

    result = GfPlayability.check(late, lic(late, @team_lv), relegation, @team_lv)
    assert_equal 'fd_round_late', result.code
    assert_equal 'nach dem 28.02. beantragt – Spielberechtigung durch SBK FD', result.message
    assert_nil GfPlayability.check(early, lic(early, @team_lv), relegation, @team_lv)
    assert_nil GfPlayability.check(late, lic(late, @team_lv), @rl, @team_lv), 'in der LV-Liga normal'

    login_as(@sbk_lv)
    post "/api/v2/admin/leagues/#{relegation.id}/eligibility_grants", params: { player_id: late.id, reason: 'x' },
                                                                         as: :json
    assert_response :forbidden
    # Lesen ohne 403: Die Liga-Lizenzliste fragt das für jede Liga ab.
    get "/api/v2/admin/leagues/#{@rl.id}/eligibility_grants"
    assert_response :success
    assert_equal({ 'may_grant' => false, 'grants' => [] }, response.parsed_body)

    login_as(@sbk_fd)
    post "/api/v2/admin/leagues/#{relegation.id}/eligibility_grants", params: { player_id: late.id, reason: '' },
                                                                         as: :json
    assert_response :unprocessable_entity
    post "/api/v2/admin/leagues/#{relegation.id}/eligibility_grants",
         params: { player_id: late.id, reason: 'Nachlizenzierung nach § 23.9' }, as: :json
    assert_response :created
    assert_nil GfPlayability.check(late, lic(late, @team_lv), relegation, @team_lv)

    get "/api/v2/admin/leagues/#{relegation.id}/eligibility_grants"
    assert response.parsed_body['may_grant']
    grants = response.parsed_body['grants']
    assert_equal(['Nachlizenzierung nach § 23.9'], grants.map { |g| g['reason'] })
    delete "/api/v2/admin/leagues/#{relegation.id}/eligibility_grants/#{grants.first['id']}"
    assert_response :success
    assert_equal 'fd_round_late', GfPlayability.check(late, lic(late, @team_lv), relegation, @team_lv).code
  end

  test 'Freigabe nach dem 15.01. beantragt: im FD-Spielbetrieb nicht spielberechtigt, im LV normal' do
    player = create(:player, with_licenses: [{ team: @team_fd }, { team: @team_vl }])
    release = TransferRequest.new(player_id: player.id, requesting_club_id: @club.id, former_club_id: @club_b.id,
                                  status: 'approved', created_by: @admin.id, season_id: 18, request_type: 'release')
    release.save!(validate: false)
    release.update_columns(created_at: Time.find_zone('Europe/Berlin').local(2026, 1, 16, 9))

    result = GfPlayability.check(player, lic(player, @team_fd), @fbl, @team_fd)
    assert_equal 'release_late', result.code
    assert_nil GfPlayability.check(player, lic(player, @team_vl), @vl, @team_vl)

    release.update_columns(created_at: Time.find_zone('Europe/Berlin').local(2026, 1, 15, 22))
    assert_nil GfPlayability.check(player, lic(player, @team_fd), @fbl, @team_fd)
  end

  test 'späte Freigabe an den SG-Partner: Lizenz am SG-Team des Stammvereins bleibt spielberechtigt' do
    sg = create(:team, league: @fbl, club: @club, syndicate: true, syndicate_clubs: [@club_b.id])
    player = create(:player, clubs: [{ 'club_id' => @club.id, 'home_club' => true }], with_licenses: [{ team: sg }])
    release = TransferRequest.new(player_id: player.id, requesting_club_id: @club_b.id, former_club_id: @club.id,
                                  status: 'approved', created_by: @admin.id, season_id: 18, request_type: 'release')
    release.save!(validate: false)
    release.update_columns(created_at: Time.find_zone('Europe/Berlin').local(2026, 1, 16, 9))

    assert_nil GfPlayability.check(player, lic(player, sg), @fbl, sg)
  end

  test 'Express gestrichen: Antrag bleibt bis zum Express-Schluss rechtzeitig' do
    at = GfPlayability.end_of_game_day('2026-03-14')
    waived = create(:player, with_licenses: [{ team: @team_fd, created_at: '2026-03-13T11:00:00+01:00' }])
    waived.licenses.first['express'] = false
    waived.licenses.first['history'] << { 'license_status_id' => License::APPROVED, License::EXPRESS_WAIVED_KEY => true,
                                          'created_at' => '2026-03-13T12:30:00+01:00' }

    assert_nil GfPlayability.check(waived, waived.licenses.first, @fbl, @team_fd, at:)
  end

  test 'Antragsschluss: nach Mittwoch 23:59 Uhr nicht rechtzeitig, Express bis Freitag 12:00 Uhr schon' do
    # Spieltag Samstag 14.03.2026
    at = GfPlayability.end_of_game_day('2026-03-14')
    on_time = create(:player, with_licenses: [{ team: @team_fd, created_at: '2026-03-11T23:00:00+01:00' }])
    late = create(:player, with_licenses: [{ team: @team_fd, created_at: '2026-03-12T08:00:00+01:00' }])
    express = create(:player, with_licenses: [{ team: @team_fd, created_at: '2026-03-13T11:00:00+01:00' }])
    express.licenses.first['express'] = true

    assert_nil GfPlayability.check(on_time, lic(on_time, @team_fd), @fbl, @team_fd, at:)
    result = GfPlayability.check(late, lic(late, @team_fd), @fbl, @team_fd, at:)
    assert_equal 'request_after_cutoff', result.code
    assert_match(/Mi 23:59 Uhr/, result.message)
    assert_nil GfPlayability.check(express, express.licenses.first, @fbl, @team_fd, at:)
    assert_nil GfPlayability.check(late, lic(late, @team_fd), @fbl, @team_fd), 'ohne Spieltag kein Hinweis'

    lv_player = create(:player, with_licenses: [{ team: @team_lv, created_at: '2026-03-12T08:00:00+01:00' }])
    assert_nil GfPlayability.check(lv_player, lic(lv_player, @team_lv), @rl, @team_lv, at:), 'LV ohne Einstellung'
    @lv.state_association.update!(license_request_cutoff: '4-18:00')
    result = GfPlayability.check(lv_player, lic(lv_player, @team_lv), @rl, @team_lv, at:)
    assert_nil result, 'LV-Wert Do 18:00: Antrag Do 08:00 ist rechtzeitig'
    @lv.state_association.update!(license_request_cutoff: '3-23:59')
    result = GfPlayability.check(lv_player, lic(lv_player, @team_lv), @rl, @team_lv, at:)
    assert_equal 'request_after_cutoff', result.code
    assert_match(/Mi 23:59 Uhr/, result.message)
  end

  test 'Landesverband: Express ohne Wert bis Spielbeginn, mit Stunden vor Spielbeginn' do
    @lv.state_association.update!(license_request_cutoff: '3-23:59')
    day = create(:game_day, league: @rl, date: '2026-03-14')
    create(:game, game_day: day, home_team: @team_lv, guest_team: create(:team, league: @rl), start_time: '14:00')
    at = GfPlayability.end_of_game_day('2026-03-14')
    express = create(:player, with_licenses: [{ team: @team_lv, created_at: '2026-03-14T11:00:00+01:00' }])
    express.licenses.first['express'] = true
    normal = create(:player, with_licenses: [{ team: @team_lv, created_at: '2026-03-14T11:00:00+01:00' }])

    assert_nil GfPlayability.check(express, express.licenses.first, @rl, @team_lv, at:), 'Express bis Spielbeginn'
    assert_equal 'request_after_cutoff', GfPlayability.check(normal, lic(normal, @team_lv), @rl, @team_lv, at:).code

    @lv.state_association.update!(express_request_cutoff: '6h')
    assert_equal 'request_after_cutoff',
                 GfPlayability.check(express, express.licenses.first, @rl, @team_lv, at:).code,
                 'Express 11:00 Uhr, Schluss 6 Stunden vor 14:00 Uhr'
  end

  test 'Landesverband ohne Express-Schluss: Expressantrag bis kurz vor dem Spiel möglich' do
    sa = @lv.state_association
    sa.update!(express_license_enabled: true, sbk_email: 'sbk-lv@example.org')
    day = create(:game_day, league: @rl, date: '2026-02-14')
    create(:game, game_day: day, home_team: @team_lv, guest_team: create(:team, league: @rl), start_time: '14:00')
    login_as(@sbk_lv)
    travel_to(Time.find_zone('Europe/Berlin').local(2026, 2, 14, 13, 30)) do
      request_license(club_player, @team_lv, express: true)
      assert_response :success

      get "/api/v2/user/team/#{@team_lv.id}/licenses"
      cutoff = response.parsed_body['license_request_cutoff']
      assert_nil cutoff['cutoff'], 'LV ohne Antragsschluss'
      assert_equal 'bis Spielbeginn', cutoff['express_text']
      assert_not cutoff['after_express_cutoff']
    end

    sa.update!(express_request_cutoff: '5-12:00')
    travel_to(Time.find_zone('Europe/Berlin').local(2026, 2, 14, 9)) do
      login_as(@sbk_lv)
      player = club_player
      request_license(player, @team_lv, express: true)
      assert_response :unprocessable_entity
      assert_match(/Bitte als normalen Antrag stellen/, response.parsed_body['message'])

      request_license(player, @team_lv)
      assert_response :success, 'als normaler Antrag geht er weiter'
    end
  end

  test 'Express nach Freitag 12:00 Uhr vor dem nächsten Spieltag abgewiesen, Antragsformular nennt die Fristen' do
    day = create(:game_day, league: @fbl, date: '2026-02-14')
    create(:game, game_day: day, home_team: @team_fd, guest_team: create(:team, league: @fbl))
    player = club_player
    login_as(@sbk_fd)
    @fd.state_association.update!(express_license_enabled: true, sbk_email: 'sbk-fd@example.org')
    travel_to(Time.find_zone('Europe/Berlin').local(2026, 2, 13, 13)) do
      request_license(player, @team_fd, express: true)
      assert_response :unprocessable_entity
      assert_match(/Expressantrag für den Spieltag am 14\.02\.2026/, response.parsed_body['message'])

      get "/api/v2/user/team/#{@team_fd.id}/licenses"
      assert_response :success
      cutoff = response.parsed_body['license_request_cutoff']
      assert_equal '2026-02-14', cutoff['game_date']
      assert cutoff['after_cutoff']
      assert cutoff['after_express_cutoff']
      assert cutoff['express_locked']
      assert_equal '2026-02-28', response.parsed_body['license_period_end']['date']

      login_as(@admin)
      get "/api/v2/user/team/#{@team_fd.id}/licenses"
      assert_not response.parsed_body['license_request_cutoff']['express_locked'], 'Admin darf Express'
    end
  end

  # --- Festlegungen 23.12.2026 --------------------------------------------------

  test 'Express-Schluss liegt nie vor dem Antragsschluss (Spiel am Freitag)' do
    rules = LicenseRequestCutoffs.rules(@fbl)
    cutoff = LicenseRequestCutoffs.express_cutoff(rules, Date.new(2026, 3, 13), nil)
    assert_equal Time.find_zone('Europe/Berlin').local(2026, 3, 11, 23, 59, 59).to_i, cutoff.to_i,
                 'statt Freitag der Vorwoche der Antragsschluss Mi 23:59'
    saturday = LicenseRequestCutoffs.express_cutoff(rules, Date.new(2026, 3, 14), nil)
    assert_equal Time.find_zone('Europe/Berlin').local(2026, 3, 13, 12, 0, 59).to_i, saturday.to_i
  end

  test 'FD: Express-Schluss „bis Spielbeginn“ einstellbar' do
    setting = Setting.current
    setting.update!(deadlines: { 'express_request_cutoff' => Setting::UNTIL_GAME_START })
    Setting.flush_current_cache
    rules = LicenseRequestCutoffs.rules(@fbl)
    assert_nil rules.express
    assert_equal 'bis Spielbeginn', LicenseRequestCutoffs.express_text(rules)
    start = Time.find_zone('Europe/Berlin').local(2026, 3, 14, 15)
    assert_equal start, LicenseRequestCutoffs.express_cutoff(rules, start.to_date, start)
    ohne_uhrzeit = LicenseRequestCutoffs.express_cutoff(rules, start.to_date, nil)
    assert_equal start.end_of_day.to_i, ohne_uhrzeit.to_i, 'ohne Anstoßzeit bis Ende des Spieltags'
  end

  test 'Neues Team in einer FD-Fortführung: nach dem 28.02. keine Absage, Spielberechtigung durch SBK FD' do
    relegation = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '1fbl',
                                 continuation_type: 'relegation', league_ids_preround: [@fbl.id])
    team_new = create(:team, league: relegation, club: @club)
    player = club_player
    login_as(@sbk_fd)
    travel_to(Time.find_zone('Europe/Berlin').local(2026, 3, 10, 10)) do
      request_license(player, team_new)
      assert_response :success
    end
    late = create(:player, with_licenses: [{ team: team_new, created_at: '2026-03-10T10:00:00+01:00' }])
    assert_equal 'fd_round_late', GfPlayability.check(late, lic(late, team_new), relegation, team_new).code
  end

  test 'Neues Team in mehrstufiger FD-Fortführung: Hinweis auch in der nächsten Stufe' do
    stufe1 = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '1fbl',
                             continuation_type: 'relegation', league_ids_preround: [@fbl.id])
    stufe2 = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '1fbl',
                             continuation_type: 'relegation', league_ids_preround: [stufe1.id])
    team_new = create(:team, league: stufe1, club: @club)
    late = create(:player, with_licenses: [{ team: team_new, created_at: '2026-03-10T10:00:00+01:00' }])
    assert_equal 'fd_round_late', GfPlayability.check(late, lic(late, team_new), stufe2, team_new).code
  end

  test 'Wieder einstellen: erste Beantragung vor dem 28.02. zählt, Express-Schluss gilt' do
    day = create(:game_day, league: @fbl, date: '2026-03-14')
    create(:game, game_day: day, home_team: @team_fd, guest_team: create(:team, league: @fbl))
    @fd.state_association.update!(express_license_enabled: true, sbk_email: 'sbk-fd@example.org')
    player = create(:player, clubs: [{ 'club_id' => @club.id, 'home_club' => true, 'created_at' => 1.year.ago.iso8601 }],
                             with_licenses: [{ team: @team_fd, status: License::WITHDRAWN,
                                               created_at: '2026-02-10T10:00:00+01:00' }])
    login_as(@sbk_fd)
    travel_to(Time.find_zone('Europe/Berlin').local(2026, 3, 13, 13)) do
      post "/api/v2/user/players/#{player.id}/reenable_license_request",
           params: { license_id: lic(player, @team_fd)['id'], express: true }, as: :json
      assert_response :unprocessable_entity
      assert_match(/Expressantrag für den Spieltag/, response.parsed_body['message'])

      post "/api/v2/user/players/#{player.id}/reenable_license_request",
           params: { license_id: lic(player, @team_fd)['id'] }, as: :json
      assert_response :success
      assert_equal License::REQUESTED, License.current_status_id(lic(player, @team_fd))
    end
  end

  test 'Wieder einstellen durch einen fremden Verein: 403 vor der Fristprüfung' do
    player = create(:player, clubs: [{ 'club_id' => @club.id, 'home_club' => true, 'created_at' => 1.year.ago.iso8601 }],
                             with_licenses: [{ team: @team_fd, status: License::WITHDRAWN,
                                               created_at: '2026-02-10T10:00:00+01:00' }])
    login_as(create(:user, :vm, club_id: @club_b.id))
    travel_to(Time.find_zone('Europe/Berlin').local(2026, 3, 13, 13)) do
      post "/api/v2/user/players/#{player.id}/reenable_license_request",
           params: { license_id: lic(player, @team_fd)['id'], express: true }, as: :json
    end
    assert_response :forbidden
    assert_equal License::WITHDRAWN, License.current_status_id(lic(player, @team_fd))
  end

  # --- Einstellungen ----------------------------------------------------------

  test 'Wochentag und Uhrzeit: Vorgabe, Rechnung und Prüfung' do
    cutoff = Setting.cutoff_before('license_request_cutoff', Date.new(2026, 3, 14))
    assert_equal Time.find_zone('Europe/Berlin').local(2026, 3, 11, 23, 59, 59).to_i, cutoff.to_i
    wednesday_game = Setting.cutoff_before('license_request_cutoff', Date.new(2026, 3, 11))
    assert_equal Date.new(2026, 3, 4), wednesday_game.to_date, 'Spieltag am Mittwoch: Vorwoche'

    setting = Setting.current
    setting.deadlines = { 'license_request_cutoff' => '8-25:00' }
    assert_not setting.valid?
    setting.deadlines = { 'license_request_cutoff' => '4-18:00' }
    assert setting.valid?
  end
end
