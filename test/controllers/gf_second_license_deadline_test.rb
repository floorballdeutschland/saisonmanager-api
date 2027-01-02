require 'test_helper'

# Eigene Zweitlizenz-Frist eines Landesverbands (#1063): Der Antrag wird vor dem
# Anlegen abgewiesen, es entsteht weder Lizenz noch Gebühr.
class GfSecondLicenseDeadlineTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting, current_season_id: '18')
    Setting.current.update!(gf_license_requests_enabled: true)
    Setting.flush_current_cache
    AgeClass.seed_defaults!
    @sa = create(:state_association, second_license_deadline: '01-15')
    @club_a = create(:club)
    @club_b = create(:club)
    @team_a = team(@club_a, create(:game_operation, state_association: create(:state_association)), 'rl')
    @team_b = team(@club_b, create(:game_operation, state_association: @sa), 'vl')
    @vm_b = create(:user, :vm, club_id: @club_b.id)
    @year = Setting.season_start_year(18) + 1
    @player = create(:player, email: 'person@example.org', with_licenses: [{ team: @team_a, status: License::APPROVED }],
                              clubs: [{ 'club_id' => @club_a.id, 'home_club' => true, 'created_at' => '2025-08-01' },
                                      { 'club_id' => @club_b.id, 'home_club' => false, 'created_at' => '2025-08-01' }])
  end

  test 'nach der eigenen Frist weist der Antrag ohne Lizenz und ohne Gebühr ab' do
    request_at(Time.zone.local(@year, 1, 16, 12))
    assert_response :unprocessable_entity
    assert_match(/am 15\.01\.#{@year} abgelaufen \(Ordnung des Landesverbands\)/, response.parsed_body['message'])
    assert_equal 0, GfLicenseRequest.count
    assert_equal [@team_a.id], @player.reload.licenses.pluck('team_id').map(&:to_i)
  end

  test 'am letzten Tag ist der Antrag noch möglich' do
    request_at(Time.zone.local(@year, 1, 15, 22))
    assert_response :success
    assert_equal 1, GfLicenseRequest.count
  end

  test 'maßgeblich ist der Spielbetrieb der beantragten Lizenz, nicht der bestehenden' do
    assert_equal [Date.new(@year, 1, 15), 'Ordnung des Landesverbands'], deadline(@team_b)
    assert_equal [Date.new(@year, 2, 28), '§ 6.5 LZO'], deadline(@team_a)
  end

  test 'FD-Ligen folgen der bundesweiten Frist, ein Landesverband verlängert sie nicht' do
    fd_sa = create(:state_association, second_license_deadline: '01-15')
    fd = team(@club_b, create(:game_operation, national: true, state_association: fd_sa), '1fbl')
    assert_equal [Date.new(@year, 2, 28), '§ 6.5 LZO'], deadline(fd)
    @sa.update!(second_license_deadline: '03-31')
    assert_equal [Date.new(@year, 2, 28), '§ 6.5 LZO'], deadline(Team.find(@team_b.id))
  end

  test 'im Verbund gilt die Frist des Dachverbands' do
    member = create(:state_association, parent: @sa)
    other = team(@club_b, create(:game_operation, state_association: member), 'vl')
    assert_equal Date.new(@year, 1, 15), deadline(other).first
  end

  test 'nur gültige Tage; leer heißt keine eigene Frist' do
    assert_not @sa.update(second_license_deadline: '15.01.')
    assert_not @sa.update(second_license_deadline: '04-31')
    assert @sa.update(second_license_deadline: '')
    assert_nil @sa.reload.second_license_deadline
  end

  private

  def team(club, game_operation, league_class)
    create(:team, club:, league: create(:league, game_operation:, league_modus: 'league', league_class_id: league_class))
  end

  def deadline(team)
    GfLicenseRequestFlow.new(@player, user: @vm_b, ph: {}).request_deadline(team, 18)
  end

  def request_at(time)
    travel_to(time)
    post '/api/v2/login', params: { username: @vm_b.user_name, password: 'password123' }
    post "/api/v2/user/players/#{@player.id}/request_license",
         params: { team_id: @team_b.id, gf_requested_role: 'zweitlizenz' }, as: :json
  end
end
