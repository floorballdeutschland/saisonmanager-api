require 'test_helper'

# Endplatzierung aus Platzierungsspielen (#998), siehe LeagueFinalStanding.
class LeagueFinalStandingTest < ActiveSupport::TestCase
  setup do
    go = GameOperation.create!(name: 'Test GO', short_name: 'TGO')
    @league = League.create!(game_operation: go, name: 'DM', season_id: '1', table_modus: 'classic',
                             league_modus: 'champ', field_size: 'GF', age_group: 'Herren')
    @club = Club.create!
    arena = Arena.create!(name: 'Testhalle', city: 'Teststadt')
    @game_day = GameDay.create!(league: @league, arena: arena, club: @club, number: 1, date: '2025-01-01')
    @number = 0
  end

  # --- Hilfen ---------------------------------------------------------------

  def team(name)
    Team.create!(league: @league, club: @club, name: name)
  end

  def score(home, guest)
    [{ 'period' => 1, 'home_goals' => home, 'guest_goals' => guest, 'row' => 1 }]
  end

  def game(home, guest, home_goals: nil, guest_goals: nil, **attrs)
    @number += 1
    played = !home_goals.nil?
    Game.create!({
      game_day: @game_day, game_number: @number.to_s,
      home_team: home, guest_team: guest,
      started: played, ended: played, forfait: 0, overtime: false, legacy: false,
      events: played ? score(home_goals, guest_goals) : []
    }.merge(attrs))
  end

  def standing
    @league.reload.final_standing
  end

  # [Platz-Label, Teamname] für alle Einträge, offene Plätze mit nil.
  def table
    standing[:places].map { |p| [p[:place_label], p[:team_name]] }
  end

  # Zwei Gruppen à zwei Teams mit gespielten Gruppenspielen: A1 und B1 gewinnen.
  def two_groups
    a1 = team('A1')
    a2 = team('A2')
    b1 = team('B1')
    b2 = team('B2')
    game(a1, a2, home_goals: 3, guest_goals: 1, group_identifier: 'group_a')
    game(b1, b2, home_goals: 2, guest_goals: 0, group_identifier: 'group_b')
    [a1, a2, b1, b2]
  end

  # --- Grundfall ------------------------------------------------------------

  test 'ohne Spiel mit „entscheidet Platz" ist keine Endplatzierung verfügbar' do
    a1, a2, b1, b2 = two_groups
    game(a1, b1, home_goals: 4, guest_goals: 2, series_title: 'Finale')
    game(a2, b2, home_goals: 1, guest_goals: 0, series_title: 'Spiel um Platz 3')

    result = standing
    refute result[:available]
    assert_empty result[:places]
  end

  test 'Finale und Spiel um Platz 3 vergeben alle Plätze' do
    a1, a2, b1, b2 = two_groups
    game(a1, b1, home_goals: 4, guest_goals: 5, series_title: 'Finale', decides_place: 1)
    game(a2, b2, home_goals: 3, guest_goals: 1, series_title: 'Spiel um Platz 3', decides_place: 3)

    result = standing
    assert result[:available]
    assert result[:complete]
    assert_equal [['1.', 'B1'], ['2.', 'A1'], ['3.', 'A2'], ['4.', 'B2']], table
    final = result[:places].first[:source]
    assert_equal 'Finale', final[:title]
    assert_equal '4:5', final[:result_string]
  end

  # --- Regel 1: entschieden -------------------------------------------------

  test 'Sieg nach Penaltyschießen zählt, ein einseitiges Forfait ebenfalls' do
    a1, a2, b1, b2 = two_groups
    game(a1, b1, home_goals: 5, guest_goals: 4, overtime: true, series_title: 'Finale', decides_place: 1)
    game(a2, b2, started: true, ended: true, forfait: 1, series_title: 'Spiel um Platz 3', decides_place: 3)

    assert_equal [['1.', 'A1'], ['2.', 'B1'], ['3.', 'B2'], ['4.', 'A2']], table
    assert standing[:complete]
  end

  test 'beidseitiges Forfait hat keinen Sieger: Plätze vorläufig geteilt' do
    a1, a2, b1, b2 = two_groups
    game(a1, b1, home_goals: 2, guest_goals: 1, series_title: 'Finale', decides_place: 1)
    game(a2, b2, started: true, ended: true, forfait: 3, series_title: 'Spiel um Platz 3', decides_place: 3)

    result = standing
    refute result[:complete]
    third = result[:places].select { |p| p[:place_label] == '3.–4.' }
    assert_equal %w[A2 B2], third.map { |p| p[:team_name] }.sort
    assert(third.all? { |p| p[:provisional] })
  end

  test 'Protest: Platz steht, aber unter Vorbehalt' do
    a1, a2, b1, b2 = two_groups
    game(a1, b1, home_goals: 2, guest_goals: 1, series_title: 'Finale', decides_place: 1, protest: true)
    game(a2, b2, home_goals: 1, guest_goals: 0, decides_place: 3)

    places = standing[:places]
    assert(places.first(2).all? { |p| p[:under_reserve] })
    refute places.last[:under_reserve]
  end

  test 'unentschieden beendetes Platzierungsspiel: Hinweis, Plätze vorläufig' do
    a1, a2, b1, b2 = two_groups
    game(a1, b1, home_goals: 2, guest_goals: 2, decides_place: 1)
    game(a2, b2, home_goals: 1, guest_goals: 0, decides_place: 3)

    result = standing
    refute result[:complete]
    assert(result[:issues].any? { |i| i[:level] == 'error' && i[:message].include?('unentschieden') })
    assert_equal(['1.–2.', '1.–2.'], result[:places].first(2).map { |p| p[:place_label] })
  end

  # --- Regel 2: noch nicht entschieden --------------------------------------

  test 'laufendes Spiel um Platz 5: beide Teams vorläufig „5.–6.", Platz 7 steht schon' do
    teams = (1..8).map { |i| team("T#{i}") }
    game(teams[0], teams[1], home_goals: 3, guest_goals: 2, decides_place: 1)
    game(teams[2], teams[3], home_goals: 3, guest_goals: 2, decides_place: 3)
    game(teams[4], teams[5], decides_place: 5)
    game(teams[6], teams[7], home_goals: 6, guest_goals: 3, decides_place: 7)

    result = standing
    refute result[:complete]
    labels = result[:places].map { |p| [p[:place_label], p[:team_name], p[:provisional]] }
    assert_includes labels, ['5.–6.', 'T5', true]
    assert_includes labels, ['5.–6.', 'T6', true]
    assert_includes labels, ['7.', 'T7', false]
    assert_includes labels, ['8.', 'T8', false]
  end

  test 'Finale ohne Teams (vor dem Halbfinale): Plätze 1 und 2 offen' do
    a1, a2, b1, b2 = two_groups
    game(nil, nil, decides_place: 1, series_title: 'Finale')
    game(a2, b2, home_goals: 1, guest_goals: 0, decides_place: 3)

    result = standing
    refute result[:complete]
    assert_equal [['1.', nil], ['2.', nil], ['3.', 'A2'], ['4.', 'B2']], table
    assert_nil(result[:places].find { |p| [a1.id, b1.id].include?(p[:team_id]) })
  end

  # --- Regel 3: mehrere Spiele mit demselben Platz --------------------------

  test 'zwei Überkreuzspiele mit Platz 5: Sieger 5.–6., Verlierer 7.–8., mit Hinweis' do
    teams = (1..8).map { |i| team("T#{i}") }
    game(teams[0], teams[1], home_goals: 3, guest_goals: 2, decides_place: 1)
    game(teams[2], teams[3], home_goals: 3, guest_goals: 2, decides_place: 3)
    game(teams[4], teams[5], home_goals: 4, guest_goals: 1, decides_place: 5)
    game(teams[6], teams[7], home_goals: 0, guest_goals: 2, decides_place: 5)

    result = standing
    assert result[:complete]
    labels = result[:places].map { |p| [p[:place_label], p[:team_name]] }
    assert_equal [['5.–6.', 'T5'], ['5.–6.', 'T8'], ['7.–8.', 'T6'], ['7.–8.', 'T7']], labels.last(4)
    assert(result[:issues].any? { |i| i[:level] == 'info' && i[:message].include?('gemeinsam') })
  end

  # --- Regel 4: Teams ohne Platzierungsspiel --------------------------------

  # Zwei Gruppen à drei Teams; nur die ersten beiden spielen um Platz 1 und 3.
  # A3 hat 1 Punkt aus 2 Spielen (Unentschieden), B3 0 Punkte.
  def two_groups_of_three
    a = %w[A1 A2 A3].map { |n| team(n) }
    b = %w[B1 B2 B3].map { |n| team(n) }
    game(a[0], a[1], home_goals: 2, guest_goals: 1, group_identifier: 'group_a')
    game(a[0], a[2], home_goals: 3, guest_goals: 0, group_identifier: 'group_a')
    game(a[1], a[2], home_goals: 1, guest_goals: 1, group_identifier: 'group_a')
    game(b[0], b[1], home_goals: 2, guest_goals: 1, group_identifier: 'group_b')
    game(b[0], b[2], home_goals: 5, guest_goals: 0, group_identifier: 'group_b')
    game(b[1], b[2], home_goals: 4, guest_goals: 0, group_identifier: 'group_b')
    game(a[0], b[0], home_goals: 1, guest_goals: 0, decides_place: 1)
    game(a[1], b[1], home_goals: 1, guest_goals: 0, decides_place: 3)
    [a, b]
  end

  test 'gleicher Gruppenplatz ohne Platzierungsspiel: Standard ist der geteilte Platz' do
    two_groups_of_three

    result = standing
    assert result[:complete]
    rest = result[:places].last(2)
    assert_equal([['5.–6.', 'A3'], ['5.–6.', 'B3']], rest.map { |p| [p[:place_label], p[:team_name]] })
    assert_equal 'group', rest.first[:source][:kind]
    assert_equal 3, rest.first[:source][:position]
  end

  test 'Wertung „compare": Vergleich über Punkte je Spiel' do
    @league.update!(final_standing_tiebreak: 'compare')
    two_groups_of_three

    assert_equal [['5.', 'A3'], ['6.', 'B3']], table.last(2)
  end

  test 'Wertung „compare": bei völligem Gleichstand doch geteilt' do
    @league.update!(final_standing_tiebreak: 'compare')
    a = %w[A1 A2].map { |n| team(n) }
    b = %w[B1 B2].map { |n| team(n) }
    game(a[0], a[1], home_goals: 2, guest_goals: 1, group_identifier: 'group_a')
    game(b[0], b[1], home_goals: 2, guest_goals: 1, group_identifier: 'group_b')
    game(a[0], b[0], home_goals: 1, guest_goals: 0, decides_place: 1)

    assert_equal [['3.–4.', 'A2'], ['3.–4.', 'B2']], table.last(2)
  end

  test 'eine Gruppe: Teams ohne Platzierungsspiel bekommen ihren Vorrundenplatz' do
    t = %w[Ost Süd West Nord].map { |n| team(n) }
    game(t[0], t[1], home_goals: 3, guest_goals: 0, group_identifier: 'group_a')
    game(t[0], t[2], home_goals: 3, guest_goals: 0, group_identifier: 'group_a')
    game(t[0], t[3], home_goals: 3, guest_goals: 0, group_identifier: 'group_a')
    game(t[1], t[2], home_goals: 2, guest_goals: 0, group_identifier: 'group_a')
    game(t[1], t[3], home_goals: 2, guest_goals: 0, group_identifier: 'group_a')
    game(t[2], t[3], home_goals: 1, guest_goals: 0, group_identifier: 'group_a')
    game(t[1], t[0], home_goals: 4, guest_goals: 3, decides_place: 1, series_title: 'Finale')

    result = standing
    assert result[:complete]
    assert_equal [['1.', 'Süd'], ['2.', 'Ost'], ['3.', 'West'], ['4.', 'Nord']], table
  end

  test 'Gruppenphase noch nicht beendet: Restplätze sind vorläufig' do
    a1, a2, b1, b2 = two_groups
    b3 = team('B3')
    game(b2, b3, group_identifier: 'group_b')
    game(a1, b1, home_goals: 2, guest_goals: 1, decides_place: 1)

    result = standing
    refute result[:complete]
    rest = result[:places].select { |p| p[:source]&.dig(:kind) == 'group' }
    assert_equal [a2.id, b2.id, b3.id].sort, rest.map { |p| p[:team_id] }.sort
    assert(rest.all? { |p| p[:provisional] })
  end

  # --- Regel 5: Widersprüche ------------------------------------------------

  test 'überlappende Plätze: betroffene Plätze offen, Hinweis' do
    teams = (1..6).map { |i| team("T#{i}") }
    game(teams[0], teams[1], home_goals: 3, guest_goals: 2, decides_place: 1)
    game(teams[2], teams[3], home_goals: 3, guest_goals: 2, decides_place: 3)
    game(teams[4], teams[5], home_goals: 3, guest_goals: 2, decides_place: 4)

    result = standing
    refute result[:complete]
    assert(result[:issues].any? { |i| i[:level] == 'error' && i[:message].include?('überschneiden') })
    assert_equal [['1.', 'T1'], ['2.', 'T2']], table.first(2)
    assert(result[:places].none? { |p| %w[T3 T4 T5 T6].include?(p[:team_name]) })
  end

  test 'Team in zwei platzentscheidenden Spielen: Plätze offen, Hinweis' do
    # Vier Teams, damit Platz 3–4 existiert und nur der Doppeleinsatz auffällt.
    t = (1..4).map { |i| team("T#{i}") }
    game(t[2], t[3], home_goals: 1, guest_goals: 0, group_identifier: 'group_a')
    game(t[0], t[1], home_goals: 3, guest_goals: 2, decides_place: 1)
    game(t[1], t[2], home_goals: 3, guest_goals: 2, decides_place: 3)

    result = standing
    refute result[:complete]
    assert(result[:issues].any? { |i| i[:message].include?('T2 ist in mehreren') })
    assert(result[:places].none? { |p| p[:team_name] == 'T2' })
  end

  # Fachtest Staging: „33“ statt „3“ getippt. Ohne Prüfung hingen die beiden
  # Teams als 33. und 34. hinten an, und ihre echten Plätze standen leer.
  test 'Platz jenseits der Teamzahl: Spiel vergibt nichts, Plätze offen, Hinweis' do
    a1, a2, b1, b2 = two_groups
    game(a1, b1, home_goals: 4, guest_goals: 5, series_title: 'Finale', decides_place: 1)
    game(a2, b2, home_goals: 3, guest_goals: 1, series_title: 'Spiel um Platz 3', decides_place: 33)

    result = standing
    refute result[:complete]
    assert_equal [['1.', 'B1'], ['2.', 'A1'], ['3.', nil], ['4.', nil]], table
    assert(result[:issues].any? do |i|
      i[:level] == 'error' && i[:message].include?('Platz 33.–34.') && i[:message].include?('nur 4 Teams')
    end)
  end

  # --- Feld am Spiel --------------------------------------------------------

  test 'decides_place: nur bei Spielen ohne Gruppe, 0 und leer heißen „keiner"' do
    a1, a2 = two_groups
    grouped = Game.new(game_day: @game_day, home_team: a1, guest_team: a2, group_identifier: 'group_a', decides_place: 1)
    refute grouped.valid?
    assert grouped.errors[:decides_place].any?

    [0, '', nil].each do |value|
      g = Game.new(game_day: @game_day, home_team: a1, guest_team: a2, decides_place: value)
      g.valid?
      assert_nil g.decides_place
      assert_empty g.errors[:decides_place]
    end

    refute Game.new(game_day: @game_day, home_team: a1, guest_team: a2, decides_place: 100).valid?
  end

  test 'final_standing_tiebreak: nur shared oder compare' do
    @league.final_standing_tiebreak = 'losen'
    refute @league.valid?
    assert_equal 'shared', League.new.final_standing_tiebreak
  end
end
