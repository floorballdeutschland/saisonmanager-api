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
    request.consents.reload.each { |c| assert_nil flow.decide_consent!(c, true) }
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
end
