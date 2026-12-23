require 'test_helper'

# Korrektur einer falschen Erst-/Zweitlizenz-Zuordnung (#1061): Begründung,
# Frist (erster Einsatz, höchstens 14 Tage), Zuständigkeit inkl. SBK der
# Erstzuordnung, eine Korrektur je Saison, nachträgliche Kennzeichnung eines
# Tauschs durch den Admin, Mails.
class GfRoleCorrectionTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    create(:setting, current_season_id: '18')
    Setting.flush_current_cache
    @lv = create(:game_operation)
    @fd = create(:game_operation, :national)
    @club_a = create(:club, game_operation: @lv)
    @club_b = create(:club, game_operation: @lv)
    @rl = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl', season_id: '18')
    @vl = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'vl', season_id: '18')
    @fbl = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '1fbl', season_id: '18')
    @team_a = create(:team, league: @rl, club: @club_a)
    @team_b = create(:team, league: @vl, club: @club_b)
    @team_fd = create(:team, league: @fbl, club: @club_b)
    @admin = create(:user, :admin)
    @sbk_lv = create(:user, :sbk_scoped, game_operation_id: @lv.id)
    @sbk_fd = create(:user, :sbk_scoped, game_operation_id: @fd.id)
  end

  def login_as(user)
    post '/api/v2/logout' if @logged_in
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
    @logged_in = true
  end

  def lic(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def approve(player, team, gf_role: nil)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, team)['id'], license_status_id: License::APPROVED, gf_role: }.compact,
         as: :json
    assert_response :success
  end

  def swap(player, team, role)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/set_gf_license_role",
         params: { license_id: lic(player, team)['id'], gf_role: role,
                   swap_form_received_on: Setting.berlin_today.iso8601 }, as: :json
  end

  def correct(player, team, role, reason: 'bei der Erteilung vertauscht')
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/set_gf_license_role",
         params: { license_id: lic(player, team)['id'], gf_role: role, correction: true, reason: }.compact,
         as: :json
  end

  def reclassify(player, entry_id, reason: 'laut SBK Fehleingabe')
    travel 1.second
    patch "/api/v2/admin/players/#{player.id}/gf_events/#{entry_id}/reclassify", params: { reason: }, as: :json
  end

  # RL (Erst) und VL (Zweit) im selben LV, erteilt durch die LV-SBK.
  def lv_pair
    player = create(:player, with_licenses: [{ team: @team_a }, { team: @team_b, status: License::REQUESTED }])
    login_as(@sbk_lv)
    approve(player, @team_b, gf_role: 'zweitlizenz')
    player
  end

  def play(player, team, date:, time: '15:00', **attrs)
    day = create(:game_day, league: team.league, date:)
    other = create(:team, league: team.league, club: create(:club, game_operation: team.league.game_operation))
    create(:game, game_day: day, home_team: team, guest_team: other, start_time: time,
                  players: { 'home' => [{ 'player_id' => player.id }], 'guest' => [] }, **attrs)
  end

  def profile_gf(player, team)
    login_as(@admin)
    get "/api/v2/admin/players/#{player.id}"
    assert_response :success
    lic_json = response.parsed_body['licenses'].find { |l| l['team_id'].to_i == team.id }
    lic_json['gf']
  end

  test 'Korrektur braucht eine Begründung, zählt nicht als Tausch, danach ist ein Tausch möglich' do
    travel_to(Time.zone.local(2025, 12, 1, 12)) do
      player = lv_pair
      correct(player, @team_b, 'erstlizenz', reason: ' ')
      assert_response :unprocessable_entity
      assert_match(/Begründung/, response.parsed_body['message'])

      correct(player, @team_b, 'erstlizenz')
      assert_response :success
      assert_equal 'erstlizenz', lic(player, @team_b)['gf_role']
      assert_equal 'zweitlizenz', lic(player, @team_a)['gf_role']
      assert_equal 'correction', lic(player, @team_b)['gf_role_history'].last['source']
      assert_equal 'bei der Erteilung vertauscht', lic(player, @team_b)['gf_role_history'].last['reason']
      assert lic(player, @team_a)['gf_role_history'].last['correction']
      assert_equal 0, GfLicensePair.swap_count(player.id, 18, false)

      swap(player, @team_a, 'erstlizenz')
      assert_response :success, 'eine Korrektur verbraucht den Tausch nicht'
      assert_equal 1, GfLicensePair.swap_count(player.id, 18, false)

      swap(player, @team_b, 'erstlizenz')
      assert_response :unprocessable_entity, 'zweiter Tausch nur Admin'
    end
  end

  test 'Frist: nach 14 Tagen nur Admin, Tauschfrist gilt nicht' do
    player = nil
    travel_to(Time.zone.local(2026, 2, 20, 12)) { player = lv_pair }
    travel_to(Time.zone.local(2026, 3, 1, 12)) do
      login_as(@sbk_lv)
      correct(player, @team_b, 'erstlizenz')
      assert_response :success, 'Korrektur am 01.03. innerhalb der Frist'
    end

    other = nil
    travel_to(Time.zone.local(2026, 1, 1, 12)) { other = lv_pair }
    travel_to(Time.zone.local(2026, 1, 16, 12)) do
      login_as(@sbk_lv)
      correct(other, @team_b, 'erstlizenz')
      assert_response :unprocessable_entity
      assert_match(/Frist abgelaufen am 15\.01\.2026/, response.parsed_body['message'])

      login_as(@admin)
      correct(other, @team_b, 'erstlizenz')
      assert_response :success
    end
  end

  test 'Frist endet mit dem ersten gespielten Spiel, nicht mit Aufstellung oder ungespieltem Spiel' do
    travel_to(Time.zone.local(2026, 1, 10, 12)) do
      player = lv_pair
      play(player, @team_a, date: '2026-01-10', time: '18:00') # heute, noch nicht gespielt
      play(player, @team_a, date: '2026-01-09', ended: true)   # vor der Zuordnung
      correct(player, @team_b, 'erstlizenz')
      assert_response :success
    end

    travel_to(Time.zone.local(2026, 1, 10, 12)) do
      player = lv_pair
      # Am selben Tag vor der Zuordnung gespielt: zählt nicht.
      play(player, @team_b, date: '2026-01-10', time: '11:00', ended: true)
      correct(player, @team_b, 'erstlizenz')
      assert_response :success
    end
  end

  test 'Einsatz nach der Zuordnung beendet die Frist, auch mit einer Kopie' do
    player = nil
    travel_to(Time.zone.local(2026, 1, 3, 12)) { player = lv_pair }
    playoff = create(:league, game_operation: @lv, league_modus: 'playoff', league_class_id: 'rl', season_id: '18',
                              continuation_type: 'playoff', league_ids_preround: [@rl.id])
    copy_team = create(:team, league: playoff, club: @club_a)
    player.reload
    source = lic(player, @team_a)
    player.licenses << source.deep_dup.merge('id' => SecureRandom.uuid, 'team_id' => copy_team.id,
                                             'copied_from_license_id' => source['id'])
    player.licenses.last.delete('gf_role')
    GfRoleReconciliation.without_reconciliation { player.save! }
    game = play(player, copy_team, date: '2026-01-05', ended: true)

    travel_to(Time.zone.local(2026, 1, 8, 12)) do
      login_as(@sbk_lv)
      correct(player, @team_b, 'erstlizenz')
      assert_response :unprocessable_entity
      assert_match(/am 05\.01\.2026 eingesetzt/, response.parsed_body['message'])
      gf = profile_gf(player, @team_b)
      assert_equal 'game', gf['gf_correction']['blocked_reason']
      assert_equal game.id, gf['gf_correction']['game']['id']
      assert gf['gf_correction']['allowed'], 'Admin darf trotzdem, sieht aber den Hinweis'
    end
  end

  test 'eine Korrektur je Saison, Kennzeichnung durch den Admin zählt nicht' do
    travel_to(Time.zone.local(2025, 12, 1, 12)) do
      player = lv_pair
      correct(player, @team_b, 'erstlizenz')
      assert_response :success
      correct(player, @team_a, 'erstlizenz')
      assert_response :unprocessable_entity
      assert_match(/bereits erfolgt/, response.parsed_body['message'])
    end
  end

  test 'Korrektur eines fehlerhaften Tauschs kennzeichnet ihn, Tausch der Saison wieder frei' do
    travel_to(Time.zone.local(2025, 12, 1, 12)) do
      player = lv_pair
      swap(player, @team_b, 'erstlizenz')
      assert_response :success
      assert_equal 1, GfLicensePair.swap_count(player.id, 18, false)

      correct(player, @team_a, 'erstlizenz', reason: 'Tausch versehentlich gebucht')
      assert_response :success
      assert_equal 0, GfLicensePair.swap_count(player.id, 18, false)
      swap_event = GfLicensePairEvent.find_by(kind: 'swap')
      correction = GfLicensePairEvent.find_by(kind: 'correction')
      assert_equal 'correction', swap_event.reclassified_as
      assert_equal correction.entry_id, swap_event.reclassified_entry_id
      assert_equal 1, GfLicensePair.corrections(player.id, 18, false).count
    end
  end

  test 'Zuständigkeit: SBK der Erstzuordnung, Tausch nur durch die SBK, die ihn entschieden hat' do
    travel_to(Time.zone.local(2025, 12, 1, 12)) do
      # FD-Liga (höhere Klasse) → FD zuständig; Erteilung durch die LV-SBK.
      player = create(:player, with_licenses: [{ team: @team_fd }, { team: @team_a, status: License::REQUESTED }])
      login_as(@sbk_lv)
      approve(player, @team_a, gf_role: 'zweitlizenz')
      correct(player, @team_a, 'erstlizenz')
      assert_response :success, 'SBK der Erstzuordnung innerhalb der Frist'

      other = create(:player, with_licenses: [{ team: @team_fd }, { team: @team_a, status: License::REQUESTED }])
      approve(other, @team_a, gf_role: 'zweitlizenz')
      login_as(@sbk_fd)
      swap(other, @team_a, 'erstlizenz')
      assert_response :success
      login_as(@sbk_lv)
      correct(other, @team_fd, 'erstlizenz')
      assert_response :unprocessable_entity, 'Tausch durch FD korrigiert nur FD'
      assert_match(/Zuständig ist die SBK/, response.parsed_body['message'])
      login_as(@sbk_fd)
      correct(other, @team_fd, 'erstlizenz')
      assert_response :success
    end
  end

  test 'Admin kennzeichnet einen Tausch nachträglich, SBK darf danach noch korrigieren' do
    travel_to(Time.zone.local(2025, 12, 1, 12)) do
      player = lv_pair
      swap(player, @team_b, 'erstlizenz')
      entry = GfLicensePairEvent.find_by(kind: 'swap').entry_id

      reclassify(player, entry)
      assert_response :forbidden, 'nur Admin'

      login_as(@admin)
      reclassify(player, entry, reason: '')
      assert_response :unprocessable_entity
      reclassify(player, entry)
      assert_response :success
      assert_equal 0, GfLicensePair.swap_count(player.id, 18, false)
      assert_equal 'laut SBK Fehleingabe', GfLicensePairEvent.find_by(entry_id: entry).reclassified_reason
      reclassify(player, entry)
      assert_response :unprocessable_entity

      login_as(@sbk_lv)
      correct(player, @team_a, 'erstlizenz')
      assert_response :success, 'Kennzeichnung zählt nicht auf die Korrektur der Saison'
    end
  end

  test 'Profil: Frist, nächstes Spiel und Verlauf nur für SBK und Admin' do
    travel_to(Time.zone.local(2026, 1, 10, 12)) do
      player = lv_pair
      play(player, @team_b, date: '2026-01-17')
      gf = profile_gf(player, @team_a)
      assert gf['gf_correction']['allowed']
      assert_equal '2026-01-24', gf['gf_correction']['deadline']
      assert_equal({ 'date' => '2026-01-17', 'team_name' => @team_b.name }, gf['gf_correction']['next_game'])
      assert_match(/bis spätestens 24\.01\.2026/, gf['gf_correction']['message'])
      assert_equal(%w[assign], gf['gf_events'].map { |e| e['kind'] })

      Setting.current.update!(deadlines: { 'gf_role_correction_days' => 3 })
      Setting.flush_current_cache
      assert_equal '2026-01-13', profile_gf(player, @team_a)['gf_correction']['deadline']
    end
  end

  test 'Mail an lizenzdokumente@ nur mit FD-Beteiligung, sonst an die SBK, wenn sie nicht selbst korrigiert hat' do
    Setting.current.update!(gf_role_mails_enabled: true)
    Setting.flush_current_cache
    travel_to(Time.zone.local(2025, 12, 1, 12)) do
      player = lv_pair
      assert_no_enqueued_emails { correct(player, @team_b, 'erstlizenz') }
      assert_response :success

      fd_player = create(:player, with_licenses: [{ team: @team_fd }, { team: @team_a, status: License::REQUESTED }])
      approve(fd_player, @team_a, gf_role: 'zweitlizenz')
      assert_enqueued_emails(1) { correct(fd_player, @team_a, 'erstlizenz') }
    end
  end

  test 'Zusammenführen: Paar und Tausche wandern zum Master' do
    travel_to(Time.zone.local(2025, 12, 1, 12)) do
      secondary = lv_pair
      swap(secondary, @team_b, 'erstlizenz')
      master = create(:player)
      secondary.merge_into!(master, @admin.id)
      assert_equal 1, GfLicensePair.swap_count(master.id, 18, false)
      assert GfLicensePair.active_for(master.id, 18, false)
    end
  end
end
