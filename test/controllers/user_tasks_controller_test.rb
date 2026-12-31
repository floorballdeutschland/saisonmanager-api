require 'test_helper'

# Seite „Meine Aufgaben“ (GET user/tasks): wer welche Kachel bekommt und dass
# die Zahl der Liste entspricht, auf die sie führt.
class UserTasksControllerTest < ActionDispatch::IntegrationTest
  setup do
    travel_to(Time.zone.local(2025, 11, 3, 12))
    create(:setting, current_season_id: '18')
    @go = create(:game_operation)
    @other_go = create(:game_operation)
    @club = create(:club, state_association: @go.state_association)
    @other_club = create(:club, state_association: @other_go.state_association)
    @league = create(:league, game_operation: @go)
    @other_league = create(:league, game_operation: @other_go)
    @team = create(:team, league: @league, club: @club)
    @other_team = create(:team, league: @other_league, club: @other_club)

    @admin = create(:user, :admin)
    @sbk = create(:user, :sbk_scoped, game_operation_id: @go.id)
    @vm = create(:user, :vm, club_id: @club.id)
    @tm = create(:user, :tm, team_id: @team.id)
  end

  def tasks_for(user)
    reset!
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
    get '/api/v2/user/tasks'
    assert_response :success
    response.parsed_body['tasks'].index_by { |t| t['key'] }
  end

  def transfer(status, former: @club, requesting: @other_club, **attrs)
    TransferRequest.create!(player: create(:player), former_club: former, requesting_club: requesting,
                            request_type: 'transfer', season_id: 18, status:, created_by: @admin.id, **attrs)
  end

  def gf_request(status: 'pending_consents', consents: [], **attrs)
    request = GfLicenseRequest.create!({ kind: 'second_license', player: create(:player), season_id: 18, female: false,
                                         status:, requested_role: 'zweitlizenz', team_id: @team.id,
                                         existing_team_id: @other_team.id, license_id: SecureRandom.uuid,
                                         requesting_club_id: @club.id }.merge(attrs))
    consents.each { |c| request.consents.create!(c) }
    request
  end

  test 'ohne Anmeldung kein Zugriff' do
    get '/api/v2/user/tasks'
    assert_response :unauthorized
  end

  test 'Menürecht für Verein, Verband, RSK und Administration, nicht für reine Schiri- und Ansetzerkonten' do
    rsk = create(:user, :rsk_scoped, game_operation_id: @go.id)
    [@admin, @sbk, @vm, @tm, rsk].each { |u| assert u.permissions_items[:menu_item_tasks], u.user_name }

    schiri = create(:user, permissions: [{ 'user_group_id' => 6, 'game_operation_id' => 0 }])
    ansetzer = create(:user, :assigner_scoped, game_operation_id: @go.id)
    [schiri, ansetzer].each { |u| assert_not u.permissions_items[:menu_item_tasks] }
    assert_empty tasks_for(ansetzer)
  end

  test 'jede Rolle bekommt nur ihre Aufgaben' do
    assert_equal %w[transfer_club], tasks_for(@vm).keys
    assert_empty tasks_for(@tm)
    assert_equal %w[license_requests transfer_association player_change_requests match_reports_open],
                 tasks_for(@sbk).keys
    assert_equal %w[license_requests transfer_association player_change_requests proceeding_proposals
                    match_reports_open api_key_applications referee_change_requests referee_exclusion_requests
                    course_results_review], tasks_for(@admin).keys
  end

  test 'Transfers: Verein beim abgebenden Verein, Verband erst nach den Zustimmungen' do
    transfer('pending_club', created_at: 3.days.ago)
    transfer('pending_club', former: @other_club, requesting: @club)
    transfer('pending_player')
    transfer('pending_lv', club_approved_at: 2.days.ago)
    transfer('pending_lv', former: @other_club, requesting: @club)
    transfer('approved')

    club = tasks_for(@vm)['transfer_club']
    assert_equal 1, club['count']
    assert_equal 3.days.ago.to_date, Date.parse(club['oldest'])

    association = tasks_for(@sbk)['transfer_association']
    assert_equal 1, association['count']
    assert_equal 2.days.ago.to_date, Date.parse(association['oldest'])
    assert_empty association['game_operations']

    all = tasks_for(@admin)['transfer_association']
    assert_equal 2, all['count']
    assert_equal({ @go.id => 1, @other_go.id => 1 }, all['game_operations'].to_h { |r| [r['id'], r['count']] })
  end

  test 'Lizenzanträge: nur beantragte Lizenzen des eigenen Spielbetriebs, mit Express und Wartenden' do
    express = create(:player, with_licenses: [{ team: @team, status: License::REQUESTED, created_at: 5.days.ago.iso8601 }])
    express.licenses.first['express'] = true
    express.save!
    waiting = create(:player, with_licenses: [{ team: @team, status: License::REQUESTED },
                                              { team: @other_team, status: License::REQUESTED }])
    create(:player, with_licenses: [{ team: @team, status: License::APPROVED }])
    create(:player, with_licenses: [{ team: @team, status: License::DENIED }])
    old_team = create(:team, league: create(:league, game_operation: @go, season_id: '17'))
    create(:player, with_licenses: [{ team: old_team, status: License::REQUESTED }])
    gf_request(license_id: waiting.licenses.first['id'], player: waiting)

    task = tasks_for(@sbk)['license_requests']
    assert_equal 2, task['count']
    assert_equal 1, task['express']
    assert_equal 1, task['waiting']
    assert_equal 5.days.ago.to_date, Date.parse(task['oldest'])
    assert_equal 3, tasks_for(@admin)['license_requests']['count']
  end

  test 'Lizenzanträge: eine Sperre verdeckt den Antrag nicht, eine spätere Entscheidung schon' do
    suspended = create(:player, with_licenses: [{ team: @team, status: License::REQUESTED }])
    suspended.licenses.first['history'] << { 'license_status_id' => License::SUSPENDED, 'created_at' => Time.current.iso8601 }
    suspended.save!
    decided = create(:player, with_licenses: [{ team: @team, status: License::REQUESTED }])
    decided.licenses.first['history'] << { 'license_status_id' => License::APPROVED, 'created_at' => Time.current.iso8601 }
    decided.save!

    assert_equal 1, tasks_for(@sbk)['license_requests']['count']
  end

  test 'Zweitlizenz: Zustimmung des Vereins, auch für Teammanager der beteiligten Mannschaft' do
    gf_request(requesting_club_id: @other_club.id,
               consents: [{ party: 'home_club', club_id: @club.id },
                          { party: 'other_club', club_id: @other_club.id },
                          { party: 'person', email: 'person@example.org' }])

    [@vm, @tm].each do |user|
      tasks = tasks_for(user)
      assert_equal 1, tasks['gf_club_consent']['count'], user.user_name
      assert_equal 0, tasks['gf_person_consent']['count']
    end
  end

  test 'Zweitlizenz: Zustimmung der Person ohne Adresse lädt der antragstellende Verein hoch' do
    gf_request(consents: [{ party: 'person', email: nil }])
    gf_request(consents: [{ party: 'person', email: 'person@example.org' }])
    other_vm = create(:user, :vm, club_id: @other_club.id)

    assert_equal 1, tasks_for(@vm)['gf_person_consent']['count']
    assert_equal 0, tasks_for(other_vm)['gf_person_consent']['count']
  end

  test 'Zweitlizenz: die SBK ist erst dran, wenn Person und Vereine zugestimmt haben' do
    request = gf_request(consents: [{ party: 'person', email: 'person@example.org' },
                                    { party: 'game_operation', game_operation_id: @go.id }])
    assert_equal 0, tasks_for(@sbk)['gf_association_consent']['count']

    request.consents.find_by(party: 'person').update!(status: 'given')
    assert_equal 1, tasks_for(@sbk)['gf_association_consent']['count']
    other_sbk = create(:user, :sbk_scoped, game_operation_id: @other_go.id)
    assert_equal 0, tasks_for(other_sbk)['gf_association_consent']['count']
  end

  test 'Zweitlizenz: beendete Anträge zählen nicht' do
    gf_request(status: 'withdrawn', consents: [{ party: 'home_club', club_id: @club.id }])
    assert_nil tasks_for(@vm)['gf_club_consent']

    Setting.current.update!(gf_license_requests_enabled: true)
    Setting.flush_current_cache
    assert_equal 0, tasks_for(@vm)['gf_club_consent']['count']
  end

  test 'Administration mit Vereinsrolle: bei den Vereinszustimmungen zählt nur der eigene Verein' do
    both = create(:user, permissions: [{ 'user_group_id' => 1, 'game_operation_id' => 0 },
                                       { 'user_group_id' => 4, 'game_operation_id' => 0, 'club_id' => @club.id }])
    gf_request(consents: [{ party: 'home_club', club_id: @club.id }, { party: 'other_club', club_id: @other_club.id }])

    assert_equal 1, tasks_for(both)['gf_club_consent']['count']
  end

  test 'Spielerdaten-Korrekturen und Verfahrensvorschläge nach Spielbetrieb' do
    [@club, @other_club].each do |club|
      player = create(:player, clubs: [{ 'club_id' => club.id, 'home_club' => true }])
      PlayerChangeRequest.create!(player:, club:, correction_type: 'first_name', new_value: 'Neu',
                                  requested_by_user_id: @admin.id)
    end
    @go.state_association.update!(manual_proceeding_creation: true)
    game = create(:game, game_day: create(:game_day, league: @league, date: '2025-11-10'))
    ProceedingProposal.create!(game:, state_association: @go.state_association)

    tasks = tasks_for(@sbk)
    assert_equal 1, tasks['player_change_requests']['count']
    assert_equal 1, tasks['proceeding_proposals']['count']
    assert_equal 2, tasks_for(@admin)['player_change_requests']['count']
  end

  test 'Spielberichte: vergangene Spiele ohne Abschluss, der heutige Tag noch nicht' do
    { '2025-11-01' => nil, '2025-11-02' => 'match_record_closed', '2025-11-03' => nil, '' => nil }
      .each { |date, status| create(:game, game_day: create(:game_day, league: @league, date:), game_status: status) }
    create(:game, game_day: create(:game_day, league: @other_league, date: '2025-11-01'), game_status: 'ingame')

    task = tasks_for(@sbk)['match_reports_open']
    assert_equal 1, task['count']
    assert_equal '2025-11-02', task['until']
    assert_equal 2, tasks_for(@admin)['match_reports_open']['count']
  end

  test 'Spielberichte: als erledigt markierte zählen nicht, nach einer Änderung wieder' do
    game = create(:game, game_day: create(:game_day, league: @league, date: '2025-11-01'))
    assert_equal 1, tasks_for(@sbk)['match_reports_open']['count']

    game.update_columns(record_updated_at: 2.hours.ago, report_reviewed_at: 1.hour.ago)
    assert_equal 0, tasks_for(@sbk)['match_reports_open']['count']

    game.update_columns(record_updated_at: 1.minute.ago)
    assert_equal 1, tasks_for(@sbk)['match_reports_open']['count']
  end

  test 'Schiri-Anträge: Stammdaten bei der RSK des Verbands, Ausschlüsse nur bundesweit' do
    referee = create(:referee, club: @club)
    foreign = create(:referee, club: @other_club)
    [referee, foreign].each do |r|
      RefereeChangeRequest.create!(referee: r, correction_type: 'vorname', new_value: 'Neu')
      RefereeClubExclusionRequest.create!(referee: r, club: create(:club), kind: 'add', reason: 'Grund')
    end
    rsk = create(:user, :rsk_scoped, game_operation_id: @go.id)
    fd = create(:user, :rsk_scoped, game_operation_id: 0)

    tasks = tasks_for(rsk)
    assert_equal 1, tasks['referee_change_requests']['count']
    assert_nil tasks['referee_exclusion_requests']
    assert_equal 2, tasks_for(fd)['referee_exclusion_requests']['count']
  end

  test 'eine kaputte Quelle meldet sich ohne Zahl, die übrigen bleiben' do
    transfer('pending_lv')
    PlayerChangeRequest.stub(:pending, -> { raise 'kaputt' }) do
      tasks = tasks_for(@sbk)
      assert_nil tasks['player_change_requests']['count']
      assert_equal 1, tasks['transfer_association']['count']
    end
  end
end
