require 'test_helper'

module Admin
  class FeedbackCommentsControllerTest < ActionDispatch::IntegrationTest
    setup do
      create(:setting)
      @admin = create(:user, :admin)
      @fd = create(:game_operation, national: true)
      @lv_sa = create(:state_association)
      @lv_go = create(:game_operation, state_association_id: @lv_sa.id)
      @league = create(:league, season_id: '18')
    end

    test 'LV-RSK darf den Feed nicht sehen, FD-RSK schon' do
      login(create(:user, :rsk_scoped, game_operation_id: @lv_go.id))
      get '/api/v2/admin/feedback_comments'
      assert_response :forbidden

      login(create(:user, :rsk_scoped, game_operation_id: @fd.id))
      get '/api/v2/admin/feedback_comments'
      assert_response :success
    end

    test 'Feed enthält jede sichtbare Rückmeldung, auch die ohne Freitext' do
      r1 = create(:referee)
      mit_text = make_feedback(referee1: r1, comment: 'Linie war unsicher')
      ohne_text = make_feedback(referee1: r1, comment: nil)
      make_feedback(referee1: r1, comment: 'ausgeblendet', status: 'hidden')

      login(@admin)
      get '/api/v2/admin/feedback_comments'

      assert_response :success
      ids = response.parsed_body.map { |c| c['id'] }
      assert_equal [mit_text.id, ohne_text.id].sort, ids.sort
    end

    test 'Rückmeldung ohne Freitext trägt Noten, Spiel und Mannschaft' do
      r1 = create(:referee)
      feedback = make_feedback(referee1: r1, comment: nil, line: 4, communication: 6)

      login(@admin)
      get '/api/v2/admin/feedback_comments'

      entry = response.parsed_body.find { |c| c['id'] == feedback.id }
      assert_equal 4, entry['line_rating']
      assert_equal 6, entry['communication_rating']
      assert_equal feedback.game_id, entry['game_id']
      assert_equal feedback.team.name, entry['team_name']
      assert_nil entry['line_comment']
    end

    test 'with_comment beschränkt den Feed wieder auf die Freitexte' do
      r1 = create(:referee)
      mit_text = make_feedback(referee1: r1, comment: 'Linie war unsicher')
      make_feedback(referee1: r1, comment: nil)

      login(@admin)
      get '/api/v2/admin/feedback_comments', params: { with_comment: '1' }

      assert_response :success
      ids = response.parsed_body.map { |c| c['id'] }
      assert_equal [mit_text.id], ids

      # Ein ausgeschalteter Schalter darf nicht wie ein gesetzter wirken.
      get '/api/v2/admin/feedback_comments', params: { with_comment: 'false' }
      assert_response :success
      assert_equal 2, response.parsed_body.size
    end

    # Erst mit dieser Umstellung erreichbar: Vorher deckte `with_comment` den
    # Fall mit ab, eine ausgeblendete Rueckmeldung ohne Freitext fiel also schon
    # am Freitext durch. Jetzt haengt alles an `visible`.
    test 'Ausgeblendet ohne Freitext bleibt ausgeblendet' do
      r1 = create(:referee)
      make_feedback(referee1: r1, comment: nil, status: 'hidden')

      login(@admin)
      get '/api/v2/admin/feedback_comments'

      assert_response :success
      assert_empty response.parsed_body
    end

    test 'Feed nennt den Abgabeweg, aber nicht die abgebende Person' do
      r1 = create(:referee)
      via_link = make_feedback(referee1: r1, comment: 'Kam über den Einmal-Link')
      via_link.update!(submitted_by_email: 'kapitaen@example.com')
      via_account = make_feedback(referee1: r1, comment: 'Kam vom Teammanager')
      via_account.update!(submitted_by_user_id: @admin.id)

      login(@admin)
      get '/api/v2/admin/feedback_comments'

      assert_response :success
      by_id = response.parsed_body.index_by { |c| c['id'] }
      assert_equal 'invitation', by_id[via_link.id]['submitted_via']
      assert_equal 'account', by_id[via_account.id]['submitted_via']
      # Adresse und Konto der abgebenden Person bleiben außen vor.
      assert_not_includes response.body, 'kapitaen@example.com'
    end

    test 'Themen setzen wird im Feed gespiegelt' do
      r1 = create(:referee)
      feedback = make_feedback(referee1: r1, comment: 'Auftreten souverän')
      theme = create(:feedback_theme, name: 'Auftreten')

      login(@admin)
      patch "/api/v2/admin/feedback_comments/#{feedback.id}/themes", params: { theme_ids: [theme.id] }
      assert_response :success

      get '/api/v2/admin/feedback_comments'
      entry = response.parsed_body.find { |c| c['id'] == feedback.id }
      assert_equal(['Auftreten'], entry['themes'].map { |t| t['name'] })

      # Leere Liste entfernt die Zuordnung wieder.
      patch "/api/v2/admin/feedback_comments/#{feedback.id}/themes", params: { theme_ids: [] }
      assert_equal 0, feedback.reload.feedback_themes.count
    end

    test 'stats liefert Themen-Häufigkeiten und Gruppen-Zähler' do
      r1 = create(:referee)
      r2 = create(:referee)
      tag = RefereeTag.create!(name: 'Kader', game_operation_id: nil)
      RefereeTagging.create!(referee: r1, referee_tag: tag)
      theme = create(:feedback_theme, name: 'Positionierung')
      # r1 ist in der Top-Gruppe, r2 nicht; beide mit demselben Thema getaggt.
      f1 = make_feedback(referee1: r1, comment: 'Position')
      f2 = make_feedback(referee1: r2, comment: 'Position')
      FeedbackThemeTagging.create!(referee_feedback: f1, feedback_theme: theme)
      FeedbackThemeTagging.create!(referee_feedback: f2, feedback_theme: theme)

      login(@admin)
      get '/api/v2/admin/feedback_comments/stats', params: { tag_id: tag.id }

      assert_response :success
      entry = response.parsed_body['themes'].find { |t| t['theme_id'] == theme.id }
      # count = gesamt (r1 + r2), group_count = nur Top-Gruppe (r1).
      assert_equal 2, entry['count']
      assert_equal 1, entry['group_count']
    end

    test 'team_name filtert auf die abgebende Mannschaft über Ligen hinweg' do
      r1 = create(:referee)
      liga = make_feedback(referee1: r1, team: create(:team, league: @league, name: 'ETV Piranhhas Hamburg'))
      pokal = make_feedback(referee1: r1, team: create(:team, league: create(:league, season_id: '18'),
                                                              name: 'ETV Piranhhas Hamburg'))
      make_feedback(referee1: r1, team: create(:team, league: @league, name: 'ETV Piranhhas Hamburg II'))

      assert_equal [liga.id, pokal.id].sort, feed_ids(team_name: 'ETV Piranhhas Hamburg')
    end

    test 'league_id trennt gleichnamige Mannschaften, der Feed liefert Liga-ID und Saison' do
      r1 = create(:referee)
      damenliga = create(:league, season_id: '18', name: 'Bundesliga Damen')
      make_feedback(referee1: r1, team: create(:team, league: @league, name: 'Verein X'))
      damen = make_feedback(referee1: r1, league: damenliga,
                            team: create(:team, league: damenliga, name: 'Verein X'))

      assert_equal 2, feed_ids(team_name: 'Verein X').size
      assert_equal [damen.id], feed_ids(team_name: 'Verein X', league_id: damenliga.id)

      entry = response.parsed_body.first
      assert_equal damenliga.id, entry['league_id']
      assert_equal 'Bundesliga Damen', entry['league']
      assert_equal Setting.season_name('18'), entry['season_name']
    end

    test 'license_numbers trifft exakt und auf beiden Plätzen des Gespanns' do
      r1 = create(:referee, lizenznummer: 123)
      r2 = create(:referee, lizenznummer: 456)
      aehnlich = create(:referee, lizenznummer: 1234)
      erster = make_feedback(referee1: r1)
      zweiter = make_feedback(referee1: aehnlich, referee2: r1)
      anderer = make_feedback(referee1: r2)
      make_feedback(referee1: aehnlich)

      assert_equal [erster.id, zweiter.id].sort, feed_ids(license_numbers: '123')
      assert_equal [erster.id, zweiter.id, anderer.id].sort, feed_ids(license_numbers: '123, 456')
      ['123 456', '123,456', '123;456'].each do |eingabe|
        assert_equal 3, feed_ids(license_numbers: eingabe).size, eingabe
      end
      assert_equal [erster.id, zweiter.id].sort, feed_ids(license_numbers: '123, abc')
    end

    test 'license_numbers ohne Treffer oder ohne Nummer liefert nichts' do
      make_feedback(referee1: create(:referee, lizenznummer: 123))

      assert_empty feed_ids(license_numbers: '999')
      assert_empty feed_ids(license_numbers: '99999999999999999999')
      assert_empty feed_ids(license_numbers: 'abc')
      assert_equal 1, feed_ids(license_numbers: '').size
    end

    test 'stats beachtet Liga, Mannschaft und Schiedsrichternummer' do
      r1 = create(:referee, lizenznummer: 123)
      theme = create(:feedback_theme, name: 'Positionierung')
      treffer = make_feedback(referee1: r1, team: create(:team, league: @league, name: 'Team A'))
      andere = make_feedback(referee1: r1, team: create(:team, league: @league, name: 'Team B'))
      fremder_schiri = make_feedback(referee1: create(:referee, lizenznummer: 456),
                                     team: create(:team, league: @league, name: 'Team A'))
      pokal = create(:league, season_id: '18')
      andere_liga = make_feedback(referee1: r1, league: pokal, team: create(:team, league: pokal, name: 'Team C'))
      [treffer, andere, fremder_schiri, andere_liga].each { |f| FeedbackThemeTagging.create!(referee_feedback: f, feedback_theme: theme) }

      login(@admin)
      { {} => 4,
        { license_numbers: '123' } => 3,
        { league_id: pokal.id } => 1,
        { license_numbers: '123', team_name: 'Team A' } => 1 }.each do |filter, count|
        get '/api/v2/admin/feedback_comments/stats', params: filter
        assert_response :success
        assert_equal count, response.parsed_body['themes'].first['count']
      end
    end

    private

    def feed_ids(filter)
      login(@admin)
      get '/api/v2/admin/feedback_comments', params: filter
      assert_response :success
      response.parsed_body.map { |c| c['id'] }.sort
    end

    def make_feedback(referee1:, referee2: nil, comment: 'Kommentar', status: 'visible', line: 7, communication: 8,
                      league: @league, team: create(:team, league: league))
      day = GameDay.create!(league: league, arena: create(:arena), club: create(:club),
                            number: 1, date: '2026-01-15')
      game = Game.create!(game_day: day, officiating_referee_ids: [], events: [],
                          players: { 'home' => [], 'guest' => [] },
                          forfait: 0, overtime: false, legacy: false)
      RefereeFeedback.create!(game: game, team: team,
                              referee1_id: referee1&.id, referee2_id: referee2&.id,
                              line_rating: line, communication_rating: communication,
                              line_comment: comment, status: status)
    end

    def login(user)
      post '/api/v2/login', params: { username: user.user_name, password: 'password123' }
      assert_response :success
    end
  end
end
