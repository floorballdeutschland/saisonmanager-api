require 'test_helper'

module Admin
  # Ligagruppen der Navigation (api#1012, fe#724): Pflege wie das Anlegen einer
  # Liga (Admin oder SBK des Spielbetriebs), Anzeige in der oeffentlichen
  # Ligenliste, Mitnahme beim Kopieren in die neue Saison.
  class LeagueGroupsControllerTest < ActionDispatch::IntegrationTest
    setup do
      create(:setting)
      sa = create(:state_association)
      @go = create(:game_operation, state_association_id: sa.id)
      @other_go = create(:game_operation)
    end

    test 'SBK des Spielbetriebs legt an, benennt um, listet und löscht' do
      login(create(:user, :sbk_scoped, game_operation_id: @go.id))

      post path, params: { league_group: { name: '  Deutsche   Meisterschaften ' } }
      assert_response :created
      body = JSON.parse(response.body)
      assert_equal 'Deutsche Meisterschaften', body['name'], 'Name wird bereinigt'
      group_id = body['id']

      patch path(group_id), params: { league_group: { name: 'Trophys' } }
      assert_response :success
      assert_equal 'Trophys', LeagueGroup.find(group_id).name

      league = create(:league, game_operation: @go, league_group_id: group_id)
      get path
      assert_response :success
      assert_equal [{ 'id' => group_id, 'game_operation_id' => @go.id, 'name' => 'Trophys', 'league_count' => 1 }],
                   JSON.parse(response.body)

      delete path(group_id)
      assert_response :no_content
      assert_not LeagueGroup.exists?(group_id)
      assert_nil league.reload.league_group_id, 'Liga bleibt, nur ohne Gruppe'
    end

    test 'Name ist je Spielbetrieb eindeutig, unabhängig von Groß-/Kleinschreibung' do
      login(create(:user, :admin))
      LeagueGroup.create!(game_operation: @go, name: 'Trophys')
      LeagueGroup.create!(game_operation: @other_go, name: 'FD-Pokal')

      post path, params: { league_group: { name: 'trophys' } }
      assert_response :unprocessable_entity

      post path, params: { league_group: { name: 'FD-Pokal' } }
      assert_response :created, 'gleicher Name in einem anderen Spielbetrieb ist erlaubt'
    end

    test 'SBK eines fremden Spielbetriebs bekommt 403' do
      group = LeagueGroup.create!(game_operation: @go, name: 'Trophys')
      login(create(:user, :sbk_scoped, game_operation_id: @other_go.id))

      get path
      assert_response :forbidden
      post path, params: { league_group: { name: 'Neu' } }
      assert_response :forbidden
      patch path(group.id), params: { league_group: { name: 'Anders' } }
      assert_response :forbidden
      delete path(group.id)
      assert_response :forbidden
      assert_equal 'Trophys', group.reload.name
    end

    test 'Gruppe eines anderen Spielbetriebs ist über diesen Pfad nicht erreichbar' do
      foreign = LeagueGroup.create!(game_operation: @other_go, name: 'Fremd')
      login(create(:user, :sbk_scoped, game_operation_id: @go.id))

      patch path(foreign.id), params: { league_group: { name: 'Gekapert' } }
      assert_response :not_found
      assert_equal 'Fremd', foreign.reload.name
    end

    test 'Liga kann nur einer Gruppe des eigenen Spielbetriebs angehören' do
      foreign = LeagueGroup.create!(game_operation: @other_go, name: 'Fremd')
      league = build(:league, game_operation: @go, league_group: foreign)

      assert_not league.valid?
      assert_includes league.errors[:league_group_id], 'gehört zu einem anderen Spielbetrieb'
    end

    test 'Liga-Bearbeitung setzt die Gruppe' do
      group = LeagueGroup.create!(game_operation: @go, name: '1. FBL Herren')
      league = create(:league, game_operation: @go)
      login(create(:user, :admin))

      post '/api/v2/admin/leagues', params: { id: league.id, league: { league_group_id: group.id } }, as: :json
      assert_response :success
      assert_equal group.id, league.reload.league_group_id
    end

    test 'Bezeichnung in der Gruppe: gesetzt, bereinigt, leer wird nil' do
      group = LeagueGroup.create!(game_operation: @go, name: '2. FBL Herren')
      league = create(:league, game_operation: @go, league_group: group)
      login(create(:user, :admin))

      post '/api/v2/admin/leagues', params: { id: league.id, league: { group_label: '  Staffel   Nord/West ' } },
                                    as: :json
      assert_response :success
      assert_equal 'Staffel Nord/West', league.reload.group_label

      post '/api/v2/admin/leagues', params: { id: league.id, league: { group_label: '   ' } }, as: :json
      assert_response :success
      assert_nil league.reload.group_label
    end

    test 'Bezeichnung in der Gruppe ist auf 60 Zeichen begrenzt' do
      league = build(:league, game_operation: @go, group_label: 'x' * 61)
      assert_not league.valid?
      assert league.errors[:group_label].any?
    end

    test 'öffentliche Ligenliste liefert Gruppe; Umbenennen leert den Cache' do
      group = LeagueGroup.create!(game_operation: @go, name: '1. FBL Herren')
      create(:league, game_operation: @go, league_group: group, group_label: 'Hauptrunde')
      create(:league, game_operation: @go)

      with_real_cache do
        get "/api/v2/game_operations/#{@go.id}/leagues/18", headers: { 'X-Api-Key' => api_key }
        assert_response :success
        leagues = JSON.parse(response.body)
        assert_equal [group.id, nil].sort_by(&:to_i), leagues.pluck('league_group_id').sort_by(&:to_i)
        assert_includes leagues.pluck('league_group_name'), '1. FBL Herren'
        assert_equal ['Hauptrunde', nil].sort_by(&:to_s), leagues.pluck('group_label').sort_by(&:to_s)

        login(create(:user, :admin))
        patch path(group.id), params: { league_group: { name: 'Bundesliga Herren' } }
        assert_response :success

        get "/api/v2/game_operations/#{@go.id}/leagues/18", headers: { 'X-Api-Key' => api_key }
        assert_includes JSON.parse(response.body).pluck('league_group_name'), 'Bundesliga Herren'
      end
    end

    test 'Kopie in die neue Saison übernimmt Gruppe und Bezeichnung' do
      group = LeagueGroup.create!(game_operation: @go, name: '1. FBL Herren')
      source = create(:league, :previous_season, game_operation: @go, league_group: group, group_label: 'Hauptrunde')
      login(create(:user, :admin))

      post "/api/v2/admin/leagues/#{source.id}/copy", as: :json
      assert_response :created
      copy = League.find(JSON.parse(response.body)['id'])
      assert_equal group.id, copy.league_group_id
      assert_equal 'Hauptrunde', copy.group_label
    end

    test 'Admin-Ligenliste enthält die Gruppen des Spielbetriebs' do
      group = LeagueGroup.create!(game_operation: @go, name: 'Trophys')
      create(:league, game_operation: @go, league_group: group)
      login(create(:user, :sbk_scoped, game_operation_id: @go.id))

      get '/api/v2/admin/leagues.json'
      assert_response :success
      item = JSON.parse(response.body).find { |g| g['id'] == @go.id }
      assert_equal [{ 'id' => group.id, 'game_operation_id' => @go.id, 'name' => 'Trophys', 'league_count' => 1 }],
                   item['league_groups']
    end

    private

    def path(id = nil)
      base = "/api/v2/admin/game_operations/#{@go.id}/league_groups"
      id ? "#{base}/#{id}" : base
    end

    def api_key
      @api_key ||= ApiKey.generate(name: 'Test').first
    end

    def login(user)
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
      assert_response :success
    end
  end
end
