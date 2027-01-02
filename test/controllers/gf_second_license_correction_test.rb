require 'test_helper'

# Abgelehnter Zweitlizenz-Antrag (#1063, Festlegung 02.01.2027): Kostenpflichtig
# ist nur der Lizenzantrag. Er bleibt beantragt und gesperrt, bis der Verein
# korrigiert oder zurückzieht.
class GfSecondLicenseCorrectionTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    travel_to(Time.zone.local(2025, 11, 3, 12))
    create(:setting, current_season_id: '18')
    Setting.current.update!(gf_license_requests_enabled: true)
    Setting.flush_current_cache
    AgeClass.seed_defaults!
    @sa = create(:state_association, sbk_email: 'sbk-lv@example.org', express_license_enabled: true,
                                     requested_license_playable: true)
    @go = create(:game_operation, state_association: @sa)
    @club_a = create(:club, game_operation: @go)
    @club_b = create(:club, game_operation: @go)
    @rl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'rl')
    @vl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'vl')
    @team_a = create(:team, league: @rl, club: @club_a, name: 'Team A')
    @team_b = create(:team, league: @vl, club: @club_b, name: 'Team B')
    @admin = create(:user, :admin)
    @sbk = create(:user, :sbk_scoped, game_operation_id: @go.id)
    @vm_a = create(:user, :vm, club_id: @club_a.id)
    @vm_b = create(:user, :vm, club_id: @club_b.id)
    @player = create(:player, email: 'person@example.org', with_licenses: [{ team: @team_a, status: License::APPROVED }],
                              clubs: [{ 'club_id' => @club_a.id, 'home_club' => true, 'created_at' => '2025-08-01' },
                                      { 'club_id' => @club_b.id, 'home_club' => false, 'created_at' => '2025-08-01' }])
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end

  def license(team = @team_b)
    @player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def flow
    GfLicenseRequestFlow.new(@player.reload, user: @admin, ph: { admin: [0] })
  end

  def apply(**extra)
    login_as(@vm_b)
    post "/api/v2/user/players/#{@player.id}/request_license",
         params: { team_id: @team_b.id, gf_requested_role: 'erstlizenz' }.merge(extra), as: :json
    assert_response :success
    GfLicenseRequest.order(:id).last
  end

  def refuse(request, via: 'sm')
    consent = request.consents.find_by(party: 'person')
    assert_nil flow.decide_consent!(consent, false, via:, reason: 'Nein')
    request.reload
  end

  def correct(request, role: 'zweitlizenz', **extra)
    post "/api/v2/user/gf_license_requests/#{request.id}/correct", params: { gf_requested_role: role }.merge(extra), as: :json
  end

  def consent_all(request)
    # Die SBK ist erst nach Person und Vereinen dran.
    consents = request.consents.reload.sort_by { |c| [c.party == 'game_operation' ? 1 : 0, c.id] }
    consents.each { |c| assert_nil flow.decide_consent!(c, true) }
  end

  def handle(status, **extra)
    travel 1.second
    post "/api/v2/admin/players/#{@player.id}/handle_license_request",
         params: { license_id: license['id'], license_status_id: status }.merge(extra), as: :json
  end

  def playability
    GfPlayability.new(@player.reload).check(license, @vl, @team_b)
  end

  test 'Ablehnung durch Person, Verein und Admin: Lizenz bleibt beantragt, gesperrt, ohne Kosten' do
    request = refuse(apply)
    assert_equal 'rejected', request.status
    assert request.awaiting_correction?
    assert_equal License::REQUESTED, License.current_status_id(license)
    assert_equal 1, license['history'].size, 'kein Eintrag, also auch keine kostenpflichtige Ablehnung'
    assert_equal 'gf_second_license_pending', playability.code

    login_as(@vm_b)
    correct(request)
    second = GfLicenseRequest.order(:id).last
    login_as(@vm_a)
    post "/api/v2/user/gf_license_consents/#{second.consents.find_by(party: 'home_club').id}/decide",
         params: { given: false, reason: 'Nein' }, as: :json
    assert_response :success
    assert_equal License::REQUESTED, License.current_status_id(license)

    login_as(@vm_b)
    correct(second)
    login_as(@admin)
    post "/api/v2/admin/gf_license_requests/#{GfLicenseRequest.order(:id).last.id}/close", params: { reason: 'x' }, as: :json
    assert_response :success
    assert_equal License::REQUESTED, License.current_status_id(license)
  end

  # --- Die erteilende SBK lehnt nur den Zweitlizenz-Antrag ab (02.01.2027) -------

  def close(request, reason: 'Kombination nicht zulässig')
    post "/api/v2/admin/gf_license_requests/#{request.id}/close", params: { reason: }, as: :json
  end

  test 'erteilende SBK lehnt nur den Zweitlizenz-Antrag ab: kostenfrei, Lizenz bleibt beantragt, Verein korrigiert' do
    request = apply
    login_as(@sbk)
    close(request)
    assert_response :unprocessable_entity
    assert_match(/fehlen noch Zustimmungen/, response.parsed_body['message'])
    assert request.reload.open?

    consent_all(request)
    assert_equal 'ready', request.reload.status
    close(request, reason: ' ')
    assert_response :unprocessable_entity
    assert request.reload.open?

    @club_b.update!(contact_email: 'verein-b@example.org')
    clear_enqueued_jobs
    close(request)
    assert_response :success
    assert_equal false, response.parsed_body['may_close']
    assert_equal 'rejected', request.reload.status
    assert_equal "SBK #{@go.short_name.presence || @go.name}: Kombination nicht zulässig", request.decision_reason
    assert_match(/\ASBK /, request.decided_by_label)
    assert_equal License::REQUESTED, License.current_status_id(license)
    assert_equal 1, license['history'].size, 'keine kostenpflichtige Ablehnung'
    assert_equal 'gf_second_license_pending', playability.code
    assert_equal(1, enqueued_jobs.count { |j| j[:args][1] == 'request_closed' })
    close(request)
    assert_response :unprocessable_entity, 'nicht zweimal'

    login_as(@vm_b)
    correct(request)
    assert_response :success
  end

  test 'nur die SBK der neuen Lizenz und der Admin: fremde SBK, SBK der bestehenden Lizenz und Verein nicht' do
    other_go = create(:game_operation, state_association: create(:state_association))
    @rl.update!(game_operation: other_go)
    sbk_existing = create(:user, :sbk_scoped, game_operation_id: other_go.id)
    request = apply
    consent_all(request)
    assert_equal 'ready', request.reload.status
    [sbk_existing, @vm_b].each do |user|
      login_as(user)
      close(request)
      assert_response :forbidden
    end
    assert request.reload.open?
    flags = lambda do |user, ph, lic = license|
      GfRoleAssignment.new(@player.reload, user:, ph:).flags(lic, with_correction: false)[:gf_request]
    end
    assert flags.call(@sbk, { sbk: [@go.id] })[:may_close]
    assert_not flags.call(sbk_existing, { sbk: [other_go.id] })[:may_close]
    assert_not flags.call(@sbk, { sbk: [@go.id] }, license(@team_a))[:may_close], 'nicht an der bestehenden Lizenz'
  end

  test 'die SBK erteilt nach der Ablehnung nicht, auch nicht mit selbst gewählter Rolle; der Admin darf' do
    refuse(apply)
    login_as(@sbk)
    handle(License::APPROVED, gf_role: 'zweitlizenz')
    assert_response :unprocessable_entity
    assert_match(/wurde abgelehnt.*neuen Zweitlizenz-Antrag/, response.parsed_body['message'])
    assert_equal License::REQUESTED, License.current_status_id(license)

    login_as(@admin)
    handle(License::APPROVED, gf_role: 'zweitlizenz')
    assert_response :success
    assert_equal 'zweitlizenz', license['gf_role']
    assert_nil license[GfLicenseRequest::LICENSE_KEY]
    assert_nil playability
  end

  test 'Korrektur: selbe Lizenz, neue Rolle und Zustimmungen, danach normale Erteilung' do
    first = refuse(apply)
    id = license['id']
    login_as(@vm_b)
    correct(first)
    assert_response :success
    second = GfLicenseRequest.find(response.parsed_body['id'])
    assert_not_equal first.id, second.id
    assert_equal ['zweitlizenz', id, 'pending_consents'], [second.requested_role, second.license_id, second.status]
    assert_equal 'rejected', first.reload.status
    assert_not first.awaiting_correction?
    assert_equal [id, 1], [license['id'], license['history'].size], 'kein neuer Lizenzantrag'

    consent_all(second)
    login_as(@sbk)
    handle(License::APPROVED)
    assert_response :success
    assert_equal 'zweitlizenz', license['gf_role']
    assert_equal 'erstlizenz', license(@team_a)['gf_role']
  end

  test 'auch ein offener Antrag lässt sich korrigieren; der alte Link gilt nicht mehr' do
    first = apply
    token = first.consents.find_by(party: 'person').issue_token!
    correct(first)
    assert_response :success
    assert_equal(['withdrawn', GfSecondLicenseCorrection::REPLACED_REASON], first.reload.then { |r| [r.status, r.decision_reason] })
    assert_nil GfLicenseConsent.find_by_token(token)
    assert_equal License::REQUESTED, License.current_status_id(license)
    correct(first)
    assert_response :unprocessable_entity, 'der ersetzte Antrag nicht noch einmal'
    assert_equal 1, GfLicenseRequest.open.count
  end

  test 'korrigieren darf nur der antragstellende Verein; Rolle und Adresse sind Pflicht' do
    request = refuse(apply)
    [@vm_a, @sbk].each do |user|
      login_as(user)
      correct(request)
      assert_response :forbidden
    end
    login_as(@vm_b)
    correct(request, role: '')
    assert_response :unprocessable_entity
    @player.reload.update_columns(email: nil)
    correct(request)
    assert_response :unprocessable_entity
    assert_match(/E-Mail-Adresse/, response.parsed_body['message'])
    assert request.reload.awaiting_correction?, 'eine Absage ändert nichts'
    correct(request, gf_person_consent_form: true)
    assert_response :success
  end

  test 'höchstens fünf Anträge je Lizenz in 24 Stunden' do
    request = apply
    4.times do
      correct(request)
      assert_response :success
      request = GfLicenseRequest.order(:id).last
    end
    correct(request)
    assert_response :unprocessable_entity
    assert request.reload.open?
    travel 25.hours
    correct(request)
    assert_response :success
  end

  test 'die Frist misst der Tag des Lizenzantrags' do
    request = apply
    year = Setting.season_start_year(18) + 1
    @sa.update!(second_license_deadline: '01-15')
    travel_to(Time.zone.local(year, 1, 20, 12))
    refuse(request)
    login_as(@vm_b)
    correct(request)
    assert_response :success
  end

  test 'Rückzug nach der Ablehnung wie beim Lizenzantrag: in der Karenzzeit gelöscht, danach kostenpflichtig' do
    request = refuse(apply)
    login_as(@vm_b)
    get '/api/v2/user/gf_license_requests'
    row = response.parsed_body.sole
    assert_equal [true, true, true], row.values_at('awaiting_correction', 'may_withdraw', 'may_correct')
    post "/api/v2/user/gf_license_requests/#{request.id}/withdraw", as: :json
    assert_response :success
    assert_nil license
    assert_equal 'rejected', request.reload.status

    request = refuse(apply)
    travel 2.hours
    login_as(@vm_b)
    post "/api/v2/user/gf_license_requests/#{request.id}/withdraw", as: :json
    assert_response :success
    assert_equal License::WITHDRAWN, License.current_status_id(license)
    assert_not license.key?(GfLicenseRequest::LICENSE_KEY)
    get '/api/v2/user/gf_license_requests'
    assert_empty response.parsed_body
  end

  test 'die SBK lehnt danach den Lizenzantrag ab: kostenpflichtig, kostenfrei nur bei vollem Kontingent' do
    refuse(apply)
    login_as(@sbk)
    handle(License::DENIED, reason: 'x', free_of_charge: true)
    assert_response :forbidden
    @sa.update!(gf_quota_limit: 0)
    handle(License::DENIED, reason: 'x', free_of_charge: true)
    assert_response :success
    assert License.free_rejection?(license)
    assert_not license.key?(GfLicenseRequest::LICENSE_KEY)
  end

  test 'endet die bestehende Lizenz, wird die gesperrte ein normaler Lizenzantrag' do
    refuse(apply)
    @player.reload
    @player.licenses.find { |l| l['team_id'].to_i == @team_a.id }['history'] <<
      { 'license_status_id' => License::DELETED, 'created_at' => 1.minute.from_now.iso8601 }
    @player.save!(validate: false)
    assert_not license.key?(GfLicenseRequest::LICENSE_KEY)
    travel 2.minutes
    login_as(@sbk)
    handle(License::APPROVED)
    assert_response :success
  end

  test 'Express: entfällt beim Ende der Lizenz, solange die SBK nichts davon wusste' do
    create(:game_day, league: @vl, date: (Date.current + 1).to_s)
    request = refuse(apply(express: true))
    assert license['express'], 'die Lizenz steht noch, der Zuschlag auch'
    login_as(@vm_b)
    correct(request)
    second = GfLicenseRequest.order(:id).last
    assert_equal request.reload.data['express_league_id'], second.data['express_league_id']
    refuse(second)
    travel 2.hours
    login_as(@vm_b)
    post "/api/v2/user/gf_license_requests/#{second.id}/withdraw", as: :json
    assert_response :success
    assert_not license['express']
  end

  test 'eine gesperrte Lizenz ist keine bestehende für einen anderen Verein' do
    refuse(apply)
    club_c = create(:club, game_operation: @go)
    team_c = create(:team, league: create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'll'),
                           club: club_c, name: 'Team C')
    assert_equal @team_a.id, flow.existing_license(team_c, 18)['team_id'].to_i
    other = @player.licenses.reject { |l| l['team_id'].to_i == @team_a.id }
    @player.licenses = other
    assert_nil GfLicenseRequestFlow.new(@player, user: @admin, ph: {}).existing_license(team_c, 18)
  end

  test 'Abschluss-Mail nennt die nächsten Schritte statt Kosten' do
    request = apply
    refuse(request)
    mail = GfLicenseRequestMailer.request_closed(request, ['verein@example.org'])
    body = (mail.html_part || mail).body.decoded.force_encoding('UTF-8')
    assert_match(/bleibt beantragt/, body)
    assert_match(/korrigierten Zweitlizenz-Antrag/, body)
    assert_no_match(/wurde <strong>kostenpflichtig/, body)
  end

  # --- Review 02.01.2027 ---------------------------------------------------------

  def finish(team, status = License::DELETED)
    @player.reload
    @player.licenses.find { |l| l['team_id'].to_i == team.id }['history'] <<
      { 'license_status_id' => status, 'created_at' => 1.second.from_now.iso8601 }
    @player.save!(validate: false)
    travel 2.seconds
  end

  def third_team
    club = create(:club, game_operation: @go)
    create(:team, league: create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'll'),
                  club:, name: 'Team C')
  end

  test 'Saisonwechsel beendet auch abgelehnte Anträge samt Lizenz' do
    Setting.current.update!(seasons: Setting.current.seasons.merge('19' => { 'name' => 'Saison 2026/27' }))
    request = refuse(apply)
    login_as(@admin)
    get '/api/v2/admin/settings/season_switch_preview', params: { season_id: 19 }
    assert_equal 1, response.parsed_body['closing_gf_requests']
    patch '/api/v2/admin/settings/current_season', params: { season_id: 19 }, as: :json
    assert_response :success, response.body
    assert_equal 1, response.parsed_body['closed_gf_requests']
    assert_equal License::DENIED, License.current_status_id(license)
    assert_match(/Saisonwechsel/, request.reload.decision_reason)
    assert_not request.awaiting_correction?
  end

  test 'vergangene Saison: keine Korrektur angeboten, die SBK erteilt nicht' do
    Setting.current.update!(seasons: Setting.current.seasons.merge('19' => { 'name' => 'Saison 2026/27' }))
    refuse(apply)
    setting = Setting.first
    setting.update!(systems: { '1' => { 'current_season_id' => 19 } })
    Setting.flush_current_cache
    login_as(@vm_b)
    get '/api/v2/user/gf_license_requests', params: { season_id: 18 }
    assert_equal false, response.parsed_body.sole['may_correct']
    login_as(@sbk)
    handle(License::APPROVED)
    assert_response :unprocessable_entity
    assert_equal License::REQUESTED, License.current_status_id(license)
  end

  test 'endet die bestehende Lizenz neben einem weiteren Antrag, bleibt die abgelehnte gesperrt' do
    first = refuse(apply)
    team_c = third_team
    login_as(@admin)
    post "/api/v2/user/players/#{@player.id}/request_license",
         params: { team_id: team_c.id, gf_requested_role: 'zweitlizenz' }, as: :json
    assert_response :success
    second = GfLicenseRequest.order(:id).last
    finish(@team_a)
    assert_equal 'converted', second.reload.status
    assert first.reload.awaiting_correction?
    login_as(@sbk)
    handle(License::APPROVED, gf_role: 'zweitlizenz')
    assert_response :unprocessable_entity
    login_as(@vm_b)
    correct(first)
    assert_response :success
    assert_equal license(team_c)['id'], GfLicenseRequest.order(:id).last.existing_license_id
  end

  test 'zwei abgelehnte Anträge: Nach dem Ende der bestehenden Lizenz wird nur einer frei' do
    refuse(apply)
    team_c = third_team
    login_as(@admin)
    post "/api/v2/user/players/#{@player.id}/request_license",
         params: { team_id: team_c.id, gf_requested_role: 'zweitlizenz' }, as: :json
    refuse(GfLicenseRequest.order(:id).last)
    finish(@team_a)
    assert_not license.key?(GfLicenseRequest::LICENSE_KEY)
    assert license(team_c).key?(GfLicenseRequest::LICENSE_KEY)
  end

  test 'fällt die bestehende Lizenz aus dem Wettbewerb, darf die SBK erteilen' do
    request = refuse(apply)
    @rl.update_columns(league_modus: 'cup')
    login_as(@vm_b)
    correct(request)
    assert_response :unprocessable_entity
    assert_match(/nicht mehr nötig/, response.parsed_body['message'])
    login_as(@sbk)
    handle(License::APPROVED)
    assert_response :success, response.body
  end

  test 'nie erteilte Lizenz nach Transfer und Rückkehr: wieder mit Zweitlizenz-Antrag' do
    refuse(apply)
    finish(@team_b, License::TRANSFER)
    assert_not license.key?(GfLicenseRequest::LICENSE_KEY)
    @player.reload.clubs << { 'club_id' => @club_b.id, 'home_club' => false, 'created_at' => 1.minute.from_now.iso8601 }
    @player.save!(validate: false)
    travel 2.minutes
    request = apply
    assert request.open?
    assert_equal license['id'], request.license_id
    login_as(@sbk)
    handle(License::APPROVED, gf_role: 'zweitlizenz')
    assert_response :unprocessable_entity

    login_as(@vm_b)
    post "/api/v2/user/gf_license_requests/#{request.id}/withdraw", as: :json
    assert_response :success
    assert_equal License::TRANSFER, License.current_status_id(license)
  end

  test 'Zusammenführen: Der offene Antrag geht dem abgelehnten vor; Trennen lässt den Lizenzantrag stehen' do
    refused = refuse(apply)
    dup = create(:player, email: 'dup@example.org', with_licenses: [{ team: @team_a, status: License::APPROVED }],
                          clubs: [{ 'club_id' => @club_b.id, 'home_club' => true, 'created_at' => '2025-08-01' }])
    login_as(@vm_b)
    post "/api/v2/user/players/#{dup.id}/request_license",
         params: { team_id: @team_b.id, gf_requested_role: 'zweitlizenz' }, as: :json
    assert_response :success
    open_request = GfLicenseRequest.order(:id).last
    dup.reload.merge_into!(@player.reload, @admin.id)
    assert_equal open_request.id, license[GfLicenseRequest::LICENSE_KEY].to_i
    assert_not refused.reload.awaiting_correction?
  end

  test 'Trennen nach dem Zusammenführen: abgelehnter Antrag, der Lizenzantrag bleibt' do
    request = refuse(apply)
    master = create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true, 'created_at' => '2025-08-01' }])
    @player.reload.merge_into!(master, @admin.id)
    @player.reload.unmerge_from!(@admin.id)
    assert_equal License::REQUESTED, License.current_status_id(license)
    assert request.reload.awaiting_correction?
  end

  test 'die SBK zieht auch nach der Ablehnung nicht über die Lizenzliste zurück, der Verein schon' do
    refuse(apply)
    login_as(@sbk)
    post "/api/v2/user/players/#{@player.id}/withdraw_license", params: { license_id: license['id'] }, as: :json
    assert_response :unprocessable_entity
    assert_equal License::REQUESTED, License.current_status_id(license)
    login_as(@vm_b)
    post "/api/v2/user/players/#{@player.id}/withdraw_license", params: { license_id: license['id'] }, as: :json
    assert_response :success
    assert_nil license
  end

  test 'Menüpunkt bleibt bei ausgeschaltetem Ablauf, solange eine Korrektur aussteht' do
    refuse(apply)
    Setting.current.update!(gf_license_requests_enabled: false)
    Setting.flush_current_cache
    assert @vm_b.reload.permissions_items[:menu_item_gf_requests]
    login_as(@vm_b)
    post "/api/v2/user/gf_license_requests/#{GfLicenseRequest.last.id}/withdraw", as: :json
    assert_not @vm_b.reload.permissions_items[:menu_item_gf_requests]
  end

  test 'Korrektur behält die angegebene Adresse und zählt als Versand' do
    request = apply(gf_person_email: 'neu@example.org')
    correct(request)
    second = GfLicenseRequest.order(:id).last
    person = second.consents.find_by(party: 'person')
    assert_equal 'neu@example.org', person.email
    4.times do
      travel 11.minutes
      post "/api/v2/user/gf_license_consents/#{person.id}/resend", as: :json
      assert_response :success, response.body
    end
    travel 11.minutes
    post "/api/v2/user/gf_license_consents/#{person.id}/resend", as: :json
    assert_response :too_many_requests
    correct(second)
    assert_response :unprocessable_entity
    correct(second, gf_person_consent_form: true)
    assert_response :success, 'mit Formular geht keine Mail raus'
  end

  test 'Korrektur durch den Admin trotz Sperre wird vermerkt' do
    request = refuse(apply)
    @sa.update!(gf_quota_limit: 0)
    login_as(@admin)
    correct(request)
    assert_response :success
    assert_equal GfSecondLicenseCorrection::ADMIN_OVERRIDE, GfLicenseRequest.order(:id).last.data['override_reason']
  end

  test 'Aufgabe für den antragstellenden Verein' do
    refuse(apply)
    { @vm_b => 1, @vm_a => 0 }.each do |user, count|
      login_as(user)
      get '/api/v2/user/tasks'
      tasks = response.parsed_body.then { |b| b.is_a?(Hash) ? b['tasks'] : b }
      assert_equal count, tasks.find { |t| t['key'] == 'gf_correction' }['count']
    end
  end

  test 'Ablehnung durch den anderen Verein nennt diesen, nicht den antragstellenden' do
    request = apply
    consent = request.consents.find_by(club_id: @club_a.id)
    login_as(@vm_a)
    post "/api/v2/user/gf_license_consents/#{consent.id}/decide", params: { given: false, reason: 'Nein' }, as: :json
    assert_response :success, response.body
    assert_equal @club_a.name, request.reload.decided_by_label
  end
end
