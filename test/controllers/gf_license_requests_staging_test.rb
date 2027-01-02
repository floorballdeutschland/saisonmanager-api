require 'test_helper'

# Funde aus dem Staging-Test des GF-Pakets (28.12.2026), Antragsweg (#1063).
# Aufbau wie GfLicenseRequestsTest.
class GfLicenseRequestsStagingTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    travel_to(Time.zone.local(2025, 11, 3, 12))
    create(:setting, current_season_id: '18')
    Setting.current.update!(gf_license_requests_enabled: true)
    Setting.flush_current_cache
    AgeClass.seed_defaults!
    @sa = create(:state_association, sbk_email: 'sbk-lv@example.org')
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
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end

  def member(status_a: License::APPROVED, **attrs)
    create(:player, email: 'person@example.org',
                    clubs: [{ 'club_id' => @club_a.id, 'home_club' => true, 'created_at' => 1.year.ago.iso8601 },
                            { 'club_id' => @club_b.id, 'home_club' => false, 'created_at' => 1.month.ago.iso8601 }],
                    with_licenses: [{ team: @team_a, status: status_a }], **attrs)
  end

  def lic(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def request_second(player, team = @team_b, role: 'zweitlizenz', **extra)
    post "/api/v2/user/players/#{player.id}/request_license",
         params: { team_id: team.id, gf_requested_role: role }.merge(extra).compact, as: :json
  end

  def handle(player, team, status, **extra)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, team)['id'], license_status_id: status }.merge(extra), as: :json
  end

  def give_all_club_and_person_consents(request)
    request.consents.reload.each do |consent|
      next if consent.party == 'game_operation'

      GfLicenseRequestFlow.new(request.player, user: @admin, ph: { admin: [0] }).decide_consent!(consent, true)
    end
    request.reload
  end

  # --- Fund 10 / 16 -----------------------------------------------------------

  test 'Fund 10: Ablehnen eines offenen Zweitlizenz-Antrags nur mit Grund' do
    player = member
    login_as(@vm_b)
    request_second(player)
    assert_response :success

    login_as(@sbk)
    handle(player, @team_b, License::DENIED, reason: '  ')
    assert_response :unprocessable_entity
    assert_equal 'Bitte einen Grund für die Ablehnung angeben.', response.parsed_body['message']
    assert_equal License::REQUESTED, License.current_status_id(lic(player, @team_b))
    assert GfLicenseRequest.sole.open?
  end

  test 'Fund 10: Ablehnen ohne Grund bleibt ohne Zweitlizenz-Antrag möglich' do
    player = create(:player, with_licenses: [{ team: @team_b, status: License::REQUESTED }])
    login_as(@sbk)
    handle(player, @team_b, License::DENIED)
    assert_response :success
    assert_equal License::DENIED, License.current_status_id(lic(player, @team_b))
  end

  test 'Fund 16: Ablehnung über die Lizenzliste schreibt Entscheider und Grund an den Antrag' do
    player = member
    login_as(@vm_b)
    request_second(player)
    login_as(@sbk)
    handle(player, @team_b, License::DENIED, reason: 'Unterlagen fehlen')
    assert_response :success

    request = GfLicenseRequest.sole
    assert_equal 'rejected', request.status
    assert_equal @sbk.id, request.decided_by
    assert_equal 'Unterlagen fehlen', request.decision_reason
  end

  # --- Fund 14 / 15 / 6 / 12 / 31 / 25 ---------------------------------------

  test 'Fund 14: beendeter Antrag – offene Zustimmung entfällt, nichts mehr zu entscheiden' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    post "/api/v2/user/gf_license_requests/#{request.id}/withdraw", as: :json
    assert_response :success

    login_as(@vm_a)
    get '/api/v2/user/gf_license_requests', params: { all: 'true' }
    assert_response :success
    entry = response.parsed_body.sole
    assert_equal false, entry['open']
    home = entry['consents'].find { |c| c['party'] == 'home_club' }
    assert_equal 'pending', home['status']
    assert_equal 'void', home['effective_status']
    assert_equal 'entfällt', home['status_label']
    assert_equal false, home['may_decide']
  end

  test 'Fund 14: offener Antrag – Zustimmung ausstehend und entscheidbar' do
    player = member
    login_as(@vm_b)
    request_second(player)

    login_as(@vm_a)
    get '/api/v2/user/gf_license_requests'
    entry = response.parsed_body.sole
    assert_equal true, entry['open']
    home = entry['consents'].find { |c| c['party'] == 'home_club' }
    assert_equal 'pending', home['effective_status']
    assert_equal 'ausstehend', home['status_label']
    assert_equal true, home['may_decide']
  end

  test 'Fund 15: Antrags-Summary nennt die Liga der neuen Lizenz' do
    player = member
    login_as(@vm_b)
    request_second(player)
    assert_equal @vl.id, GfLicenseRequest.sole.as_summary_json[:league_id]
  end

  test 'Review 29.12.2026: Team des Antrags wird nur einmal geladen' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    queries = 0
    counter = ->(*, payload) { queries += 1 if payload[:sql].include?('"teams"') && !payload[:cached] }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') { 3.times { request.team } }
    assert_equal 1, queries
    request.team_id = @team_a.id
    assert_equal @team_a, request.team, 'nach Änderung der team_id neu geladen'
  end

  test 'Fund 6/12: Admin-Liste mit Umschlag und Vereins-Flags' do
    player = create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true,
                                       'created_at' => 1.year.ago.iso8601 },
                                     { 'club_id' => @club_b.id, 'home_club' => false,
                                       'created_at' => 1.month.ago.iso8601 }],
                             with_licenses: [{ team: @team_a }])
    login_as(@vm_b)
    request_second(player, gf_person_consent_form: true)
    assert_response :success

    login_as(@admin)
    get '/api/v2/admin/gf_license_requests', params: { envelope: 'true' }
    assert_response :success
    body = response.parsed_body
    assert_equal true, body['admin']
    entry = body['requests'].sole
    assert_equal true, entry['may_withdraw']
    person = entry['consents'].find { |c| c['party'] == 'person' }
    assert_equal true, person['may_upload']
    assert_equal false, person['may_download']
    # Review 29.12.2026: Vereinszustimmungen entscheidet der Admin selbst.
    assert_equal false, person['may_decide_club']
    home = entry['consents'].find { |c| c['party'] == 'home_club' }
    assert_equal true, home['may_decide_club']

    get '/api/v2/admin/gf_license_requests'
    assert_kind_of Array, response.parsed_body

    login_as(@sbk)
    get '/api/v2/admin/gf_license_requests', params: { envelope: 'true' }
    body = response.parsed_body
    assert_equal true, body['sbk']
    assert_equal false, body['admin']
    assert_not body['requests'].sole.key?('may_withdraw'), 'Vereins-Flags nur für den Admin'
    assert(body['requests'].sole['consents'].all? { |c| c['may_decide_club'] == false }, 'SBK: immer false')

    GfLicenseRequest.sole.close!('withdrawn', by: @admin.id)
    login_as(@admin)
    get '/api/v2/admin/gf_license_requests', params: { envelope: 'true', all: 'true' }
    home = response.parsed_body['requests'].sole['consents'].find { |c| c['party'] == 'home_club' }
    assert_equal false, home['may_decide_club'], 'beendeter Antrag: nichts zu entscheiden'
  end

  test 'Fund 12: ohne SBK- oder Admin-Recht mit Umschlag 200 und leere Liste, ohne 403' do
    login_as(@vm_a)
    get '/api/v2/admin/gf_license_requests', params: { envelope: 'true' }
    assert_response :success
    assert_equal({ 'sbk' => false, 'admin' => false, 'requests' => [] }, response.parsed_body)

    get '/api/v2/admin/gf_license_requests'
    assert_response :forbidden
  end

  test 'Fund 31: season_id wählt genau diese Saison' do
    old = GfLicenseRequest.create!(kind: 'second_license', player_id: member.id, season_id: 17, female: false,
                                   requested_role: 'zweitlizenz', team_id: @team_b.id, license_id: 'alt',
                                   status: 'rejected', requesting_club_id: @club_b.id)
    login_as(@admin)
    get '/api/v2/admin/gf_license_requests', params: { all: 'true' }
    assert_empty response.parsed_body

    get '/api/v2/admin/gf_license_requests', params: { all: 'true', season_id: 17 }
    assert_equal [old.id], response.parsed_body.pluck('id')

    get '/api/v2/user/gf_license_requests', params: { all: 'true', season_id: 17 }
    assert_equal [old.id], response.parsed_body.pluck('id')
    get '/api/v2/user/gf_license_requests', params: { all: 'true', season_id: 18 }
    assert_empty response.parsed_body
  end

  test 'Fund 25: beim Tausch heißt die SBK „SBK des Spielbetriebs“' do
    request = GfLicenseRequest.create!(kind: 'swap', player_id: member.id, season_id: 18, female: false,
                                       team_id: @team_b.id, license_id: 'x', status: 'pending_consents')
    consent = request.consents.create!(party: 'game_operation', game_operation_id: @go.id, status: 'pending')
    assert_equal "SBK des Spielbetriebs: #{@go.name}", consent.label

    second = GfLicenseRequest.create!(kind: 'second_license', player_id: member.id, season_id: 18, female: true,
                                      requested_role: 'zweitlizenz', team_id: @team_b.id, license_id: 'y')
    other = second.consents.create!(party: 'game_operation', game_operation_id: @go.id, status: 'pending')
    assert_equal "SBK des anderen Spielbetriebs: #{@go.name}", other.label
  end

  # --- Fund 17 / 9 / 33 (Mails) ----------------------------------------------

  def mails_to(action)
    enqueued_jobs.select { |j| j[:args][0].to_s.end_with?('Mailer') && j[:args][1] == action.to_s }
  end

  test 'Fund 17: SBK erfährt einmal, dass der Antrag bereit zur Entscheidung ist' do
    player = member
    login_as(@vm_b)
    request_second(player)
    clear_enqueued_jobs
    request = give_all_club_and_person_consents(GfLicenseRequest.sole)
    assert_equal 'ready', request.status

    assert_enqueued_email_with GfLicenseRequestMailer, :ready_for_decision, args: [request, 'sbk-lv@example.org']
    assert request.reload.data['ready_notified']
    GfLicenseRequestNotifier.after_consent(request)
    assert_equal 1, mails_to(:ready_for_decision).size, 'nur einmal'

    mail = GfLicenseRequestMailer.ready_for_decision(request, 'sbk-lv@example.org')
    assert_match 'bereit zur Entscheidung', mail.subject
    assert_includes mail.html_part&.body.to_s.presence || mail.body.to_s, '/verwaltung/zweitlizenz-antraege'
  end

  test 'Fund 17: keine zweite Mail, wenn die Express-Mail schon an dieselbe SBK ging' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    request.update_columns(data: request.data.merge('express_notified' => true, 'express_league_id' => @vl.id))
    request.update_columns(status: 'ready')
    clear_enqueued_jobs
    GfLicenseRequestNotifier.ready_for_decision(request.reload)
    assert_empty mails_to(:ready_for_decision)
    assert request.reload.data['ready_notified']
  end

  test 'Fund 9: Erteilung geht an alle beteiligten Vereine, Ablehnung nur an den antragstellenden' do
    @club_a.update_columns(contact_email: 'verein-a@example.org')
    @club_b.update_columns(contact_email: 'verein-b@example.org')
    player = member
    login_as(@vm_b)
    request_second(player)
    request = give_all_club_and_person_consents(GfLicenseRequest.sole)
    request.update_columns(status: 'approved')
    clear_enqueued_jobs
    GfLicenseRequestNotifier.closed(request.reload)
    recipients = mails_to(:request_closed).sole[:args][3]['args'][1]
    assert_includes recipients, 'verein-a@example.org'
    assert_includes recipients, 'verein-b@example.org'

    # Fund 36 (Nachtest 30.12.2026): Ablehnung auch an den um Zustimmung gebetenen Stammverein.
    request.update_columns(status: 'rejected')
    clear_enqueued_jobs
    GfLicenseRequestNotifier.closed(request.reload)
    recipients = mails_to(:request_closed).sole[:args][3]['args'][1]
    assert_equal %w[verein-a@example.org verein-b@example.org], recipients.sort
  end

  test 'Fund 36: nie angeschriebener Verein bekommt bei Ablehnung und Rückzug keine Abschluss-Mail' do
    @club_a.update_columns(contact_email: 'verein-a@example.org')
    @club_b.update_columns(contact_email: 'verein-b@example.org')
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    request.consents.find_by(party: 'home_club').update_columns(last_sent_at: nil)

    %w[rejected withdrawn].each do |status|
      request.update_columns(status:)
      clear_enqueued_jobs
      GfLicenseRequestNotifier.closed(request.reload)
      assert_equal ['verein-b@example.org'], mails_to(:request_closed).sole[:args][3]['args'][1], status
    end
  end

  # --- Korrekturen vor dem Einschalten (Review 31.12.2026) ---------------------

  test 'Rückzug über Antragsliste und Lizenzliste: auch der schon angefragte Verein erfährt es' do
    @club_a.update_columns(contact_email: 'verein-a@example.org')
    @club_b.update_columns(contact_email: 'verein-b@example.org')
    login_as(@vm_b)
    [->(p) { "/api/v2/user/gf_license_requests/#{GfLicenseRequest.open.find_by(player_id: p.id).id}/withdraw" },
     ->(p) { "/api/v2/user/players/#{p.id}/withdraw_license" }].each do |path|
      player = member
      request_second(player)
      assert_response :success
      request = GfLicenseRequest.open.find_by(player_id: player.id)
      request.consents.find_by(party: 'home_club').update_columns(last_sent_at: Time.current)
      clear_enqueued_jobs
      post path.call(player), params: { license_id: lic(player, @team_b)['id'] }, as: :json
      assert_response :success
      assert_equal 'withdrawn', request.reload.status
      assert_equal %w[verein-a@example.org verein-b@example.org],
                   mails_to(:request_closed).sole[:args][3]['args'][1].sort
    end
  end

  test 'Rückzug einer Reaktivierung mit offenem Antrag schickt die Abschluss-Mail' do
    @club_a.update_columns(contact_email: 'verein-a@example.org')
    player = member
    login_as(@vm_b)
    request_second(player)
    GfLicenseRequest.sole.consents.find_by(party: 'home_club').update_columns(last_sent_at: Time.current)
    player.reload
    license = player.licenses.find { |l| l['team_id'].to_i == @team_b.id }
    license['history'].unshift({ 'license_status_id' => License::APPROVED, 'created_at' => 3.months.ago.iso8601 },
                               { 'license_status_id' => License::TRANSFER, 'created_at' => 2.months.ago.iso8601 })
    license['history'].last[License::REACTIVATION_KEY] = true
    player.save!(validate: false)
    clear_enqueued_jobs
    post "/api/v2/user/players/#{player.id}/withdraw_license", params: { license_id: license['id'] }, as: :json
    assert_response :success
    assert_includes mails_to(:request_closed).sole[:args][3]['args'][1], 'verein-a@example.org'
  end

  test 'Erneut senden: höchstens fünfmal in 24 Stunden, auch an wechselnde Adressen; Admin frei' do
    player = member
    login_as(@vm_b)
    request_second(player)
    path = "/api/v2/user/gf_license_consents/#{GfLicenseRequest.sole.consents.find_by(party: 'person').id}/resend"
    5.times do |i|
      post path, params: { email: "neu#{i}@example.org" }, as: :json
      assert_response :success
    end
    post path, params: { email: 'neu5@example.org' }, as: :json
    assert_response :too_many_requests
    assert_match(/24 Stunden/, response.parsed_body['message'])

    login_as(@admin)
    post path.sub('/user/', '/admin/'), params: { email: 'neu6@example.org' }, as: :json
    assert_response :success

    login_as(@vm_b)
    travel 25.hours
    post path, params: { email: 'neu7@example.org' }, as: :json
    assert_response :success
  end

  test 'Ablehnung: Verein nur mit Grund, Person freiwillig mit Grund' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    login_as(@vm_a)
    home = "/api/v2/user/gf_license_consents/#{request.consents.find_by(party: 'home_club').id}/decide"
    post home, params: { given: false }, as: :json
    assert_response :unprocessable_entity
    assert_match(/Grund/, response.parsed_body['message'])
    assert request.reload.open?

    person = request.consents.find_by(party: 'person')
    post '/api/v2/public/gf_consent', params: { token: person.issue_token!, decision: 'reject', reason: ' Zu viel ' },
                                      as: :json
    assert_response :success
    assert_equal 'Zu viel', person.reload.reason
    assert_equal 'rejected', request.reload.status
  end

  test 'Tausch, dann Transfer: erneute Erteilung nach der Kombination statt nach dem alten Antrag' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = give_all_club_and_person_consents(GfLicenseRequest.sole)
    login_as(@admin)
    handle(player, @team_b, License::APPROVED)
    assert_response :success
    post "/api/v2/admin/players/#{player.id}/set_gf_license_role",
         params: { license_id: lic(player, @team_b)['id'], gf_role: 'erstlizenz' }, as: :json
    assert_response :success
    assert_equal 'erstlizenz', lic(player, @team_b)['gf_role']

    # Transfer entwertet die neue Lizenz und löst die Kombination auf, danach
    # wird sie reaktiviert.
    player = Player.find(player.id)
    license = player.licenses.find { |l| l['team_id'].to_i == @team_b.id }
    license['history'] << { 'license_status_id' => License::TRANSFER, 'created_at' => Time.current.iso8601 }
    player.save!(validate: false)
    TransferRequest.new(player:, requesting_club_id: @club_b.id, former_club_id: @club_a.id, status: 'approved',
                        created_by: @admin.id, season_id: 18).save!(validate: false)
    travel 1.minute
    player = Player.find(player.id)
    license = player.licenses.find { |l| l['team_id'].to_i == @team_b.id }
    license['history'] << { 'license_status_id' => License::REQUESTED, 'created_at' => Time.current.iso8601,
                            License::REACTIVATION_KEY => true }
    player.save!(validate: false)
    assert_equal 'approved', request.reload.status

    login_as(@sbk)
    handle(player, @team_b, License::APPROVED)
    assert_response :success, response.body
    assert_equal 'erstlizenz', lic(player, @team_b)['gf_role']
    assert_equal 'zweitlizenz', lic(player, @team_a)['gf_role']
  end

  test 'Kontingent: Paar einer anderen Person mit denselben Lizenz-IDs verdrängt den erteilten Antrag nicht' do
    player = member(status_a: License::REQUESTED)
    login_as(@vm_b)
    request_second(player)
    request = give_all_club_and_person_consents(GfLicenseRequest.sole)
    login_as(@sbk)
    handle(player, @team_b, License::APPROVED)
    assert_response :success
    GfLicensePair.create!(player_id: player.id + 1000, season_id: 18, erst_license_id: request.existing_license_id,
                          zweit_license_id: request.license_id)
    assert GfQuota.new(@team_b).send(:awaiting_pair?, request.reload)
  end

  test 'Erneut beantragen ohne früheren Antrag: Rolle Pflicht' do
    player = member
    player.licenses << { 'id' => SecureRandom.uuid, 'team_id' => @team_b.id, 'season_id' => '18',
                         'history' => [{ 'license_status_id' => License::REQUESTED, 'created_at' => 2.days.ago.iso8601 },
                                       { 'license_status_id' => License::WITHDRAWN, 'created_at' => 1.day.ago.iso8601 }] }
    player.save!(validate: false)
    id = lic(player, @team_b)['id']
    login_as(@vm_b)
    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: @team_b.id, license_id: id }
    assert response.parsed_body['role_required']

    path = "/api/v2/user/players/#{player.id}/reenable_license_request"
    post path, params: { license_id: id }, as: :json
    assert_response :unprocessable_entity
    assert_match(/Erst- oder Zweitlizenz/, response.parsed_body['message'])
    assert_equal 0, GfLicenseRequest.count
    assert_equal License::WITHDRAWN, License.current_status_id(lic(player, @team_b))

    post path, params: { license_id: id, gf_requested_role: 'erstlizenz' }, as: :json
    assert_response :success
    assert_equal 'erstlizenz', GfLicenseRequest.sole.requested_role
  end

  def mail_body(mail)
    (mail.html_part || mail).body.to_s
  end

  test 'Fund 33: Abschluss-Mail nennt kostenpflichtig bzw. kostenfrei und den entfallenen Express-Zuschlag' do
    player = member
    login_as(@vm_b)
    request_second(player)
    login_as(@sbk)
    handle(player, @team_b, License::DENIED, reason: 'Unterlagen fehlen')
    request = GfLicenseRequest.sole
    body = mail_body(GfLicenseRequestMailer.request_closed(request, ['verein@example.org']))
    # Fund 34: „wurde kostenpflichtig abgelehnt“ statt „ist abgelehnt – kostenpflichtig“.
    assert_match(%r{wurde <strong>kostenpflichtig</strong>\s+abgelehnt\.}, body)
    assert_not_includes body, 'Express-Zuschlag entfällt'

    license = lic(player, @team_b)
    license['history'].last[License::FREE_REJECTION_KEY] = true
    license['history'].last[License::EXPRESS_WAIVED_KEY] = true
    player.update_column(:licenses, player.licenses.map { |l| l['id'] == license['id'] ? license : l })
    body = mail_body(GfLicenseRequestMailer.request_closed(request.reload, ['verein@example.org']))
    assert_match(%r{wurde <strong>kostenfrei</strong>\s+abgelehnt\.}, body)
    assert_includes body, 'Der Express-Zuschlag entfällt.'
  end

  test 'Fund 33: Vereinsmail nennt den Verein einmal und verlinkt die Antragsliste' do
    player = member
    login_as(@vm_b)
    request_second(player)
    consent = GfLicenseRequest.sole.consents.find_by(party: 'home_club')
    body = mail_body(GfLicenseRequestMailer.club_consent(consent, ['verein@example.org']))
    assert_equal 1, body.scan(@club_a.name).size
    assert_includes body, 'muss als Stammverein zustimmen'
    assert_includes body, "#{FrontendUrl.base}/verwaltung/zweitlizenz-antraege"
  end

  test 'Fund 33: GF-Rollen-Mail spricht von GF-Lizenzen, sagt ihr und verlinkt das Spielerprofil' do
    player = member
    body = mail_body(GfRoleMailer.role_anomaly(player, 'two_unassigned', [@team_a], ['sbk@example.org']))
    assert_includes body, 'zwei erteilte GF-Lizenzen ohne Zuordnung'
    assert_includes body, 'bitte legt die Zuordnung'
    assert_includes body, "/verwaltung/vereine/#{@club_a.id}/spieler/#{player.id}/bearbeiten"
  end

  # --- Nachtest 30.12.2026: Fund 34 / 35 ----------------------------------------

  def button_to?(body, url)
    body.match?(/<a href="#{Regexp.escape(url)}" style="display:inline-block;[^"]*background:#1a56db/)
  end

  test 'Fund 34: Mails an Vereine und SBK mit Button, SBK-Betreff „Zustimmung“' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    list_url = "#{FrontendUrl.base}/verwaltung/zweitlizenz-antraege"

    club_body = mail_body(GfLicenseRequestMailer.club_consent(request.consents.find_by(party: 'home_club'),
                                                              ['verein@example.org']))
    assert button_to?(club_body, list_url), 'Vereinsmail mit Button'

    other_sbk = GfLicenseConsent.new(gf_license_request: request, party: 'game_operation', game_operation_id: @go.id)
    sbk_mail = GfLicenseRequestMailer.sbk_consent(other_sbk, 'sbk@example.org')
    assert_match 'Zustimmung der SBK benötigt', sbk_mail.subject
    assert_no_match 'Entscheidung der SBK', sbk_mail.subject
    sbk_body = mail_body(sbk_mail)
    assert_includes sbk_body, 'Zustimmung der SBK benötigt'
    assert_includes sbk_body, 'entscheidet danach die SBK, die sie erteilt'
    assert button_to?(sbk_body, list_url), 'SBK-Mail mit Button'

    ready_body = mail_body(GfLicenseRequestMailer.ready_for_decision(request, 'sbk@example.org'))
    decision_url = "#{FrontendUrl.base}/verwaltung/lizenzwesen/verband/liga/#{@vl.id}?spieler=#{player.id}"
    assert button_to?(ready_body, decision_url), 'direkt in die Lizenzverwaltung'
    assert_includes ready_body, list_url

    request.update_columns(status: 'rejected')
    assert button_to?(mail_body(GfLicenseRequestMailer.request_closed(request.reload, ['v@example.org'])), list_url)
  end

  test 'Fund 34: SBK-Mail zum Tausch nennt die Ausführung mit der letzten Zustimmung' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    request.update_columns(kind: 'swap')
    consent = GfLicenseConsent.new(gf_license_request: request.reload, party: 'game_operation',
                                   game_operation_id: @go.id)
    body = mail_body(GfLicenseRequestMailer.sbk_consent(consent, 'sbk@example.org'))
    assert_includes body, 'wird der Tausch ausgeführt'
    assert_not_includes body, 'die sie erteilt'
  end

  test 'Fund 35: Entscheidung als Stelle für alle, Name der Person nur für SBK und Admin' do
    @sbk.update_columns(first_name: 'Sina', last_name: 'Beispiel')
    player = member
    login_as(@vm_b)
    request_second(player)
    login_as(@sbk)
    handle(player, @team_b, License::DENIED, reason: 'Unterlagen fehlen')
    assert_response :success
    label = "SBK #{@go.short_name}"
    assert_equal label, GfLicenseRequest.sole.decided_by_label

    get '/api/v2/admin/gf_license_requests', params: { envelope: 'true', all: 'true' }
    entry = response.parsed_body['requests'].sole
    assert_equal label, entry['decided_by_label']
    assert_equal 'Sina Beispiel', entry['decided_by_name']
    assert_equal 'Unterlagen fehlen', entry['decision_reason']
    assert entry['decided_at'].present?

    login_as(@vm_b)
    get '/api/v2/user/gf_license_requests', params: { all: 'true' }
    entry = response.parsed_body.sole
    assert_equal label, entry['decided_by_label']
    assert_not entry.key?('decided_by_name'), 'Vereine sehen nur die Stelle'
  end

  test 'Fund 35: Admin, Verein beim Rückzug, ohne Person kein Entscheider' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole

    request.update_columns(decided_by: @admin.id)
    assert_equal 'FD-Administration', request.reload.decided_by_label
    request.update_columns(decided_by: @vm_b.id)
    assert_equal @club_b.name, request.reload.decided_by_label
    request.update_columns(decided_by: nil)
    assert_nil request.reload.decided_by_label
    assert_nil request.decided_by_name
  end

  # --- Fund 27 / 13 / 3 -------------------------------------------------------

  def two_approved_player
    player = create(:player, email: 'person@example.org',
                             clubs: [{ 'club_id' => @club_a.id, 'home_club' => true,
                                       'created_at' => 1.year.ago.iso8601 }],
                             with_licenses: [{ team: @team_a, gf_role: 'erstlizenz' },
                                             { team: @team_b, gf_role: 'zweitlizenz' }])
    GfRoleAssignment.new(player, user: @admin, ph: { admin: [0] }).send(:adopt_legacy_pair, 18, false)
    player.reload
  end

  test 'Fund 27: dritte GF-Lizenz – Vorabprüfung sperrt ohne Übersteuerung, Verein bekommt die Absage' do
    player = two_approved_player
    team_c = create(:team, league: @vl, club: @club_a, name: 'Team C')
    login_as(@admin)
    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: team_c.id }
    body = response.parsed_body
    assert_equal true, body['third_license']
    assert_equal false, body['override_allowed']
    assert_equal ['Die Person hat bereits zwei erteilte GF-Lizenzen (Team A / Team B). Eine weitere ist nicht ' \
                  'zulässig; eine Ausnahme erteilt nur die FD-Administration.'], body['blocked']

    login_as(@vm_a)
    request_second(player, team_c)
    assert_response :unprocessable_entity
    assert_equal 0, GfLicenseRequest.count
  end

  test 'Fund 27: Admin stellt einen normalen Antrag ohne Zweitlizenz-Antrag und erteilt mit Ausnahme' do
    player = two_approved_player
    team_c = create(:team, league: @vl, club: @club_a, name: 'Team C')
    login_as(@admin)
    request_second(player, team_c, role: nil, gf_override_reason: 'geduldeter Fall')
    assert_response :success
    assert_equal 0, GfLicenseRequest.count, 'kein Zombie-Antrag'
    assert_nil lic(player, team_c)[GfLicenseRequest::LICENSE_KEY]

    handle(player, team_c, License::APPROVED, gf_exception_reason: 'geduldeter Fall § 6.3.c')
    assert_response :success
    assert_equal License::APPROVED, License.current_status_id(lic(player, team_c))
  end

  test 'Fund 27: Ausnahme beim Erteilen schließt einen offenen Antrag an der Lizenz' do
    player = two_approved_player
    team_c = create(:team, league: @vl, club: @club_a, name: 'Team C')
    license = { 'id' => SecureRandom.uuid, 'team_id' => team_c.id, 'season_id' => '18',
                'history' => [{ 'license_status_id' => License::REQUESTED, 'created_at' => Time.current.iso8601 }] }
    request = GfLicenseRequest.create!(kind: 'second_license', player_id: player.id, season_id: 18, female: false,
                                       requested_role: 'zweitlizenz', team_id: team_c.id, license_id: license['id'],
                                       status: 'ready')
    license[GfLicenseRequest::LICENSE_KEY] = request.id
    player.update_columns(licenses: player.licenses + [license])

    login_as(@admin)
    handle(player, team_c, License::APPROVED, gf_exception_reason: 'geduldeter Fall')
    assert_response :success
    assert_equal 'converted', request.reload.status
    assert_nil lic(player, team_c)[GfLicenseRequest::LICENSE_KEY]
  end

  # Review 29.12.2026: Eine zurückgezogene Ausnahme-Lizenz darf der Verein
  # erneut beantragen; die Vorabprüfung sperrt sie nicht als dritte Lizenz.
  test 'Fund 27: Vorabprüfung beim erneuten Beantragen einer Ausnahme-Lizenz sperrt nicht' do
    player = two_approved_player
    team_c = create(:team, league: @vl, club: @club_a, name: 'Team C')
    license = { 'id' => SecureRandom.uuid, 'team_id' => team_c.id, 'season_id' => '18',
                'gf_exception' => { 'reason' => 'geduldeter Fall', 'created_by' => @admin.id,
                                    'created_at' => 1.day.ago.iso8601 },
                'history' => [{ 'license_status_id' => License::REQUESTED, 'created_at' => 3.days.ago.iso8601 },
                              { 'license_status_id' => License::APPROVED, 'created_at' => 2.days.ago.iso8601 },
                              { 'license_status_id' => License::WITHDRAWN, 'created_at' => 1.hour.ago.iso8601 }] }
    player.update_columns(licenses: player.licenses + [license])

    login_as(@vm_a)
    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: team_c.id }
    assert_equal true, response.parsed_body['third_license'], 'neue Lizenz bleibt gesperrt'

    get "/api/v2/user/players/#{player.id}/gf_second_license_check",
        params: { team_id: team_c.id, license_id: license['id'] }
    assert_response :success
    assert_equal({ 'second_license' => false }, response.parsed_body)

    post "/api/v2/user/players/#{player.id}/reenable_license_request",
         params: { license_id: license['id'] }, as: :json
    assert_response :success
    assert_equal 0, GfLicenseRequest.count
  end

  # Review 29.12.2026: Auch das erneute Beantragen (Wiedereinstellen) darf bei
  # zwei erteilten GF-Lizenzen keinen neuen Zweitlizenz-Antrag anlegen.
  test 'Fund 27: Wiedereinstellen bei zwei erteilten GF-Lizenzen gibt die Absage' do
    player = member
    login_as(@vm_b)
    request_second(player)
    first = GfLicenseRequest.sole
    travel 2.hours
    post "/api/v2/user/gf_license_requests/#{first.id}/withdraw", as: :json
    assert_response :success

    team_c = create(:team, league: @vl, club: @club_a, name: 'Team C')
    third = create(:player, with_licenses: [{ team: team_c }]).licenses.first
    player.update_columns(licenses: player.reload.licenses + [third])

    travel 1.second
    post "/api/v2/user/players/#{player.id}/reenable_license_request",
         params: { license_id: lic(player, @team_b)['id'] }, as: :json
    assert_response :unprocessable_entity
    assert_equal 'Die Person hat bereits zwei erteilte GF-Lizenzen (Team A / Team C). Eine weitere ist nicht ' \
                 'zulässig; eine Ausnahme erteilt nur die FD-Administration.', response.parsed_body['message']
    assert_equal [first.id], GfLicenseRequest.pluck(:id)
  end

  # Review 29.12.2026: Eine Zuordnung aus einem erteilten Zweitlizenz-Antrag ist
  # kein „Tausch per Antrag“.
  test 'Fund 24: via_request nur beim Tausch, nicht bei der Zuordnung aus einem Antrag' do
    player = member
    login_as(@vm_b)
    request_second(player)
    give_all_club_and_person_consents(GfLicenseRequest.sole)
    login_as(@sbk)
    handle(player, @team_b, License::APPROVED)
    assert_response :success

    events = GfRoleCorrection.new(player.reload, user: @admin, ph: { admin: [0] }).events(18, false)
    assign = events.find { |e| e[:kind] == 'assign' }
    assert assign, 'Zuordnung aus dem Antrag'
    assert_equal false, assign[:via_request]
  end

  test 'Fund 13: Fristtext nennt § 6.5 nur einmal' do
    player = member
    travel_to(Time.zone.local(2026, 3, 2, 12)) do
      text = GfLicenseRequestFlow.new(player, user: @vm_b, ph: {}).deadline_reason(18, team: @team_b)
      assert_equal 1, text.scan('§ 6.5').size
      assert_match(/abgelaufen \(§ 6\.5 LZO\)\.\z/, text)
    end
  end

  def adult_without_email
    create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true, 'created_at' => 1.year.ago.iso8601 },
                            { 'club_id' => @club_b.id, 'home_club' => false, 'created_at' => 1.month.ago.iso8601 }],
                    with_licenses: [{ team: @team_a }])
  end

  test 'Fund 3: ohne Adresse und ohne Upload gibt es eine Absage' do
    player = adult_without_email
    login_as(@vm_b)
    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_equal false, response.parsed_body['person_email_on_file']

    request_second(player)
    assert_response :unprocessable_entity
    assert_equal GfPersonEmailParams::GF_PERSON_EMAIL_REFUSAL, response.parsed_body['message']
    assert_equal 0, GfLicenseRequest.count
  end

  test 'Fund 3: angegebene Adresse geht an die Person, die Antwort nennt Antrag und Zustimmungen' do
    player = adult_without_email
    login_as(@vm_b)
    request_second(player, gf_person_email: 'person-neu@example.org')
    assert_response :success
    request = GfLicenseRequest.sole
    person = request.consents.find_by(party: 'person')
    assert_equal 'person-neu@example.org', person.email
    body = response.parsed_body
    assert_equal request.id, body['gf_license_request']['id']
    assert_includes body['gf_license_request']['consents'],
                    { 'id' => person.id, 'party' => 'person', 'status' => 'pending' }
  end

  test 'Fund 3: mit Formular entsteht der Antrag ohne Adresse, es lässt sich hochladen' do
    player = adult_without_email
    login_as(@vm_b)
    request_second(player, gf_person_consent_form: true)
    assert_response :success
    person = GfLicenseRequest.sole.consents.find_by(party: 'person')
    assert_nil person.email

    file = Rack::Test::UploadedFile.new(StringIO.new('%PDF-1.4 test'), 'application/pdf', original_filename: 'z.pdf')
    post "/api/v2/user/gf_license_consents/#{person.id}/upload", params: { file:, signer_name: 'Kim Muster' }
    assert_response :success
    assert_equal %w[pending pending], [person.reload.status, person.document_status]
  end

  # Review 29.12.2026: Mit Formular keine Adresse, keine Mail an die
  # Person, auch wenn eine Adresse hinterlegt ist (sonst wäre der Upload gesperrt).
  test 'Fund 3: Formular schlägt die hinterlegte Adresse, keine Mail an die Person' do
    player = member
    login_as(@vm_b)
    clear_enqueued_jobs
    request_second(player, gf_person_consent_form: true)
    assert_response :success
    person = GfLicenseRequest.sole.consents.find_by(party: 'person')
    assert_nil person.email
    assert_empty mails_to(:person_consent)

    file = Rack::Test::UploadedFile.new(StringIO.new('%PDF-1.4 test'), 'application/pdf', original_filename: 'z.pdf')
    post "/api/v2/user/gf_license_consents/#{person.id}/upload", params: { file:, signer_name: 'Kim Muster' }
    assert_response :success
    assert_equal %w[pending pending], [person.reload.status, person.document_status]
  end

  test 'Fund 3: Vereinsadresse gilt nie als Adresse der Person' do
    @club_b.update_columns(contact_email: 'verein-b@example.org')
    player = adult_without_email
    login_as(@vm_b)
    request_second(player, gf_person_email: 'verein-b@example.org')
    assert_response :unprocessable_entity
    assert_match(/Kontaktadresse des Vereins/, response.parsed_body['message'])

    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: @team_b.id }
    player.update_columns(email: 'verein-b@example.org')
    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_equal false, response.parsed_body['person_email_on_file']
  end

  test 'Fund 3: hinterlegte Adresse genügt' do
    player = member
    login_as(@vm_b)
    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_equal true, response.parsed_body['person_email_on_file']
    request_second(player)
    assert_response :success
  end

  # --- Fund 24 / 26 / 1 / 32 --------------------------------------------------

  test 'Fund 24: Tausch per Antrag ohne zuständigen Spielbetrieb, mit den SBKs der Zustimmungen' do
    player = two_approved_player
    login_as(@vm_b)
    post '/api/v2/user/gf_license_requests/swap',
         params: { player_id: player.id, license_id: lic(player, @team_b)['id'], team_id: @team_b.id }, as: :json
    assert_response :success
    request = GfLicenseRequest.swaps.sole
    give_all_club_and_person_consents(request)
    GfLicenseRequestFlow.new(player.reload, user: @sbk, ph: @sbk.permission_hash)
                        .decide_consent!(request.consents.find_by(party: 'game_operation'), true)
    assert_equal 'approved', request.reload.status

    event = GfRoleCorrection.new(player.reload, user: @admin, ph: { admin: [0] }).events(18, false)
                            .find { |e| e[:kind] == 'swap' }
    assert_equal true, event[:via_request]
    assert_nil event[:game_operation]
    assert_equal [@go.short_name.presence || @go.name], event[:request_game_operations]

    assign = GfRoleCorrection.new(player, user: @admin, ph: { admin: [0] }).events(18, false)
                             .find { |e| e[:kind] == 'assign' }
    assert_equal false, assign[:via_request]
    assert_equal [], assign[:request_game_operations]
  end

  test 'Fund 26: erteilter Antrag entfällt am Profil, sobald ein Paar mit beiden Lizenzen besteht, auch aufgelöst' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = give_all_club_and_person_consents(GfLicenseRequest.sole)
    login_as(@sbk)
    handle(player, @team_b, License::APPROVED)
    assert_response :success
    assert_equal 'approved', request.reload.status
    player.reload.gf_active_pair(18, false).dissolve!('admin_release', by: @admin.id)

    gf = GfRoleAssignment.new(player.reload, user: @admin, ph: { admin: [0] })
    [@team_a, @team_b].each do |team|
      flags = gf.flags(lic(player, team))
      assert_nil flags[:gf_request], "kein „erteilt, beantragt als …“ an #{team.name}"
      assert_nil flags[:gf_requested_role]
    end
  end

  test 'Fund 1: Profil nennt den Grund, warum nicht getauscht werden kann' do
    player = two_approved_player
    flags = GfRoleAssignment.new(player, user: @sbk, ph: @sbk.permission_hash).flags(lic(player, @team_a))
    assert_equal false, flags[:gf_may_swap]
    assert_equal 'Ein Tausch läuft über den Tauschantrag des Vereins im Saisonmanager.', flags[:gf_swap_blocked_reason]

    admin_flags = GfRoleAssignment.new(player, user: @admin, ph: { admin: [0] }).flags(lic(player, @team_a))
    assert_equal true, admin_flags[:gf_may_swap]
    assert_nil admin_flags[:gf_swap_blocked_reason]

    single = create(:player, with_licenses: [{ team: @team_a }])
    single_flags = GfRoleAssignment.new(single, user: @admin, ph: { admin: [0] }).flags(lic(single, @team_a))
    assert_equal false, single_flags[:gf_may_swap]
    assert_predicate single_flags[:gf_swap_blocked_reason], :present?
  end

  test 'Fund 32: Saisonwechsel schließt mit klarem Grund' do
    player = member
    login_as(@vm_b)
    request_second(player)
    Setting.current.update!(seasons: Setting.current.seasons.merge('19' => { 'name' => 'Saison 2026/27' }))
    GfLicenseRequest.close_season_end!(19, user: @admin)
    request = GfLicenseRequest.sole
    assert_equal 'Der Antrag wurde bis zum Saisonwechsel nicht abgeschlossen.', request.decision_reason
    assert_equal 'Zweitlizenz-Antrag: Der Antrag wurde bis zum Saisonwechsel nicht abgeschlossen.',
                 lic(player, @team_b)['history'].last['reason']
  end
end
