require 'test_helper'

# Mehrere Vorrunden-Ligen über die Admin-Endpunkte (LeaguePrerounds).
class LeaguePreroundsControllerTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting)
    @go = create(:game_operation)
    @staffel_a = create(:league, game_operation: @go, name: 'Staffel A')
    @staffel_b = create(:league, game_operation: @go, name: 'Staffel B')
    @folge = create(:league, game_operation: @go, name: 'Meisterrunde')
    login(create(:user, :admin))
  end

  def login(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
    assert_response :success
  end

  def save_league(attrs)
    post '/api/v2/admin/leagues',
         params: { id: @folge.id, league: { game_operation_id: @go.id, name: @folge.name }.merge(attrs) },
         as: :json
  end

  test 'speichert mehrere Vorrunden und die Übernahmestufe' do
    save_league(league_ids_preround: [@staffel_a.id, @staffel_b.id], preround_point_modus: 'full',
                preround_transfer_scope: 'goals')

    assert_response :success
    @folge.reload
    assert_equal [@staffel_a.id, @staffel_b.id], @folge.league_ids_preround
    assert_equal @staffel_a.id, @folge.league_id_preround
    assert_equal 'goals', @folge.preround_transfer_scope
  end

  test 'leere Liste entfernt alle Vorrunden' do
    @folge.update!(league_ids_preround: [@staffel_a.id, @staffel_b.id])

    save_league(league_ids_preround: [])

    assert_response :success
    assert_empty @folge.reload.league_ids_preround
    assert_nil @folge.league_id_preround
  end

  test 'älterer Client mit nur league_id_preround setzt genau diese Vorrunde' do
    @folge.update!(league_ids_preround: [@staffel_a.id, @staffel_b.id])

    save_league(league_id_preround: @staffel_b.id)

    assert_response :success
    assert_equal [@staffel_b.id], @folge.reload.league_ids_preround
  end

  test 'Ring wird mit 422 und Meldung abgewiesen' do
    @staffel_a.update!(league_ids_preround: [@folge.id])

    save_league(league_ids_preround: [@staffel_a.id])

    assert_response :unprocessable_entity
    assert JSON.parse(response.body)['message'].present?
  end

  test 'Liga-JSON nennt Vorrunden und Stufe' do
    @folge.update!(league_ids_preround: [@staffel_a.id, @staffel_b.id], preround_transfer_scope: 'full')

    get "/api/v2/leagues/#{@folge.id}.json"

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal [@staffel_a.id, @staffel_b.id], body['league_ids_preround']
    assert_equal 'full', body['preround_transfer_scope']
  end

  test 'copy_preround_licenses kopiert aus beiden Staffeln' do
    club_a = create(:club)
    club_b = create(:club)
    team_a = create(:team, league: @staffel_a, club: club_a, name: 'A')
    team_b = create(:team, league: @staffel_b, club: club_b, name: 'B')
    create(:team, league: @folge, club: club_a, name: 'A', preround_team: team_a)
    create(:team, league: @folge, club: club_b, name: 'B', preround_team: team_b)
    create(:player, with_licenses: [{ team: team_a, status: License::APPROVED }])
    create(:player, with_licenses: [{ team: team_b, status: License::APPROVED }])
    @folge.update!(league_ids_preround: [@staffel_a.id, @staffel_b.id])

    post "/api/v2/admin/leagues/#{@folge.id}/copy_preround_licenses"

    assert_response :success
    assert_equal 2, JSON.parse(response.body)['copied']
  end

  test 'copy_preround_licenses findet Vorrunden-Mannschaften über cup_leagues' do
    club = create(:club)
    stamm = create(:league, game_operation: @go)
    pokal_team = create(:team, league: stamm, club: club, name: 'P', cup_leagues: [@staffel_a.id])
    create(:team, league: @folge, club: club, name: 'P', preround_team: pokal_team)
    create(:player, with_licenses: [{ team: pokal_team, status: License::APPROVED }])
    @folge.update!(league_ids_preround: [@staffel_a.id])

    post "/api/v2/admin/leagues/#{@folge.id}/copy_preround_licenses"

    assert_response :success
    assert_equal 1, JSON.parse(response.body)['copied']
  end

  # --- Fortführungen (api#1065) ---

  test 'copy_preround_licenses kopiert nicht ohne gespeicherte Zuordnung und nennt die Mannschaft' do
    club = create(:club)
    team_a = create(:team, league: @staffel_a, club: club, name: 'A')
    folge_team = create(:team, league: @folge, club: club, name: 'A')
    create(:player, with_licenses: [{ team: team_a, status: License::APPROVED }])
    @folge.update!(league_ids_preround: [@staffel_a.id])

    post "/api/v2/admin/leagues/#{@folge.id}/copy_preround_licenses"

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal 0, body['copied']
    assert_equal [folge_team.id], body['unmapped'].pluck('team_id')
  end

  test 'dieselbe Mannschaft über cup_leagues braucht keine Kopie' do
    team_a = create(:team, league: @staffel_a, club: create(:club), name: 'A', cup_leagues: [@folge.id])
    create(:player, with_licenses: [{ team: team_a, status: License::APPROVED }])
    @folge.update!(league_ids_preround: [@staffel_a.id])

    post "/api/v2/admin/leagues/#{@folge.id}/copy_preround_licenses"

    body = JSON.parse(response.body)
    assert_equal 0, body['copied']
    assert_equal 1, body['same_team']
    assert_empty body['unmapped']
  end

  test 'continuation_teams zeigt Formen und Vorschlag der Heuristik' do
    club = create(:club)
    team_a = create(:team, league: @staffel_a, club: club, name: 'A')
    same = create(:team, league: @staffel_b, club: create(:club), name: 'B', cup_leagues: [@folge.id])
    own = create(:team, league: @folge, club: club, name: 'A')
    @folge.update!(league_ids_preround: [@staffel_a.id, @staffel_b.id], continuation_type: 'placement')

    get "/api/v2/admin/leagues/#{@folge.id}/continuation_teams"

    assert_response :success
    body = JSON.parse(response.body)
    rows = body['teams'].index_by { |r| r['team_id'] }
    assert_equal 'same_team', rows[same.id]['form']
    assert_equal 'unmapped', rows[own.id]['form']
    assert_equal team_a.id, rows[own.id]['proposal_team_id']
    assert_includes body['choices'].pluck('team_id'), team_a.id
  end

  test 'update_continuation_teams speichert die Zuordnung und lehnt fremde Teams ab' do
    team_a = create(:team, league: @staffel_a, club: create(:club), name: 'A')
    own = create(:team, league: @folge, club: create(:club), name: 'Andere SG')
    fremd = create(:team, league: create(:league, game_operation: @go), club: create(:club), name: 'Fremd')
    @folge.update!(league_ids_preround: [@staffel_a.id])

    put "/api/v2/admin/leagues/#{@folge.id}/continuation_teams",
        params: { mappings: { own.id.to_s => fremd.id } }, as: :json
    assert_response :unprocessable_entity
    assert_nil own.reload.preround_team_id

    put "/api/v2/admin/leagues/#{@folge.id}/continuation_teams",
        params: { mappings: { own.id.to_s => team_a.id } }, as: :json
    assert_response :success
    assert_equal team_a.id, own.reload.preround_team_id
    row = JSON.parse(response.body)['teams'].find { |r| r['team_id'] == own.id }
    assert_equal 'mapped', row['form']
  end

  test 'update_continuation_teams kennzeichnet neue Mannschaften ohne Vorrunde (#1079)' do
    create(:team, league: @staffel_a, club: create(:club), name: 'A')
    own = create(:team, league: @folge, club: create(:club), name: 'Neu')
    @folge.update!(league_ids_preround: [@staffel_a.id])

    put "/api/v2/admin/leagues/#{@folge.id}/continuation_teams",
        params: { mappings: { own.id.to_s => 'new' } }, as: :json
    assert_response :success
    assert_equal own.id, own.reload.preround_team_id
    row = JSON.parse(response.body)['teams'].find { |r| r['team_id'] == own.id }
    assert_equal 'new_team', row['form']

    put "/api/v2/admin/leagues/#{@folge.id}/continuation_teams",
        params: { mappings: { own.id.to_s => nil } }, as: :json
    assert_response :success
    assert_nil own.reload.preround_team_id
  end

  test 'Art der Fortführung wird gespeichert und Playoff verlangt Quellligen' do
    save_league(continuation_type: 'playoff', league_ids_preround: [])
    assert_response :unprocessable_entity

    save_league(continuation_type: 'playoff', league_ids_preround: [@staffel_a.id])
    assert_response :success
    assert_equal 'playoff', @folge.reload.continuation_type

    save_league(continuation_type: 'trophy', league_ids_preround: [])
    assert_response :success
  end

  test 'zweite Vorrunde blockiert die Löschung ebenso' do
    @folge.update!(league_ids_preround: [@staffel_a.id, @staffel_b.id])

    delete "/api/v2/admin/leagues/#{@staffel_b.id}"

    assert_response :unprocessable_entity
    assert_match(/Vorrunde/, JSON.parse(response.body)['message'])
  end
end
