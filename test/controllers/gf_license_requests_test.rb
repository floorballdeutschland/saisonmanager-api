require 'test_helper'

# Zweitlizenz- und Tauschantrag im SM (#1063): Schalter, Vorabprüfung,
# Zustimmungen, Erteilung in beliebiger Reihenfolge, Kontingent ab Erteilung,
# Kosten, U19, zweiter Spielbetrieb, Umwandlung, Express, Erneut senden, Tausch.
class GfLicenseRequestsTest < ActionDispatch::IntegrationTest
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

  def approve(player, team)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, team)['id'], license_status_id: License::APPROVED }, as: :json
  end

  def give_all_club_and_person_consents(request)
    request.consents.reload.each do |consent|
      next if consent.party == 'game_operation'

      GfLicenseRequestFlow.new(request.player, user: @admin, ph: { admin: [0] }).decide_consent!(consent, true)
    end
    request.reload
  end

  test 'Schalter aus: normaler Antrag ohne Zweitlizenz-Antrag' do
    Setting.current.update!(gf_license_requests_enabled: false)
    Setting.flush_current_cache
    player = member
    login_as(@vm_b)
    request_second(player, role: nil)
    assert_response :success
    assert_equal 0, GfLicenseRequest.count
  end

  test 'Antrag: Rolle Pflicht, Zustimmungen ohne doppelte, nicht spielberechtigt, SBK erst nach Zustimmungen' do
    player = member
    login_as(@vm_b)
    request_second(player, role: nil)
    assert_response :unprocessable_entity
    assert_match(/Erst- oder Zweitlizenz/, response.parsed_body['message'])

    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_response :success
    assert response.parsed_body['second_license']
    assert_empty response.parsed_body['blocked']
    assert_not response.parsed_body['override_allowed']

    request_second(player)
    assert_response :success
    assert_enqueued_email_with GfLicenseRequestMailer, :person_consent, args: [GfLicenseRequest.sole.consents.find_by(party: 'person')]
    request = GfLicenseRequest.sole
    assert_equal 'pending_consents', request.status
    assert_equal %w[home_club person], request.consents.map(&:party).sort
    assert_equal request.id, lic(player, @team_b)[GfLicenseRequest::LICENSE_KEY]
    result = GfPlayability.check(player.reload, lic(player, @team_b), @vl, @team_b)
    assert_equal 'gf_second_license_pending', result.code

    login_as(@sbk)
    approve(player, @team_b)
    assert_response :unprocessable_entity
    assert_match(/noch nicht vollständig/, response.parsed_body['message'])

    login_as(@vm_a)
    home = request.consents.find_by(party: 'home_club')
    post "/api/v2/user/gf_license_consents/#{home.id}/decide", params: { given: true }, as: :json
    assert_response :success

    person = request.consents.find_by(party: 'person')
    token = person.issue_token!
    post '/api/v2/public/gf_consent/view', params: { token: }, as: :json
    assert_response :success
    assert_equal 'Team B', response.parsed_body['team_name']
    post '/api/v2/public/gf_consent', params: { token:, decision: 'approve' }, as: :json
    assert_response :success
    assert_equal 'ready', request.reload.status

    login_as(@sbk)
    approve(player, @team_b)
    assert_response :success
    assert_equal 'approved', request.reload.status
    assert_equal 'zweitlizenz', lic(player, @team_b)['gf_role']
    assert_equal 'erstlizenz', lic(player, @team_a)['gf_role']
    assert_nil lic(player, @team_b)[GfLicenseRequest::LICENSE_KEY]
    assert_equal %w[assign], GfLicensePair.active_for(player.id, 18, false).events.map(&:kind)
  end

  test 'Reihenfolge egal: neue Lizenz zuerst erteilt, Rolle wirkt mit der bestehenden' do
    player = member(status_a: License::REQUESTED)
    login_as(@vm_b)
    request_second(player, role: 'erstlizenz')
    assert_response :success
    give_all_club_and_person_consents(GfLicenseRequest.sole)

    login_as(@sbk)
    approve(player, @team_b)
    assert_response :success
    assert_nil lic(player, @team_b)['gf_role'], 'einzige Ligalizenz ohne Rolle'

    approve(player, @team_a)
    assert_response :success
    assert_equal 'erstlizenz', lic(player, @team_b)['gf_role']
    assert_equal 'zweitlizenz', lic(player, @team_a)['gf_role']
    assert_equal 0, player.reload.gf_swap_count(18, false)
  end

  def reject(player, team, free: nil)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, team)['id'], license_status_id: License::DENIED, reason: 'Kontingent',
                   free_of_charge: free }.compact, as: :json
  end

  test 'Kontingent zählt erst die Erteilung; bei vollem Kontingent darf die SBK kostenfrei ablehnen' do
    @sa.update!(gf_quota_limit: 1)
    first = member
    second = member
    login_as(@vm_b)
    request_second(first)
    assert_response :success
    get "/api/v2/user/players/#{second.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_empty response.parsed_body['blocked'], 'offene Anträge sperren nicht'
    assert_equal 1, response.parsed_body['open_requests'].first['open']
    request_second(second)
    assert_response :success
    first_request, second_request = GfLicenseRequest.order(:id).to_a
    give_all_club_and_person_consents(first_request)
    give_all_club_and_person_consents(second_request)

    login_as(@sbk)
    reject(second, @team_b, free: true)
    assert_response :forbidden, 'ohne volles Kontingent keine kostenfreie Ablehnung'
    approve(first, @team_b)
    assert_response :success
    approve(second, @team_b)
    assert_response :unprocessable_entity
    assert_match(/Kontingent erreicht/, response.parsed_body['message'])

    get '/api/v2/admin/gf_license_requests'
    assert response.parsed_body.find { |r| r['id'] == second_request.id }['free_rejection_allowed']
    reject(second, @team_b, free: true)
    assert_response :success
    assert License.free_rejection?(lic(second, @team_b))
    assert_equal 'rejected', second_request.reload.status
  end

  test 'Rückzug wie beim normalen Antrag: in der Karenzzeit gelöscht, danach kostenpflichtig' do
    early = member
    late = member
    login_as(@vm_b)
    request_second(early)
    request_second(late)
    early_request, late_request = GfLicenseRequest.order(:id).to_a

    post "/api/v2/user/gf_license_requests/#{early_request.id}/withdraw", as: :json
    assert_response :success
    assert_nil lic(early, @team_b), 'in der Karenzzeit ersatzlos gelöscht'
    assert_equal 'withdrawn', early_request.reload.status

    travel 2.hours
    post "/api/v2/user/gf_license_requests/#{late_request.id}/withdraw", as: :json
    assert_response :success
    assert_equal License::WITHDRAWN, License.current_status_id(lic(late, @team_b))
    assert_not License.free_rejection?(lic(late, @team_b))
  end

  test 'Kind-LV erbt das Kontingent vom Verbund' do
    @sa.update!(gf_quota_limit: 0)
    child = create(:state_association, parent: @sa)
    go_child = create(:game_operation, state_association: child)
    league = create(:league, game_operation: go_child, league_modus: 'league', league_class_id: 'll')
    team = create(:team, league:, club: @club_b)
    assert_equal 0, GfQuota.rules_for(team).limit
  end

  test 'U19: Zweitlizenz nicht erlaubt, wenn ein Spielbetrieb sie ausschließt' do
    @sa.update!(gf_quota_u19_second_allowed: false)
    player = member(birthdate: '2008-03-01')
    login_as(@vm_b)
    request_second(player)
    assert_response :unprocessable_entity
    assert_match(/U19/, response.parsed_body['message'])
  end

  test 'zweiter Spielbetrieb: SBK entscheidet nach den Vereinen, Ablehnung ist kostenpflichtig' do
    sa2 = create(:state_association, sbk_email: 'sbk-2@example.org')
    go2 = create(:game_operation, state_association: sa2)
    league = create(:league, game_operation: go2, league_modus: 'league', league_class_id: 'rl')
    team_c = create(:team, league:, club: @club_b, name: 'Team C')
    sbk2 = create(:user, :sbk_scoped, game_operation_id: go2.id)
    player = member
    login_as(@vm_b)
    request_second(player, team_c)
    assert_response :success
    request = GfLicenseRequest.sole
    sbk_consent = request.consents.find_by(party: 'game_operation')
    assert_equal @go.id, sbk_consent.game_operation_id, 'SBK der bestehenden Lizenz'

    login_as(@sbk)
    post "/api/v2/admin/gf_license_consents/#{sbk_consent.id}/decide", params: { given: true }, as: :json
    assert_response :unprocessable_entity
    assert_match(/sobald Person und Vereine/, response.parsed_body['message'])

    give_all_club_and_person_consents(request)
    login_as(sbk2)
    get '/api/v2/admin/gf_license_requests'
    ids = response.parsed_body.map { |r| r['id'] }
    assert_equal [request.id], ids
    post "/api/v2/admin/gf_license_consents/#{sbk_consent.id}/decide", params: { given: true }, as: :json
    assert_response :forbidden

    login_as(@sbk)
    post "/api/v2/admin/gf_license_consents/#{sbk_consent.id}/decide",
         params: { given: false, reason: 'Kontingent LV', free_of_charge: true }, as: :json
    assert_response :forbidden, 'kostenfrei nur bei vollem Kontingent'
    post "/api/v2/admin/gf_license_consents/#{sbk_consent.id}/decide", params: { given: false, reason: 'Kontingent LV' },
                                                                      as: :json
    assert_response :success
    assert_equal 'rejected', request.reload.status
    assert_equal License::DENIED, License.current_status_id(lic(player, team_c))
    assert_not License.free_rejection?(lic(player, team_c))
  end

  test 'bestehende Lizenz endet: Zweitlizenz-Antrag wird normaler Antrag' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole

    login_as(@admin)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, @team_a)['id'], license_status_id: License::DELETED, reason: 'Fehler' },
         as: :json
    assert_response :success
    assert_equal 'converted', request.reload.status
    assert_nil lic(player, @team_b)[GfLicenseRequest::LICENSE_KEY]
    assert_equal License::REQUESTED, License.current_status_id(lic(player, @team_b))
  end

  test 'kein Verfall; Express meldet sich bei der SBK erst, wenn alle Zustimmungen vorliegen' do
    @sa.update!(express_license_enabled: true)
    create(:game_day, league: @vl, date: (Date.current + 1).to_s)
    player = member
    login_as(@vm_b)
    post "/api/v2/user/players/#{player.id}/request_license",
         params: { team_id: @team_b.id, gf_requested_role: 'zweitlizenz', express: true }, as: :json
    assert_response :success
    express_jobs = -> { enqueued_jobs.count { |j| j[:args].to_s.include?('express_license_requested') } }
    assert_equal 0, express_jobs.call, 'keine Express-Mail, solange Zustimmungen fehlen'
    assert lic(player, @team_b)['express']
    request = GfLicenseRequest.sole
    assert_equal @vl.id, request.data['express_league_id']
    assert_not request.data['express_notified']

    travel 60.days
    assert_equal 'pending_consents', request.reload.status, 'bleibt offen wie jeder Lizenzantrag'

    give_all_club_and_person_consents(request)
    GfLicenseRequestNotifier.after_consent(request)
    assert_equal 'ready', request.status
    assert request.reload.data['express_notified']
    assert_equal 1, express_jobs.call
  end

  test 'Erneut senden: Admin und erteilende SBK; andere Adresse nur Admin, neuer Link' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    person = request.consents.find_by(party: 'person')
    assert_equal 'person@example.org', person.last_sent_to
    old_token = person.issue_token!

    post "/api/v2/admin/gf_license_consents/#{person.id}/resend", params: { email: 'neu@example.org' }, as: :json
    assert_response :forbidden

    login_as(create(:user, :sbk_scoped, game_operation_id: create(:game_operation).id))
    post "/api/v2/admin/gf_license_consents/#{person.id}/resend", params: { email: 'neu@example.org' }, as: :json
    assert_response :forbidden

    login_as(@sbk)
    post "/api/v2/admin/gf_license_consents/#{person.id}/resend", params: { email: 'sbk@example.org' }, as: :json
    assert_response :forbidden, 'die SBK sendet nur an die hinterlegte Adresse'
    post "/api/v2/admin/gf_license_consents/#{person.id}/resend", as: :json
    assert_response :too_many_requests, 'höchstens alle 10 Minuten'
    travel 11.minutes
    post "/api/v2/admin/gf_license_consents/#{person.id}/resend", as: :json
    assert_response :success
    assert_equal 'person@example.org', person.reload.last_sent_to

    login_as(@admin)
    post "/api/v2/admin/gf_license_consents/#{person.id}/resend", params: { email: 'kaputt' }, as: :json
    assert_response :unprocessable_entity
    perform_enqueued_jobs do
      post "/api/v2/admin/gf_license_consents/#{person.id}/resend", params: { email: 'neu@example.org' }, as: :json
    end
    assert_response :success
    assert_equal 'neu@example.org', person.reload.email
    assert_equal 'neu@example.org', person.last_sent_to
    assert_nil GfLicenseConsent.find_by_token(old_token), 'der alte Link gilt nicht mehr'
    assert response.parsed_body['consents'].find { |c| c['id'] == person.id }['may_resend']
  end

  test 'Tausch: SBK tauscht nicht mehr direkt; Antrag mit Zustimmungen und SBK, dann getauscht' do
    player = create(:player, email: 'person@example.org',
                             clubs: [{ 'club_id' => @club_a.id, 'home_club' => true,
                                       'created_at' => 1.year.ago.iso8601 }],
                             with_licenses: [{ team: @team_a, gf_role: 'erstlizenz' },
                                             { team: @team_b, gf_role: 'zweitlizenz' }])
    GfRoleAssignment.new(player, user: @admin, ph: { admin: [0] }).send(:adopt_legacy_pair, 18, false)

    login_as(@sbk)
    post "/api/v2/admin/players/#{player.id}/set_gf_license_role",
         params: { license_id: lic(player, @team_a)['id'], gf_role: 'zweitlizenz' }, as: :json
    assert_response :unprocessable_entity
    assert_match(/Tauschantrag/, response.parsed_body['message'])

    login_as(@vm_b)
    post '/api/v2/user/gf_license_requests/swap',
         params: { player_id: player.id, license_id: lic(player, @team_b)['id'], team_id: @team_b.id }, as: :json
    assert_response :success
    request = GfLicenseRequest.sole
    assert_equal %w[game_operation home_club person], request.consents.map(&:party).sort

    give_all_club_and_person_consents(request)
    login_as(@sbk)
    sbk_consent = request.consents.find_by(party: 'game_operation')
    post "/api/v2/admin/gf_license_consents/#{sbk_consent.id}/decide", params: { given: true }, as: :json
    assert_response :success
    assert_equal 'approved', request.reload.status
    assert_equal 'erstlizenz', lic(player, @team_b)['gf_role']
    assert_equal 1, player.reload.gf_swap_count(18, false)
  end

  test 'Teamseite: Stand des Kontingents für das eigene Team' do
    @sa.update!(gf_quota_limit: 6)
    player = member
    login_as(@vm_b)
    request_second(player)

    get "/api/v2/user/teams/#{@team_b.id}/gf_quota"
    assert_response :success
    body = response.parsed_body
    assert_equal 6, body['limit']
    assert_equal 0, body['used'], 'ein offener Antrag zählt noch nicht'
    assert_equal 1, body['open_requests']

    get "/api/v2/user/teams/#{@team_a.id}/gf_quota"
    assert_response :success, 'ohne Recht leer statt 403 (sonst Startseite)'
    assert_nil response.parsed_body['rules']

    # Der Schalter steuert die Maske im Team-Lizenzwesen.
    get "/api/v2/user/team/#{@team_b.id}/licenses"
    assert_response :success
    assert response.parsed_body['gf_requests_enabled']
    assert response.parsed_body['gf_may_request_swap']
    login_as(@sbk)
    get "/api/v2/user/team/#{@team_b.id}/licenses"
    assert_not response.parsed_body['gf_may_request_swap'], 'kein Tauschantrag durch die SBK'
  end

  test 'Einstellungen: Schalter und FD-Kontingent nur durch den Admin' do
    login_as(@sbk)
    get '/api/v2/admin/settings/gf_requests'
    assert_response :success
    assert_equal 6, response.parsed_body['gf_quota_limit']
    put '/api/v2/admin/settings/gf_requests', params: { gf_quota_limit: 5 }, as: :json
    assert_response :forbidden

    lv_admin = create(:user, permissions: [{ 'user_group_id' => 1, 'game_operation_id' => @team_b.league.game_operation_id }])
    login_as(lv_admin)
    put '/api/v2/admin/settings/gf_requests', params: { gf_license_requests_enabled: false }, as: :json
    assert_response :forbidden, 'Admin eines Spielbetriebs ändert den bundesweiten Schalter nicht'

    login_as(@admin)
    put '/api/v2/admin/settings/gf_requests',
        params: { gf_license_requests_enabled: false, gf_quota_limit: '', gf_quota_top_classes: %w[1FBL] }, as: :json
    assert_response :success
    assert_not GfLicenseRequest.enabled?
    assert_nil Setting.current.gf_quota_limit
    assert_equal %w[1fbl], Setting.current.gf_quota_top_classes
  end

  test 'ohne Mail-Adresse: Verein lädt die Zustimmung der Person hoch; Admin bricht ab' do
    player = member(email: nil)
    login_as(@vm_b)
    request_second(player, gf_person_consent_form: true)
    request = GfLicenseRequest.sole
    person = request.consents.find_by(party: 'person')
    assert_nil person.email

    file = Rack::Test::UploadedFile.new(StringIO.new('%PDF-1.4'), 'application/pdf', original_filename: 'z.pdf')
    post "/api/v2/user/gf_license_consents/#{person.id}/upload", params: { file:, signer_name: 'Kim Muster' }
    assert_response :success
    assert_equal 'pending', person.reload.status, 'erst die Bestätigung zählt (#1087)'
    assert person.document.attached?

    login_as(@sbk)
    post "/api/v2/admin/gf_license_requests/#{request.id}/close", params: { reason: 'x' }, as: :json
    assert_response :forbidden
    login_as(@admin)
    post "/api/v2/admin/gf_license_requests/#{request.id}/close",
         params: { reason: 'Doppelt', free_of_charge: true }, as: :json
    assert_response :success
    assert_equal 'rejected', request.reload.status
    assert License.free_rejection?(lic(player, @team_b)), 'der Admin darf immer kostenfrei ablehnen'
  end

  # --- Review 23.12.2026 ---------------------------------------------------------

  test 'erneut beantragen nach Rückzug: neuer Zweitlizenz-Antrag mit Zustimmungen' do
    player = member
    login_as(@vm_b)
    request_second(player, role: 'erstlizenz')
    first = GfLicenseRequest.sole
    travel 2.hours
    post "/api/v2/user/gf_license_requests/#{first.id}/withdraw", as: :json
    assert_response :success

    travel 1.second
    post "/api/v2/user/players/#{player.id}/reenable_license_request",
         params: { license_id: lic(player, @team_b)['id'] }, as: :json
    assert_response :success
    second = GfLicenseRequest.where.not(id: first.id).sole
    assert_equal 'erstlizenz', second.requested_role, 'Rolle aus dem letzten Antrag'
    assert_equal 'pending_consents', second.status
    assert_equal second.id, lic(player, @team_b)[GfLicenseRequest::LICENSE_KEY]

    login_as(@sbk)
    approve(player, @team_b)
    assert_response :unprocessable_entity
    assert_match(/noch nicht vollständig/, response.parsed_body['message'])
  end

  test 'Ablehnung widerrufen durch die SBK: neuer Zweitlizenz-Antrag, Admin ausgenommen' do
    player = member
    other = member
    login_as(@vm_b)
    request_second(player)
    request_second(other)
    login_as(@sbk)
    [player, other].each { |p| reject(p, @team_b) }
    assert_equal 0, GfLicenseRequest.open.count

    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, @team_b)['id'], license_status_id: License::REQUESTED }, as: :json
    assert_response :success
    assert_equal 1, GfLicenseRequest.open.where(player_id: player.id).count

    login_as(@admin)
    travel 1.second
    post "/api/v2/admin/players/#{other.id}/handle_license_request",
         params: { license_id: lic(other, @team_b)['id'], license_status_id: License::REQUESTED }, as: :json
    assert_response :success
    assert_equal 0, GfLicenseRequest.open.where(player_id: other.id).count
  end

  test 'Tausch, Rückzug und Upload nur durch den Verein, nicht durch die SBK' do
    player = member(email: nil)
    login_as(@vm_b)
    request_second(player, gf_person_consent_form: true)
    request = GfLicenseRequest.sole
    person = request.consents.find_by(party: 'person')

    login_as(@sbk)
    post "/api/v2/user/gf_license_requests/#{request.id}/withdraw", as: :json
    assert_response :forbidden
    file = Rack::Test::UploadedFile.new(StringIO.new('%PDF-1.4'), 'application/pdf', original_filename: 'z.pdf')
    post "/api/v2/user/gf_license_consents/#{person.id}/upload", params: { file:, signer_name: 'Kim Muster' }
    assert_response :forbidden
    post '/api/v2/user/gf_license_requests/swap',
         params: { player_id: player.id, license_id: lic(player, @team_a)['id'], team_id: @team_a.id }, as: :json
    assert_response :forbidden
  end

  test 'Upload: nur ohne Adresse, nur PDF/PNG/JPEG; Download für Verein und SBK' do
    with_mail = member
    without = member(email: nil)
    login_as(@vm_b)
    request_second(with_mail)
    request_second(without, gf_person_consent_form: true)
    mail_request, upload_request = GfLicenseRequest.order(:id).to_a
    pdf = -> { Rack::Test::UploadedFile.new(StringIO.new('%PDF-1.4'), 'application/pdf', original_filename: 'z.pdf') }

    post "/api/v2/user/gf_license_consents/#{mail_request.consents.find_by(party: 'person').id}/upload",
         params: { file: pdf.call }
    assert_response :unprocessable_entity
    assert_match(/Link in ihrer E-Mail/, response.parsed_body['message'])

    person = upload_request.consents.find_by(party: 'person')
    text = Rack::Test::UploadedFile.new(StringIO.new('kein pdf'), 'application/pdf', original_filename: 'z.pdf')
    post "/api/v2/user/gf_license_consents/#{person.id}/upload", params: { file: text }
    assert_response :unprocessable_entity
    assert_match(/PDF-, PNG- oder JPEG/, response.parsed_body['message'])
    post "/api/v2/user/gf_license_consents/#{person.id}/upload", params: { file: pdf.call, signer_name: 'Kim Muster' }
    assert_response :success
    post "/api/v2/user/gf_license_consents/#{person.id}/upload", params: { file: pdf.call, signer_name: 'Kim Muster' }
    assert_response :unprocessable_entity, 'nicht ein zweites Mal'

    get "/api/v2/user/gf_license_consents/#{person.id}/document"
    assert_response :success
    assert_equal '%PDF-1.4', response.body
    login_as(@sbk)
    get "/api/v2/user/gf_license_consents/#{person.id}/document"
    assert_response :success
    login_as(@vm_a)
    get "/api/v2/user/gf_license_consents/#{person.id}/document"
    assert_response :forbidden
  end

  test 'Vorabprüfung nur für Vereinsmitglieder; Zustimmung nur mit eindeutigem Ja oder Nein' do
    outsider = create(:player, with_licenses: [{ team: @team_a }])
    login_as(@vm_b)
    get "/api/v2/user/players/#{outsider.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_response :unprocessable_entity

    player = member
    request_second(player)
    home = GfLicenseRequest.sole.consents.find_by(party: 'home_club')
    login_as(@vm_a)
    post "/api/v2/user/gf_license_consents/#{home.id}/decide", params: { given: '1' }, as: :json
    assert_response :unprocessable_entity
    assert_equal 'pending', home.reload.status

    get '/api/v2/user/gf_license_requests'
    assert(response.parsed_body.flat_map { |r| r['consents'] }.none? { |c| c.key?('last_sent_to') },
           'Empfängeradressen nicht für Vereine')
    login_as(@sbk)
    get '/api/v2/admin/gf_license_requests'
    assert(response.parsed_body.flat_map { |r| r['consents'] }.any? { |c| c.key?('last_sent_to') })
  end

  test 'Schalter aus: offene Anträge laufen weiter, neue entstehen nicht' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    Setting.current.update!(gf_license_requests_enabled: false)
    Setting.flush_current_cache

    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_equal({ 'second_license' => false }, response.parsed_body)
    get '/api/v2/user/gf_license_requests'
    assert_response :success
    assert_equal([request.id], response.parsed_body.map { |r| r['id'] })
    login_as(@vm_a)
    post "/api/v2/user/gf_license_consents/#{request.consents.find_by(party: 'home_club').id}/decide",
         params: { given: true }, as: :json
    assert_response :success
  end

  test 'Saisonwechsel nach vorn: offene Anträge enden, die neue Lizenz kostenpflichtig abgelehnt' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    person = request.consents.find_by(party: 'person')
    token = person.issue_token!
    Setting.current.update!(seasons: Setting.current.seasons.merge('19' => { 'name' => 'Saison 2026/27' }))

    login_as(@admin)
    get '/api/v2/admin/settings/season_switch_preview', params: { season_id: 19 }
    assert_equal 1, response.parsed_body['closing_gf_requests']
    patch '/api/v2/admin/settings/current_season', params: { season_id: 19 }, as: :json
    assert_response :success
    assert_equal 1, response.parsed_body['closed_gf_requests']
    assert_equal 'rejected', request.reload.status
    assert_equal License::DENIED, License.current_status_id(lic(player, @team_b))
    assert_not License.free_rejection?(lic(player, @team_b))
    assert_nil GfLicenseConsent.find_by_token(token), 'der Link gilt nicht mehr'
  end

  test 'Tausch aus dem Tauschantrag korrigiert nur der Admin' do
    player = create(:player, email: 'person@example.org',
                             clubs: [{ 'club_id' => @club_a.id, 'home_club' => true,
                                       'created_at' => 1.year.ago.iso8601 }],
                             with_licenses: [{ team: @team_a, gf_role: 'erstlizenz' },
                                             { team: @team_b, gf_role: 'zweitlizenz' }])
    GfRoleAssignment.new(player, user: @admin, ph: { admin: [0] }).send(:adopt_legacy_pair, 18, false)
    login_as(@vm_b)
    post '/api/v2/user/gf_license_requests/swap',
         params: { player_id: player.id, license_id: lic(player, @team_b)['id'], team_id: @team_b.id }, as: :json
    request = GfLicenseRequest.sole
    give_all_club_and_person_consents(request)
    GfLicenseRequestFlow.new(player, user: @sbk, ph: @sbk.permission_hash)
                        .decide_consent!(request.consents.find_by(party: 'game_operation'), true)
    assert_equal 'approved', request.reload.status

    pair = player.reload.gf_active_pair(18, false)
    assert_not GfRoleCorrection.new(player, user: @sbk, ph: @sbk.permission_hash).status(pair)[:allowed]
    assert GfRoleCorrection.new(player, user: @admin, ph: { admin: [0] }).status(pair)[:allowed]
  end

  test 'Teilgrenze: Kombinationen in den gewählten Ligaklassen' do
    @sa.update!(gf_quota_limit: 6, gf_quota_top_limit: 0, gf_quota_top_classes: %w[rl vl])
    player = member
    login_as(@vm_b)
    request_second(player)
    assert_response :unprocessable_entity
    assert_match(/Teilkontingent/, response.parsed_body['message'])

    @sa.update!(gf_quota_top_classes: %w[rl])
    request_second(player)
    assert_response :success
  end

  # --- Zweiter Review 23.12.2026 ---------------------------------------------

  test 'SBK erteilt eine abgelehnte zweite Ligalizenz nicht direkt, erst über „beantragt“' do
    player = member
    login_as(@vm_b)
    request_second(player)
    login_as(@sbk)
    reject(player, @team_b)
    travel 1.second
    approve(player, @team_b)
    assert_response :unprocessable_entity
    assert_match(/zuerst wieder auf „beantragt“/, response.parsed_body['message'])
    assert_equal License::DENIED, License.current_status_id(lic(player, @team_b))

    login_as(@admin)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, @team_b)['id'], license_status_id: License::APPROVED,
                   gf_role: 'zweitlizenz' }, as: :json
    assert_response :success, 'Admin ausgenommen'
  end

  test 'Kontingent: erteilter Antrag belegt den Platz, die bestehende Lizenz bleibt erteilbar' do
    @sa.update!(gf_quota_limit: 1)
    first = member(status_a: License::REQUESTED)
    other = member
    login_as(@vm_b)
    request_second(first)
    give_all_club_and_person_consents(GfLicenseRequest.sole)
    login_as(@sbk)
    approve(first, @team_b)
    assert_response :success

    login_as(@vm_b)
    get "/api/v2/user/players/#{other.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_match(/Kontingent erreicht/, response.parsed_body['blocked'].join, 'Platz ist vergeben')

    login_as(@sbk)
    approve(first, @team_a)
    assert_response :success
    assert lic(first, @team_a)['gf_role'].present?
  end

  test 'Rückzug über die Lizenzliste bei offenem Antrag: wie Antragsrückzug, nicht durch die SBK' do
    early = member
    late = member
    login_as(@vm_b)
    request_second(early)
    request_second(late)
    early_request, late_request = GfLicenseRequest.order(:id).to_a

    login_as(@sbk)
    get "/api/v2/user/team/#{@team_b.id}/licenses"
    row = response.parsed_body['current_requests'].find { |r| r['id'] == early.id }
    assert_not_nil row
    assert_not row['can_withdraw'], 'kein „zurückziehen“ für die SBK'
    post "/api/v2/user/players/#{early.id}/withdraw_license",
         params: { license_id: lic(early, @team_b)['id'] }, as: :json
    assert_response :unprocessable_entity, '422 statt 403: die Seite bleibt'

    login_as(@vm_b)
    post "/api/v2/user/players/#{early.id}/withdraw_license",
         params: { license_id: lic(early, @team_b)['id'] }, as: :json
    assert_response :success
    assert_nil lic(early, @team_b)
    assert_equal 'withdrawn', early_request.reload.status

    travel 2.hours
    post "/api/v2/user/players/#{late.id}/withdraw_license",
         params: { license_id: lic(late, @team_b)['id'] }, as: :json
    assert_response :success
    assert_equal License::WITHDRAWN, License.current_status_id(lic(late, @team_b))
    assert_equal 'withdrawn', late_request.reload.status
  end

  test 'Rolle beim Wiedereröffnen auch aus dem Antrag, in dem die Lizenz die bestehende war' do
    player = member(status_a: License::REQUESTED)
    login_as(@vm_b)
    request_second(player, role: 'zweitlizenz')
    first = GfLicenseRequest.sole
    login_as(@sbk)
    reject(player, @team_a)
    assert_equal 'converted', first.reload.status

    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, @team_a)['id'], license_status_id: License::REQUESTED }, as: :json
    assert_response :success
    second = GfLicenseRequest.where.not(id: first.id).sole
    assert_equal lic(player, @team_a)['id'].to_s, second.license_id.to_s
    assert_equal 'erstlizenz', second.requested_role, 'Team A war die Erstlizenz'
  end

  test 'Verein sendet die Anfrage an die Person an eine neue Adresse; dann kein Upload' do
    player = member(email: nil)
    login_as(@vm_b)
    request_second(player, gf_person_consent_form: true)
    person = GfLicenseRequest.sole.consents.find_by(party: 'person')
    get '/api/v2/user/gf_license_requests'
    row = response.parsed_body.first['consents'].find { |c| c['id'] == person.id }
    assert row['may_upload']
    assert row['may_resend']

    login_as(@vm_a)
    post "/api/v2/user/gf_license_consents/#{person.id}/resend", params: { email: 'eltern@example.org' }, as: :json
    assert_response :forbidden, 'nur der antragstellende Verein'
    login_as(@vm_b)
    post "/api/v2/user/gf_license_consents/#{person.id}/resend", params: { email: 'kaputt' }, as: :json
    assert_response :unprocessable_entity
    post "/api/v2/user/gf_license_consents/#{person.id}/resend", params: { email: 'eltern@example.org' }, as: :json
    assert_response :success
    assert_equal 'eltern@example.org', person.reload.email
    row = response.parsed_body['consents'].find { |c| c['id'] == person.id }
    assert_not row['may_upload'], 'mit Adresse stimmt die Person über den Link zu'
    assert_not row['may_download']
  end

  test 'Link der Person gilt nicht mehr, wenn der Antrag endet, auch aus der Warteschlange' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    person = request.consents.find_by(party: 'person')
    token = person.issue_token!
    post "/api/v2/user/gf_license_requests/#{request.id}/withdraw", as: :json
    assert_response :success
    post '/api/v2/public/gf_consent/view', params: { token: }, as: :json
    assert_response :not_found
    assert_nil GfLicenseRequestMailer.person_consent(person.reload).message.to,
               'keine Mail mehr mit neuem Link'
  end

  test 'Wiedereinstellen: vergangene Saison nur durch den Admin' do
    old_league = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'vl', season_id: 17)
    old_team = create(:team, league: old_league, club: @club_b)
    player = create(:player, clubs: [{ 'club_id' => @club_b.id, 'home_club' => true, 'created_at' => 2.years.ago.iso8601 }],
                             with_licenses: [{ team: old_team, status: License::WITHDRAWN }])
    login_as(@vm_b)
    post "/api/v2/user/players/#{player.id}/reenable_license_request",
         params: { license_id: lic(player, old_team)['id'] }, as: :json
    assert_response :unprocessable_entity
    assert_match(/vergangener Saisons/, response.parsed_body['message'])
  end

  # --- Dritter Review (23.12.2026) ----------------------------------------

  test 'Adresse der Person: Kontaktadresse des Vereins zählt nicht, Neusenden prüft sie' do
    @club_b.update!(contact_email: 'info@verein-b.example.org')
    @vm_b.update!(email: 'eltern-und-vm@example.org')
    player = member(email: 'Info@verein-b.example.org')
    login_as(@vm_b)
    request_second(player, gf_person_consent_form: true)
    assert_response :success
    person = GfLicenseRequest.sole.consents.find_by(party: 'person')
    assert_nil person.email, 'ohne Adresse lädt der Verein die Zustimmung hoch'
    assert_nil person.last_sent_at

    post "/api/v2/user/gf_license_consents/#{person.id}/resend", params: { email: 'info@verein-b.example.org' },
                                                                  as: :json
    assert_response :unprocessable_entity
    assert_match(/Kontaktadresse des Vereins/, response.parsed_body['message'])

    post "/api/v2/user/gf_license_consents/#{person.id}/resend", params: { email: @vm_b.email }, as: :json
    assert_response :success, 'Konto-Adressen sperren wir nicht (Elternteil als VM)'
    assert_equal @vm_b.id, person.reload.email_changed_by
    post "/api/v2/user/gf_license_consents/#{person.id}/resend", as: :json
    assert_response :too_many_requests

    login_as(@sbk)
    get '/api/v2/admin/gf_license_requests'
    row = response.parsed_body.first['consents'].find { |c| c['id'] == person.id }
    assert row['club_account_address'], 'die SBK sieht: Adresse eines Vereinskontos'
    assert row['email_changed_at'].present?
    assert row['email_changed_by_name'].present?
  end

  test 'Kontingent: erteilter Antrag zählt nicht mehr nach Ablehnung der bestehenden; Wiedereröffnen prüft' do
    @sa.update!(gf_quota_limit: 1)
    first = member(status_a: License::REQUESTED)
    other = member
    login_as(@vm_b)
    request_second(first)
    give_all_club_and_person_consents(GfLicenseRequest.sole)
    login_as(@sbk)
    approve(first, @team_b)
    assert_response :success
    reject(first, @team_a)
    assert_response :success

    login_as(@vm_b)
    get "/api/v2/user/players/#{other.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_empty response.parsed_body['blocked'], 'der Platz ist wieder frei'
    request_second(other)
    other_request = GfLicenseRequest.order(:id).last
    give_all_club_and_person_consents(other_request)
    login_as(@sbk)
    approve(other, @team_b)
    assert_response :success
    approve(other, @team_a) if lic(other, @team_a)['license_status_id'] != License::APPROVED

    travel 1.second
    post "/api/v2/admin/players/#{first.id}/handle_license_request",
         params: { license_id: lic(first, @team_a)['id'], license_status_id: License::REQUESTED }, as: :json
    assert_response :unprocessable_entity
    assert_match(/Kontingent erreicht/, response.parsed_body['message'])
  end

  test 'Wiedereröffnen in einer vergangenen Saison legt keinen Antrag an' do
    old_rl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'rl', season_id: 17)
    old_vl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'vl', season_id: 17)
    old_a = create(:team, league: old_rl, club: @club_a)
    old_b = create(:team, league: old_vl, club: @club_b)
    player = create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true,
                                       'created_at' => 2.years.ago.iso8601 },
                                     { 'club_id' => @club_b.id, 'home_club' => false,
                                       'created_at' => 2.years.ago.iso8601 }],
                             with_licenses: [{ team: old_a, status: License::APPROVED },
                                             { team: old_b, status: License::DENIED }])
    login_as(@sbk)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, old_b)['id'], license_status_id: License::REQUESTED }, as: :json
    assert_response :success
    assert_equal 0, GfLicenseRequest.count
  end

  test 'Reaktivierung mit offenem Antrag zurückziehen: kostenfrei zurück auf ungültig wg. Transfer' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    player.reload
    license = player.licenses.find { |l| l['team_id'].to_i == @team_b.id }
    license['history'].unshift({ 'license_status_id' => License::APPROVED, 'created_at' => 3.months.ago.iso8601 },
                               { 'license_status_id' => License::TRANSFER, 'created_at' => 2.months.ago.iso8601 })
    license['history'].last[License::REACTIVATION_KEY] = true
    player.save!(validate: false)
    assert License.pending_reactivation?(lic(player, @team_b))

    post "/api/v2/user/players/#{player.id}/withdraw_license",
         params: { license_id: lic(player, @team_b)['id'] }, as: :json
    assert_response :success
    assert_equal License::TRANSFER, License.current_status_id(lic(player, @team_b))
    assert_equal 'withdrawn', request.reload.status
  end

  test 'Erneut beantragen einer schon beantragten Lizenz wird abgewiesen (Doppelklick)' do
    player = member
    login_as(@vm_b)
    request_second(player)
    post "/api/v2/user/players/#{player.id}/reenable_license_request",
         params: { license_id: lic(player, @team_b)['id'] }, as: :json
    assert_response :unprocessable_entity
    assert_match(/bereits beantragt/, response.parsed_body['message'])
  end

  test 'Upload: scheitert das Speichern, hängt keine Datei an der Zustimmung' do
    player = member(email: nil)
    login_as(@vm_b)
    request_second(player, gf_person_consent_form: true)
    person = GfLicenseRequest.sole.consents.find_by(party: 'person')
    file = Rack::Test::UploadedFile.new(StringIO.new('%PDF-1.4 test'), 'application/pdf', original_filename: 'z.pdf')
    post "/api/v2/user/gf_license_consents/#{person.id}/upload", params: { file: }
    assert_response :unprocessable_entity
    assert_match(/Vor- und Nachnamen/, response.parsed_body['message'])
    assert_not person.reload.document.attached?
    assert_nil person.document_status
  end

  test 'Kopie einer Lizenz: abgelehnt und wieder erteilt ohne Zweitlizenz-Antrag' do
    player = member
    original = lic(player, @team_a)
    copy_team = create(:team, league: @vl, club: @club_a, name: 'Team A Fortführung')
    player.licenses << original.except('id', 'gf_role').merge(
      'id' => SecureRandom.uuid, 'team_id' => copy_team.id, License::COPIED_FROM_KEY => original['id'],
      'history' => [{ 'license_status_id' => License::DENIED, 'created_at' => 1.day.ago.iso8601 }]
    )
    player.save!(validate: false)

    login_as(@sbk)
    approve(player, copy_team)
    assert_response :success
    assert_equal 0, GfLicenseRequest.count
  end

  test 'Vorabprüfung beim erneuten Beantragen nennt einen schon bestehenden Antrag' do
    player = member
    login_as(@vm_b)
    request_second(player)
    get "/api/v2/user/players/#{player.id}/gf_second_license_check",
        params: { team_id: @team_b.id, license_id: lic(player, @team_b)['id'] }
    assert response.parsed_body['request_exists']
    get "/api/v2/user/players/#{player.id}/gf_second_license_check", params: { team_id: @team_b.id }
    assert_nil response.parsed_body['request_exists']
  end
  # --- Vierter Review (23.12.2026) ---

  def legacy_pair_player
    player = create(:player, email: 'person@example.org',
                             clubs: [{ 'club_id' => @club_a.id, 'home_club' => true,
                                       'created_at' => 1.year.ago.iso8601 }],
                             with_licenses: [{ team: @team_a, gf_role: 'erstlizenz' },
                                             { team: @team_b, gf_role: 'zweitlizenz' }])
    GfRoleAssignment.new(player, user: @admin, ph: { admin: [0] }).send(:adopt_legacy_pair, 18, false)
    player.reload
  end

  def request_swap(player)
    login_as(@vm_b)
    post '/api/v2/user/gf_license_requests/swap',
         params: { player_id: player.id, license_id: lic(player, @team_b)['id'], team_id: @team_b.id }, as: :json
    assert_response :success
    GfLicenseRequest.swaps.open.sole
  end

  test 'Team-Lizenzwesen kennzeichnet den offenen Tauschantrag auch beim anderen Verein' do
    player = legacy_pair_player
    flag = lambda do
      login_as(@vm_a)
      get "/api/v2/user/team/#{@team_a.id}/licenses"
      response.parsed_body['current_requests'].find { |p| p['id'] == player.id }['gf_swap_requested']
    end
    request = request_swap(player)
    assert_equal true, flag.call
    request.close!('withdrawn')
    assert_equal false, flag.call
  end

  test 'offener Tauschantrag endet, wenn die Kombination korrigiert oder gelöst wird' do
    player = legacy_pair_player
    request = request_swap(player)
    pair = player.gf_active_pair(18, false)
    pair.correct!(created_by: @admin.id, reason: 'Fehleingabe')
    assert_equal 'rejected', request.reload.status
    assert_match(/korrigiert/, request.decision_reason)

    second = request_swap(player.reload)
    player.gf_active_pair(18, false).dissolve!('admin', by: @admin.id)
    assert_equal 'rejected', second.reload.status
  end

  test 'Tausch entfällt, wenn sich die Zuordnung seit dem Antrag geändert hat' do
    player = legacy_pair_player
    request = request_swap(player)
    give_all_club_and_person_consents(request)
    request.update_columns(license_id: 'anders')
    GfLicenseRequestFlow.new(player.reload, user: @sbk, ph: @sbk.permission_hash)
                        .decide_consent!(request.consents.find_by(party: 'game_operation'), true)
    assert_not_equal 'approved', request.reload.status
    assert_equal 'zweitlizenz', lic(player, @team_b)['gf_role']
  end

  test 'kostenfrei ablehnen: SBK nur bei vollem Kontingent, auch über die Antragsübersicht' do
    player = member
    login_as(@vm_b)
    request_second(player)
    request = GfLicenseRequest.sole
    give_all_club_and_person_consents(request)

    login_as(@sbk)
    reject(player, @team_b, free: true)
    assert_response :forbidden
    assert_match(/vollem Kontingent/, response.parsed_body['message'])
    assert_equal License::REQUESTED, License.current_status_id(lic(player, @team_b))

    login_as(@admin)
    post "/api/v2/admin/gf_license_requests/#{request.id}/close",
         params: { reason: 'Test', free_of_charge: true }, as: :json
    assert_response :success
    assert License.free_rejection?(lic(player, @team_b))
    post "/api/v2/admin/gf_license_requests/#{request.id}/close", params: { reason: 'Test' }, as: :json
    assert_response :unprocessable_entity, 'zweites Schließen weist ab'
  end

  test 'Rückzug nach der Karenzzeit: nicht versandte Express-Gebühr entfällt' do
    @sa.update!(express_license_enabled: true)
    create(:game_day, league: @vl, date: (Date.current + 1).to_s)
    player = member
    login_as(@vm_b)
    post "/api/v2/user/players/#{player.id}/request_license",
         params: { team_id: @team_b.id, gf_requested_role: 'zweitlizenz', express: true }, as: :json
    assert_response :success
    request = GfLicenseRequest.sole
    travel 2.hours
    post "/api/v2/user/gf_license_requests/#{request.id}/withdraw", as: :json
    assert_response :success
    license = lic(player, @team_b)
    assert_not license['express']
    assert license['history'].last[License::EXPRESS_WAIVED_KEY]
    post "/api/v2/user/gf_license_requests/#{request.id}/withdraw", as: :json
    assert_response :unprocessable_entity
  end

  test 'nur ein offener Antrag je Person, Wettbewerb und Saison (Datenbank)' do
    player = member
    login_as(@vm_b)
    request_second(player)
    existing = GfLicenseRequest.sole
    assert_raises(ActiveRecord::RecordNotUnique) do
      GfLicenseRequest.insert!(existing.attributes.except('id', 'created_at', 'updated_at')
                                                   .merge('license_id' => 'x', 'created_at' => Time.current,
                                                          'updated_at' => Time.current))
    end
  end

  test 'Minderjährige: Kontaktadresse eines Teams gilt nicht als Adresse der Erziehungsberechtigten' do
    @team_b.update!(contact_email: 'Team-B+eltern@example.org')
    player = member(birthdate: '2010-05-05', email: nil)
    login_as(@vm_b)
    post "/api/v2/user/players/#{player.id}/request_license",
         params: { team_id: @team_b.id, gf_requested_role: 'zweitlizenz', guardian_email: 'team-b@example.org' },
         as: :json
    assert_response :unprocessable_entity
    assert_match(/Kontaktadresse des Vereins/, response.parsed_body['message'])
    assert_equal 0, GfLicenseRequest.count
  end

  test 'Neusenden an eine geänderte Adresse ohne Wartezeit, an dieselbe erst nach 10 Minuten' do
    player = member
    login_as(@vm_b)
    request_second(player)
    person = GfLicenseRequest.sole.consents.find_by(party: 'person')
    post "/api/v2/user/gf_license_consents/#{person.id}/resend", as: :json
    assert_response :too_many_requests
    post "/api/v2/user/gf_license_consents/#{person.id}/resend", params: { email: 'neu@example.org' }, as: :json
    assert_response :success
    assert_equal 'neu@example.org', person.reload.last_sent_to
  end

  test 'Link zur Zustimmung steht im Fragment, die Seite fragt per POST' do
    player = member
    login_as(@vm_b)
    perform_enqueued_jobs { request_second(player) }
    mail = ActionMailer::Base.deliveries.last
    body = mail.html_part ? mail.html_part.body.to_s : mail.body.to_s
    assert_match(/zweitlizenz-bestaetigung#token=/, body)
    assert_no_match(/zweitlizenz-bestaetigung\?token=/, body)
    assert_raises(ActionController::RoutingError) { get '/api/v2/public/gf_consent', params: { token: 'x' } }
  end

  test 'Antragsübersicht zeigt keine Anträge vergangener Saisons' do
    player = member
    login_as(@vm_b)
    request_second(player)
    GfLicenseRequest.sole.update_columns(season_id: 17)
    login_as(@admin)
    get '/api/v2/admin/gf_license_requests'
    assert_response :success
    assert_empty response.parsed_body
  end

  test 'Saisonwechsel nach vorn entwertet Lizenzen aus Freigaben, zurück stellt Kombinationen wieder her' do
    ende = Setting.berlin_zone.local(2026, 7, 31).end_of_day
    clubs = [{ 'club_id' => @club_a.id, 'home_club' => true, 'created_at' => 1.year.ago.iso8601 },
             { 'club_id' => @club_b.id, 'home_club' => false, 'valid_until' => ende,
               Player::RELEASE_SEASON_KEY => 18, Player::RELEASE_FORMAL_END_KEY => ende }]
    player = create(:player, clubs:,
                    with_licenses: [{ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' }])
    GfRoleAssignment.new(player, user: @admin, ph: { admin: [0] }).send(:adopt_legacy_pair, 18, false)
    next_league = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'vl', season_id: '19')
    next_team = create(:team, league: next_league, club: @club_b)
    player.reload.licenses << { 'id' => SecureRandom.uuid, 'team_id' => next_team.id, 'season_id' => '19',
                                'history' => [{ 'license_status_id' => License::APPROVED,
                                                'created_at' => Time.current.iso8601 }] }
    player.save!(validate: false)
    Setting.current.update!(seasons: Setting.current.seasons.merge('19' => { 'name' => 'Saison 2026/27' }))

    login_as(@admin)
    get '/api/v2/admin/settings/season_switch_preview', params: { season_id: 19 }
    assert_equal 1, response.parsed_body['withdrawing_release_licenses']
    patch '/api/v2/admin/settings/current_season', params: { season_id: 19 }, as: :json
    assert_response :success
    assert_equal 1, response.parsed_body['withdrawn_release_licenses']
    assert_equal License::WITHDRAWN, License.current_status_id(lic(player, next_team))
    assert_nil player.reload.gf_active_pair(18, false), 'Kombination endet mit der Saison'

    patch '/api/v2/admin/settings/current_season', params: { season_id: 18 }, as: :json
    assert_response :success
    assert player.reload.gf_active_pair(18, false), 'Rückwechsel stellt die Kombination wieder her'
  end

  test 'Zuordnung durch die FD-Administration korrigiert nur der Admin' do
    player = member(status_a: License::APPROVED)
    login_as(@vm_b)
    request_second(player, role: 'zweitlizenz')
    give_all_club_and_person_consents(GfLicenseRequest.sole)
    login_as(@admin)
    approve(player, @team_b)
    assert_response :success
    pair = player.reload.gf_active_pair(18, false)
    sbk_status = GfRoleCorrection.new(player, user: @sbk, ph: @sbk.permission_hash).status(pair)
    assert_not sbk_status[:allowed]
    assert_match(/FD-Administration/, GfRoleCorrection.new(player, user: @sbk, ph: @sbk.permission_hash)
                                                     .send(:message, sbk_status))
  end

  test 'dritte Ligalizenz: Admin erteilt mit Begründung als Ausnahme' do
    player = legacy_pair_player
    team_c = create(:team, league: @vl, club: @club_a, name: 'Team C')
    player.licenses << { 'id' => SecureRandom.uuid, 'team_id' => team_c.id, 'season_id' => '18',
                         'history' => [{ 'license_status_id' => License::REQUESTED,
                                         'created_at' => Time.current.iso8601 }] }
    player.save!(validate: false)
    login_as(@admin)
    approve(player, team_c)
    assert_response :unprocessable_entity
    assert_match(/Begründung der Ausnahme/, response.parsed_body['message'])
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, team_c)['id'], license_status_id: License::APPROVED,
                   gf_exception_reason: 'geduldeter Fall § 6.3.c' }, as: :json
    assert_response :success
    assert_equal 'geduldeter Fall § 6.3.c', lic(player, team_c).dig('gf_exception', 'reason')
    assert_equal License::APPROVED, License.current_status_id(lic(player, team_c))
  end

  test 'Kontingent-Box: ohne Recht oder außerhalb des GF-Ligenwettbewerbs ausgeblendet' do
    login_as(@vm_a)
    get "/api/v2/user/teams/#{@team_b.id}/gf_quota"
    assert_response :success
    assert_equal false, response.parsed_body['may_view']

    get "/api/v2/user/teams/#{@team_a.id}/gf_quota"
    assert_response :success
    assert_equal true, response.parsed_body['may_view']

    youth = create(:league, game_operation: @go, league_modus: 'league', age_group: 'U17')
    youth_team = create(:team, league: youth, club: @club_a)
    get "/api/v2/user/teams/#{youth_team.id}/gf_quota"
    assert_equal false, response.parsed_body['may_view']
  end

  test 'Zusammenführen: offener Antrag der Dublette endet, ihre neue Lizenz wird zurückgezogen' do
    master = member
    dup = member
    login_as(@vm_b)
    request_second(master)
    request_second(dup)
    master_request, dup_request = GfLicenseRequest.order(:id).to_a
    dup_lic_id = lic(dup, @team_b)['id']
    # Andere Teams als beim Master: Die Lizenzen der Dublette bleiben
    # eigenständig, und das Trennen ist eindeutig.
    team_c = create(:team, league: @vl, club: @club_b, name: 'Team C')
    team_d = create(:team, league: @rl, club: @club_a, name: 'Team D')
    dup.licenses.find { |l| l['id'] == dup_lic_id }['team_id'] = team_c.id
    dup.licenses.find { |l| l['team_id'].to_i == @team_a.id }['team_id'] = team_d.id
    dup.save!(validate: false)

    dup.reload.merge_into!(master.reload, @admin.id)
    assert_equal 'withdrawn', dup_request.reload.status
    assert_equal 'pending_consents', master_request.reload.status
    moved = master.reload.licenses.find { |l| l['id'] == dup_lic_id }
    assert License.free_rejection?(moved), 'kostenfrei beendet, die Bereinigung kostet den Verein nichts'
    assert_nil moved[GfLicenseRequest::LICENSE_KEY]

    dup.reload.unmerge_from!(@admin.id)
    back = dup.reload.licenses.find { |l| l['id'] == dup_lic_id }
    assert License.free_rejection?(back), 'nach dem Trennen nicht wieder „beantragt“'
    assert_nil back[GfLicenseRequest::LICENSE_KEY]
  end

  test 'Zusammenführen: Antrag der Dublette für ein Team des Masters zieht dessen Lizenz nicht zurück' do
    master = member
    dup = member
    login_as(@vm_b)
    request_second(dup)
    master_b = { 'id' => SecureRandom.uuid, 'team_id' => @team_b.id, 'season_id' => '18',
                 'history' => [{ 'license_status_id' => License::APPROVED, 'created_at' => 1.month.ago.iso8601 }] }
    master.update_columns(licenses: master.licenses + [master_b])
    team_c = create(:team, league: @vl, club: @club_a, name: 'Team C')
    GfLicenseRequest.create!(kind: 'second_license', player_id: master.id, season_id: 18, female: false,
                             requested_role: 'zweitlizenz', team_id: team_c.id, license_id: 'mx')

    dup.reload.merge_into!(master.reload, @admin.id)
    merged = master.reload.licenses.find { |l| l['id'] == master_b['id'] }
    assert_not_equal License::WITHDRAWN, License.current_status_id(merged)
    assert_not License.free_rejection?(merged)
    assert_nil merged[GfLicenseRequest::LICENSE_KEY], 'kein Verweis auf den beendeten Antrag'
    dup_request = GfLicenseRequest.find_by(player_id: master.id, team_id: @team_b.id)
    assert_equal 'Die Lizenz war bereits erteilt (Zusammenführung).', dup_request.decision_reason,
                 'vor dem Umhängen geschlossen, nicht als „Profile zusammengeführt“'
  end

  # Fund 30 (Staging-Test 28.12.2026): Die erteilte Lizenz des Masters fiel
  # durch den jüngeren Antrag der Dublette auf „beantragt“ zurück.
  test 'Zusammenführen: erteilte Lizenz des Masters bleibt erteilt, Antrag der Dublette endet' do
    master = member
    dup = member
    master_b = { 'id' => SecureRandom.uuid, 'team_id' => @team_b.id, 'season_id' => '18',
                 'history' => [{ 'license_status_id' => License::APPROVED, 'created_at' => 1.month.ago.iso8601 }] }
    master.update_columns(licenses: master.licenses + [master_b])
    login_as(@vm_b)
    request_second(dup)
    assert_response :success
    dup_request = GfLicenseRequest.sole

    dup.reload.merge_into!(master.reload, @admin.id)
    merged = master.reload.licenses.find { |l| l['id'] == master_b['id'] }
    assert_equal License::APPROVED, License.current_status_id(merged)
    assert_nil merged[GfLicenseRequest::LICENSE_KEY]
    assert_equal([License::REQUESTED], merged['merge_dropped_history'].map { |h| h['license_status_id'] })
    dup_request.reload
    assert_equal 'withdrawn', dup_request.status
    assert_equal 'Die Lizenz war bereits erteilt (Zusammenführung).', dup_request.decision_reason
    assert_equal master.id, dup_request.player_id
    assert_nil GfPlayability.check(master, merged, @vl, @team_b)
  end

  # Review zu Fund 30 (29.12.2026): Lag der Antrag vor der Erteilung, blieb er
  # offen und sein Verweis stand an der erteilten Lizenz.
  test 'Zusammenführen: Antrag vor der Erteilung endet trotzdem, kein Verweis an der erteilten Lizenz' do
    master = member
    dup = member
    login_as(@vm_b)
    request_second(dup)
    assert_response :success
    dup_request = GfLicenseRequest.sole
    master_b = { 'id' => SecureRandom.uuid, 'team_id' => @team_b.id, 'season_id' => '18',
                 'history' => [{ 'license_status_id' => License::APPROVED, 'created_at' => 1.minute.from_now.iso8601 }] }
    master.update_columns(licenses: master.licenses + [master_b])

    dup.reload.merge_into!(master.reload, @admin.id)
    merged = master.reload.licenses.find { |l| l['id'] == master_b['id'] }
    assert_equal License::APPROVED, License.current_status_id(merged)
    assert_nil merged[GfLicenseRequest::LICENSE_KEY]
    assert_nil merged['merge_dropped_history'], 'nichts lag nach der Erteilung'
    assert_equal 'withdrawn', dup_request.reload.status
    assert_equal 'Die Lizenz war bereits erteilt (Zusammenführung).', dup_request.decision_reason
  end

  test 'Zusammenführen: erteilte Lizenz der Dublette schlägt den offenen Antrag des Masters' do
    master = member
    dup = member
    dup_b = { 'id' => SecureRandom.uuid, 'team_id' => @team_b.id, 'season_id' => '18',
              'history' => [{ 'license_status_id' => License::APPROVED, 'created_at' => 1.month.ago.iso8601 }] }
    dup.update_columns(licenses: dup.licenses + [dup_b])
    login_as(@vm_b)
    request_second(master)
    assert_response :success
    master_request = GfLicenseRequest.sole

    dup.reload.merge_into!(master.reload, @admin.id)
    merged = lic(master, @team_b)
    assert_equal License::APPROVED, License.current_status_id(merged)
    assert_nil merged[GfLicenseRequest::LICENSE_KEY]
    assert_equal 'withdrawn', master_request.reload.status
    assert_equal 'Die Lizenz war bereits erteilt (Zusammenführung).', master_request.decision_reason
  end

  test 'Zusammenführen: Kopie folgt der Hauptrundenlizenz des Masters' do
    main = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'rl')
    po = create(:league, game_operation: @go, league_modus: 'playoff', continuation_type: 'playoff',
                         league_ids_preround: [main.id])
    team_h = create(:team, league: main, club: @club_a)
    team_p = create(:team, league: po, club: @club_a, preround_team: team_h)
    master = create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true }], with_licenses: [{ team: team_h }])
    dup = create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true }],
                          with_licenses: [{ team: team_h }, { team: team_p }])
    dup_h = lic(dup, team_h)['id']
    dup.licenses.find { |l| l['team_id'].to_i == team_p.id }[License::COPIED_FROM_KEY] = dup_h
    dup.save!(validate: false)

    dup.reload.merge_into!(master.reload, @admin.id)
    master.reload
    assert_equal lic(master, team_h)['id'].to_s, lic(master, team_p)[License::COPIED_FROM_KEY].to_s
    master.save!(validate: false)
    assert_equal License::APPROVED, License.current_status_id(lic(master, team_p)), 'Kopie bleibt erteilt'
  end
end
