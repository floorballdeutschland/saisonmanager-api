require 'test_helper'

# Spielberechtigung im FD-Pokal in Aufstellung und Kader (api#892).
class GfPlayabilityListsTest < ActionDispatch::IntegrationTest
  setup do
    create(:setting, current_season_id: '18')
    Setting.flush_current_cache
    @fd = create(:game_operation, :national)
    @lv = create(:game_operation)
    @club_a = create(:club, game_operation: @lv)
    @club_b = create(:club, game_operation: @lv)
    @rl = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl')
    @vl = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'vl')
    @pokal = create(:league, game_operation: @fd, league_modus: 'cup')
    @team_a = create(:team, league: @rl, club: @club_a, cup_leagues: [@pokal.id])
    @team_b = create(:team, league: @vl, club: @club_b, cup_leagues: [@pokal.id])
    @gegner = create(:team, league: @rl, club: create(:club), cup_leagues: [@pokal.id])
    @player = GfRoleReconciliation.without_reconciliation do
      create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true }, { 'club_id' => @club_b.id }],
                      with_licenses: [{ team: @team_a, gf_role: 'erstlizenz' }, { team: @team_b, gf_role: 'zweitlizenz' }])
    end
    @pokalspiel = spiel(@pokal, @team_b, @gegner)
    @ligaspiel = spiel(@vl, @team_b, create(:team, league: @vl, club: create(:club)))
    @admin = create(:user, :admin)
    post '/api/v2/login', params: { username: @admin.user_name, password: 'password123' }
    assert_response :success
  end

  def spiel(league, home, guest)
    game_day = GameDay.create!(league:, arena: create(:arena), club: home.club, number: 1, date: '2026-01-10')
    Game.create!(game_day:, home_team: home, guest_team: guest, forfait: 0, overtime: false, legacy: false,
                 events: [], players: { 'home' => [], 'guest' => [] })
  end

  def aufstellen(game, number)
    post "/api/v2/user/games/#{game.id}/lineup/home/add_player",
         params: { player_id: @player.id, trikot_number: number }
    assert_response :success
    response.parsed_body['warning']
  end

  test 'Aufstellung im FD-Pokal mit Zweitlizenz warnt, die Aufnahme gelingt; im Ligaspiel keine Warnung' do
    assert_match(/Zweitlizenz – im FD-Pokal nicht spielberechtigt/, aufstellen(@pokalspiel, 7))
    assert(@pokalspiel.reload.players['home'].any? { |p| p['player_id'] == @player.id })
    assert_nil aufstellen(@ligaspiel, 7)
  end

  test 'Kader mit game_id trägt den Hinweis, ohne game_id nicht' do
    get "/api/v2/user/team/#{@team_b.id}/licenses", params: { game_id: @pokalspiel.id }
    assert_response :success
    row = response.parsed_body['current_requests'].find { |r| r['id'] == @player.id }
    assert_equal 'cup_second_license', row.dig('playability', 'code')

    get "/api/v2/user/team/#{@team_b.id}/licenses"
    row = response.parsed_body['current_requests'].find { |r| r['id'] == @player.id }
    assert_nil row['playability']
  end
end
