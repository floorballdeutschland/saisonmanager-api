require 'test_helper'

# Eigene Regeln eines Landesverbands (#1063): Altersgrenze für Zweitlizenzen in
# Herrenligen, Tausch nur im selben Verein, Postfach für die Anträge.
class GfAssociationRulesTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    travel_to(Time.zone.local(2025, 11, 3, 12))
    create(:setting, current_season_id: '18')
    Setting.current.update!(gf_license_requests_enabled: true)
    Setting.flush_current_cache
    AgeClass.seed_defaults!
    @lv = create(:state_association, name: 'LV Ost', sbk_email: 'sbk-lv@example.org')
    @fd_sa = create(:state_association, sbk_email: 'sbk-fd@example.org')
    @lv_go = create(:game_operation, state_association: @lv)
    @fd_go = create(:game_operation, national: true, state_association: @fd_sa)
    @club_a = create(:club)
    @club_b = create(:club)
    @fd_team = team(@club_a, @fd_go, '2fbl')
    @lv_team = team(@club_b, @lv_go, 'rl')
    @vm_a = create(:user, :vm, club_id: @club_a.id)
    @vm_b = create(:user, :vm, club_id: @club_b.id)
    @limit = Date.new(Setting.season_start_year(18) - 20, 1, 1)
  end

  test 'über U21: Antrag im Landesverband wird ohne Lizenz und Gebühr abgewiesen' do
    @lv.update!(second_license_men_max_class: 'U21')
    player = person(@fd_team, birthdate: @limit - 1)
    request_second(player, @lv_team, @vm_b)
    assert_response :unprocessable_entity
    assert_match(/LV Ost gibt es nur bis zur Altersklasse U21 \(geboren ab 01\.01\.#{@limit.year}/, response.parsed_body['message'])
    assert_equal 0, GfLicenseRequest.count
    assert_equal 1, player.reload.licenses.size
  end

  test 'am Stichtag geboren ist noch U21; ohne Eintrag gibt es keine Grenze' do
    older = person(@fd_team, birthdate: @limit - 1)
    request_second(older, @lv_team, @vm_b)
    assert_response :success

    @lv.update!(second_license_men_max_class: 'U21')
    request_second(person(@fd_team, birthdate: @limit), @lv_team, @vm_b)
    assert_response :success
  end

  test 'die Grenze gilt auch, wenn die neue Lizenz in einer FD-Liga liegt, und im Verbund' do
    @lv.update!(second_license_men_max_class: 'U21')
    member = create(:state_association, parent: @lv)
    other = team(@club_b, create(:game_operation, state_association: member), 'vl')
    request_second(person(other, birthdate: @limit - 1), @fd_team, @vm_a)
    assert_response :unprocessable_entity
    assert_match(/Altersklasse U21/, response.parsed_body['message'])
  end

  test 'Damenligen haben keine Altersgrenze' do
    @lv.update!(second_license_men_max_class: 'U21')
    fd = team(@club_a, @fd_go, '1fbl', female: true)
    lv = team(@club_b, @lv_go, 'rl', female: true)
    request_second(person(fd, birthdate: @limit - 1, gender: 'W'), lv, @vm_b)
    assert_response :success
  end

  test 'die Erteilung prüft die Altersgrenze erneut' do
    player = person(@fd_team, birthdate: @limit - 1)
    flow = GfLicenseRequestFlow.new(player, user: @vm_b, ph: {})
    assert_empty flow.quota_reasons(@lv_team, @fd_team, 18)
    @lv.update!(second_license_men_max_class: 'U21')
    assert_match(/U21/, GfLicenseRequestFlow.new(Player.find(player.id), user: @vm_b, ph: {})
                                            .quota_reasons(Team.find(@lv_team.id), @fd_team, 18).sole)
  end

  test 'Tausch zwischen zwei Vereinen gesperrt, im selben Verein und ohne Schalter möglich' do
    player = pair(@fd_team, @lv_team)
    assert_nil swap_reason(player, @lv_team)
    @lv.update!(gf_swap_within_club_only: true)
    assert_match(/bei LV Ost nicht möglich, dafür ist ein Transfer nötig/, swap_reason(player, @lv_team))

    login_as(@vm_a)
    get "/api/v2/user/players/#{player.id}/gf_swap_check",
        params: { license_id: license(player, @fd_team)['id'], team_id: @fd_team.id }
    assert_match(/dafür ist ein Transfer nötig/, response.parsed_body['blocked'].sole)
    get "/api/v2/user/players/#{player.id}/gf_swap_check",
        params: { license_id: license(player, @fd_team)['id'], team_id: @lv_team.id }
    assert_equal({}, response.parsed_body, 'fremde Mannschaft: kein Grund')
    post '/api/v2/user/gf_license_requests/swap',
         params: { player_id: player.id, license_id: license(player, @fd_team)['id'], team_id: @fd_team.id }, as: :json
    assert_response :unprocessable_entity
    assert_match(/Transfer/, response.parsed_body['message'])
    assert_equal 0, GfLicenseRequest.count

    own = team(@club_a, @lv_go, 'vl')
    assert_nil swap_reason(pair(@fd_team, own), own)
  end

  test 'Spielgemeinschaft: ein gemeinsamer Verein genügt' do
    @lv.update!(gf_swap_within_club_only: true)
    syndicate = team(@club_b, @lv_go, 'vl', syndicate: true, syndicate_clubs: [@club_a.id])
    assert_nil swap_reason(pair(@fd_team, syndicate), syndicate)
  end

  test 'Mails zu Anträgen gehen an das eigene Postfach, sonst an die SBK' do
    assert_equal 'sbk-fd@example.org', StateAssociation.second_license_email_for(@fd_sa)
    assert_equal StateAssociation::SBK_FALLBACK_EMAIL, StateAssociation.second_license_email_for(nil)
    @fd_sa.update!(second_license_email: ' dokumente@example.org ')
    assert_equal 'dokumente@example.org', StateAssociation.second_license_email_for(@fd_sa)
    assert_equal 'sbk-fd@example.org', StateAssociation.sbk_email_for(@fd_sa), 'andere Mails bleiben bei der SBK'

    player = person(@fd_team)
    request_second(player, @lv_team, @vm_b)
    request = GfLicenseRequest.sole
    perform_enqueued_jobs do
      request.consents.where.not(party: 'game_operation').find_each do |consent|
        GfLicenseRequestFlow.new(request.player, user: @vm_a, ph: { admin: [0] }).decide_consent!(consent, true)
      end
    end
    assert_equal 'dokumente@example.org', request.consents.find_by(party: 'game_operation').last_sent_to
    assert_includes ActionMailer::Base.deliveries.flat_map(&:to), 'dokumente@example.org'
  end

  test 'das Postfach erbt im Verbund, aber nicht von Floorball Deutschland' do
    @lv.update!(second_license_email: 'antrag-lv@example.org')
    @fd_sa.update!(second_license_email: 'dokumente@example.org')
    assert_equal 'antrag-lv@example.org', StateAssociation.second_license_email_for(create(:state_association, parent: @lv))
    below_fd = create(:state_association, parent: @fd_sa, sbk_email: 'sbk-kind@example.org')
    assert_equal 'sbk-kind@example.org', StateAssociation.second_license_email_for(below_fd)
  end

  test 'Verbandsmaske speichert; an Floorball Deutschland nur das Postfach' do
    login_as(create(:user, :admin))
    values = { second_license_email: 'x@example.org', second_license_men_max_class: 'U21', gf_swap_within_club_only: true }
    saved = ->(sa) { sa.reload.then { |a| values.keys.map { |key| a[key] } } }
    [@lv, @fd_sa].each do |sa|
      patch "/api/v2/admin/state_associations/#{sa.id}", params: { state_association: values }, as: :json
      assert_response :success
    end
    assert_equal ['x@example.org', 'U21', true], saved.call(@lv)
    assert_equal ['x@example.org', nil, false], saved.call(@fd_sa)

    patch "/api/v2/admin/state_associations/#{@lv.id}",
          params: { state_association: { second_license_email: '', second_license_men_max_class: '' } }, as: :json
    assert_equal [nil, nil, true], saved.call(@lv)
  end

  test 'nur gültige Werte' do
    assert_not @lv.update(second_license_men_max_class: 'U99')
    assert_not @lv.update(second_license_email: 'keine adresse')
  end

  private

  def team(club, game_operation, league_class, female: false, **attrs)
    create(:team, club:, league: create(:league, game_operation:, league_modus: 'league', league_class_id: league_class, female:), **attrs)
  end

  def person(team, **attrs)
    create(:player, email: 'person@example.org', with_licenses: [{ team:, status: License::APPROVED }], clubs: memberships, **attrs)
  end

  def pair(erst, zweit)
    player = create(:player, email: 'person@example.org', clubs: memberships,
                             with_licenses: [{ team: erst, gf_role: 'erstlizenz' }, { team: zweit, gf_role: 'zweitlizenz' }])
    GfRoleAssignment.new(player, user: @vm_a, ph: { admin: [0] }).send(:adopt_legacy_pair, 18, false)
    player.reload
  end

  def memberships
    [[@club_a, true], [@club_b, false]].map do |club, home|
      { 'club_id' => club.id, 'home_club' => home, 'created_at' => 1.year.ago.iso8601 }
    end
  end

  def license(player, team)
    player.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  def swap_reason(player, team)
    GfLicenseRequestFlow.new(Player.find(player.id), user: @vm_a, ph: {}).swap_blocked_reason(license(player, team), Team.find(team.id))
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end

  def request_second(player, team, user)
    login_as(user)
    post "/api/v2/user/players/#{player.id}/request_license",
         params: { team_id: team.id, gf_requested_role: 'zweitlizenz' }, as: :json
  end
end
