require 'test_helper'

# Erst-/Zweitlizenz beim Erteilen und Tauschen (api#891 Abschnitte 2, 3, 8):
# Pflicht ab der zweiten Ligalizenz, festes Paar, Wiederherstellung nach
# Zurücksetzen und nach Transfer, Tausch mit Zähler, Frist und Zuständigkeit.
class PlayersGfPairTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting, current_season_id: '18')
    Setting.flush_current_cache
    @go = create(:game_operation)
    @club_a = create(:club, game_operation: @go)
    @club_b = create(:club, game_operation: @go)
    @rl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'rl')
    @vl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'vl')
    @team_a = create(:team, league: @rl, club: @club_a)
    @team_b = create(:team, league: @vl, club: @club_b)
    @admin = create(:user, :admin)
    @sbk = create(:user, :sbk_scoped, game_operation_id: @go.id)
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end

  def lic(player, team)
    player.reload.licenses.find { |l| l['team_id'].to_i == team.id }
  end

  # Je Schritt eine Sekunde weiter: Unter travel_to stünden sonst alle
  # Verlaufseinträge auf demselben Zeitpunkt.
  def approve(player, team, gf_role: nil)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, team)['id'], license_status_id: License::APPROVED, gf_role:,
                   swap_form_received_on: Setting.berlin_today.iso8601 }.compact,
         as: :json
  end

  def reset(player, team)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, team)['id'], license_status_id: License::REQUESTED,
                   reason: 'zu früh erteilt' }, as: :json
  end

  def set_role(player, team, role)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/set_gf_license_role",
         params: { license_id: lic(player, team)['id'], gf_role: role,
                   swap_form_received_on: Setting.berlin_today.iso8601 }, as: :json
  end

  def two_licenses(status_b: License::REQUESTED)
    create(:player, with_licenses: [{ team: @team_a }, { team: @team_b, status: status_b }])
  end

  test 'erste Ligalizenz: mitgegebene Rolle wird abgewiesen, ohne Rolle erteilt' do
    player = create(:player, with_licenses: [{ team: @team_a, status: License::REQUESTED }])
    login_as(@sbk)
    approve(player, @team_a, gf_role: 'erstlizenz')
    assert_response :unprocessable_entity
    assert_equal License::REQUESTED, License.current_status_id(lic(player, @team_a))

    approve(player, @team_a)
    assert_response :success
    assert_nil lic(player, @team_a)['gf_role']
  end

  test 'zweite Ligalizenz: Rolle ist Pflicht, dann entsteht das Paar' do
    player = two_licenses
    login_as(@sbk)
    approve(player, @team_b)
    assert_response :unprocessable_entity
    assert_match(/Erst- oder Zweitlizenz/, response.parsed_body['message'])

    approve(player, @team_b, gf_role: 'zweitlizenz')
    assert_response :success
    assert_equal 'zweitlizenz', lic(player, @team_b)['gf_role']
    assert_equal 'erstlizenz', lic(player, @team_a)['gf_role']
    pair = GfLicensePair.active_for(player.id, 18, false)
    assert_equal lic(player, @team_a)['id'], pair.erst_license_id
    assert_equal %w[assign], pair.events.map(&:kind)
  end

  test 'Zurücksetzen und erneut erteilen stellt die Rollen wieder her, andere Rolle ist ein Tausch' do
    travel_to(Time.zone.local(2025, 12, 20, 12))
    player = two_licenses
    login_as(@sbk)
    approve(player, @team_b, gf_role: 'zweitlizenz')
    reset(player, @team_a)
    assert_response :success
    assert_nil lic(player, @team_a)['gf_role']
    assert_equal 'zweitlizenz', lic(player, @team_b)['gf_role'], 'keine Umwandlung, solange das Paar besteht'

    approve(player, @team_a)
    assert_response :success
    assert_equal 'erstlizenz', lic(player, @team_a)['gf_role']
    assert_equal 0, GfLicensePair.swap_count(player.id, 18, false)

    reset(player, @team_a)
    approve(player, @team_a, gf_role: 'zweitlizenz')
    assert_response :success
    assert_equal 'zweitlizenz', lic(player, @team_a)['gf_role']
    assert_equal 'erstlizenz', lic(player, @team_b)['gf_role']
    assert_equal 1, GfLicensePair.swap_count(player.id, 18, false)
  end

  test 'Tausch über die Spielermaske: einmal je Saison, zweiter nur Admin' do
    travel_to(Time.zone.local(2025, 12, 20, 12)) do
      player = two_licenses
      login_as(@sbk)
      approve(player, @team_b, gf_role: 'zweitlizenz')
      set_role(player, @team_b, 'erstlizenz')
      assert_response :success
      assert_equal 'erstlizenz', lic(player, @team_b)['gf_role']
      assert_equal 'zweitlizenz', lic(player, @team_a)['gf_role']

      set_role(player, @team_a, 'erstlizenz')
      assert_response :unprocessable_entity
      assert_match(/bereits getauscht/, response.parsed_body['message'])
    end
  end

  test 'Tauschfrist: nach dem 28.02. nur Admin' do
    travel_to(Time.zone.local(2026, 3, 1, 12)) do
      player = two_licenses
      login_as(@sbk)
      approve(player, @team_b, gf_role: 'zweitlizenz')
      set_role(player, @team_b, 'erstlizenz')
      assert_response :unprocessable_entity
      assert_match(/Tauschfrist/, response.parsed_body['message'])
    end
  end

  test 'Tausch nur durch die zuständige SBK (höhere Ligaklasse)' do
    other_go = create(:game_operation)
    fbl = create(:league, game_operation: other_go, league_modus: 'league', league_class_id: '1fbl')
    team_fbl = create(:team, league: fbl, club: @club_b)
    player = create(:player, with_licenses: [{ team: @team_a }, { team: team_fbl, status: License::REQUESTED }])
    login_as(@admin)
    approve(player, team_fbl, gf_role: 'erstlizenz')
    assert_response :success

    travel_to(Time.zone.local(2025, 12, 20, 12)) do
      login_as(@sbk)
      set_role(player, @team_a, 'erstlizenz')
      assert_response :unprocessable_entity
      assert_match(/zuständige SBK/, response.parsed_body['message'])
    end
  end

  test 'die zuständige SBK tauscht auch über die Partnerlizenz im anderen Spielbetrieb' do
    other_go = create(:game_operation)
    fbl = create(:league, game_operation: other_go, league_modus: 'league', league_class_id: '1fbl')
    team_fbl = create(:team, league: fbl, club: @club_b)
    player = create(:player, with_licenses: [{ team: @team_a }, { team: team_fbl, status: License::REQUESTED }])
    login_as(@admin)
    approve(player, team_fbl, gf_role: 'erstlizenz')
    assert_response :success

    travel_to(Time.zone.local(2025, 12, 20, 12)) do
      login_as(create(:user, :sbk_scoped, game_operation_id: other_go.id))
      set_role(player, @team_a, 'erstlizenz')
      assert_response :success
      assert_equal 'erstlizenz', lic(player, @team_a)['gf_role']
    end
  end

  test 'neue Kombination nach Auflösung ohne Transfer nur Admin' do
    team_c = create(:team, league: @vl, club: create(:club, game_operation: @go))
    player = create(:player, with_licenses: [{ team: @team_a }, { team: @team_b, status: License::REQUESTED },
                                             { team: team_c, status: License::REQUESTED }])
    login_as(@sbk)
    approve(player, @team_b, gf_role: 'zweitlizenz')
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: lic(player, @team_b)['id'], license_status_id: License::DELETED,
                   reason: 'falsch erteilt' }, as: :json
    assert_response :success
    assert_equal 'license_deleted', GfLicensePair.last.dissolved_reason

    approve(player, team_c, gf_role: 'zweitlizenz')
    assert_response :unprocessable_entity
    assert_match(/§ 6.5/, response.parsed_body['message'])

    login_as(@admin)
    approve(player, team_c, gf_role: 'zweitlizenz')
    assert_response :success
  end

  test 'dritte Ligalizenz neben einem Paar wird abgewiesen' do
    team_c = create(:team, league: @vl, club: create(:club, game_operation: @go))
    player = create(:player, with_licenses: [{ team: @team_a }, { team: @team_b, status: License::REQUESTED },
                                             { team: team_c, status: License::REQUESTED }])
    login_as(@admin)
    approve(player, @team_b, gf_role: 'zweitlizenz')
    approve(player, team_c, gf_role: 'zweitlizenz')
    assert_response :unprocessable_entity
    assert_match(/bereits Erst- und Zweitlizenz/, response.parsed_body['message'])
  end

  test 'nach nationalem Transfer: dieselbe Kombination wird ohne Rolle wiederhergestellt' do
    player = two_licenses
    login_as(@sbk)
    approve(player, @team_b, gf_role: 'zweitlizenz')
    pair = GfLicensePair.active_for(player.id, 18, false)

    # Transfer zu B: Lizenz bei A wird ungültig, B wird Erstlizenz.
    player = Player.find(player.id)
    player.licenses.find { |l| l['team_id'].to_i == @team_a.id }['history'] <<
      { 'license_status_id' => License::TRANSFER, 'created_at' => Time.current.iso8601 }
    player.save!
    assert_equal 'erstlizenz', lic(player, @team_b)['gf_role']
    tr = TransferRequest.new(player:, requesting_club_id: @club_b.id, former_club_id: @club_a.id,
                             status: 'approved', created_by: @admin.id, season_id: 18)
    tr.save!(validate: false)

    # Neue Lizenz beim früheren Stammverein A (nach Freigabe).
    team_a2 = create(:team, league: @rl, club: @club_a)
    player = Player.find(player.id)
    player.licenses << { 'id' => SecureRandom.uuid, 'team_id' => team_a2.id, 'season_id' => '18',
                         'history' => [{ 'license_status_id' => License::REQUESTED,
                                         'created_at' => Time.current.iso8601 }] }
    player.save!

    approve(player, team_a2)
    assert_response :success
    assert_equal 'erstlizenz', lic(player, team_a2)['gf_role']
    assert_equal 'zweitlizenz', lic(player, @team_b)['gf_role']
    restored = GfLicensePair.active_for(player.id, 18, false)
    assert_not_equal pair.id, restored.id
    assert_equal %w[restore], restored.events.map(&:kind)
    assert_equal 0, GfLicensePair.swap_count(player.id, 18, false)
  end

  test 'Flags im Spielerprofil' do
    travel_to(Time.zone.local(2025, 12, 20, 12)) do
      player = two_licenses
      login_as(@admin)
      get "/api/v2/admin/players/#{player.id}"
      assert_response :success
      b = response.parsed_body['licenses'].find { |l| l['team_id'].to_i == @team_b.id }
      assert b['gf']['gf_role_required']

      approve(player, @team_b, gf_role: 'zweitlizenz')
      get "/api/v2/admin/players/#{player.id}"
      b = response.parsed_body['licenses'].find { |l| l['team_id'].to_i == @team_b.id }
      assert_equal 'zweitlizenz', b['gf']['gf_pair_role']
      assert b['gf']['gf_may_swap']
      assert_equal 0, b['gf']['gf_swap_count']
    end
  end
end
