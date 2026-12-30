require 'test_helper'

# Ligenwettbewerb GF-Erwachsene, Pflichtfelder und Hauptrunde je Team (api#891).
class LeagueGfCompetitionTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
    @go = create(:game_operation)
  end

  def liga(**attrs)
    create(:league, { game_operation: @go, league_modus: 'league', field_size: 'GF', age_group: 'Herren',
                      league_class_id: 'rl' }.merge(attrs))
  end

  test 'Herren- und Damen-GF im Modus Liga gehören zum Ligenwettbewerb' do
    assert liga.gf_league_competition?
    assert liga(age_group: 'Damen', female: true).gf_league_competition?
  end

  test 'Jugend, Ü30, Kleinfeld und Pokal gehören nicht dazu' do
    assert_not liga(age_group: 'U17 Junioren').gf_league_competition?
    assert_not liga(age_group: 'Ü30').gf_league_competition?
    assert_not liga(field_size: 'KF').gf_league_competition?
    pokal = liga(league_modus: 'cup', league_class_id: nil)
    assert_not pokal.gf_league_competition?
    assert pokal.gf_cup_competition?
    assert pokal.gf_counting_competition?
  end

  test 'Fortführungen gehören dazu, DM und Trophy nicht' do
    haupt = liga
    playoff = liga(league_modus: 'playoff', continuation_type: 'playoff', league_ids_preround: [haupt.id])
    meister = liga(league_modus: 'champ', continuation_type: 'league_championship', league_ids_preround: [haupt.id])
    dm = liga(league_modus: 'champ', continuation_type: 'dm', league_ids_preround: [haupt.id])
    assert playoff.gf_league_competition?
    assert meister.gf_league_competition?
    assert_not dm.gf_league_competition?
    assert_not dm.gf_counting_competition?
  end

  test 'Pflichtfelder: Feldgröße, Altersklasse, im Modus Liga die Ligaklasse' do
    neu = build(:league, game_operation: @go, league_modus: 'league', league_class_id: nil, field_size: nil,
                         age_group: nil)
    assert_not neu.valid?
    assert neu.errors[:field_size].any?
    assert neu.errors[:age_group].any?
    assert neu.errors[:league_class_id].any?

    pokal = build(:league, game_operation: @go, league_modus: 'cup', league_class_id: nil,
                           field_size: 'GF', age_group: 'Herren')
    assert pokal.valid?, pokal.errors.full_messages.inspect
  end

  test 'Altligen und Ligen ohne Modus bleiben speicherbar' do
    alt = create(:league, game_operation: @go, legacy_league: true)
    alt.update!(name: 'Umbenannt')
    ohne_modus = create(:league, game_operation: @go)
    ohne_modus.update!(name: 'Auch umbenannt')
    assert_equal 'Auch umbenannt', ohne_modus.reload.name
  end

  test 'Fortführung übernimmt Feldgröße, Altersklasse, Ligaklasse und female aus der Vorrunde' do
    haupt = liga(age_group: 'Damen', female: true, league_class_id: '2fbl')
    playoff = create(:league, game_operation: @go, league_modus: 'playoff', continuation_type: 'playoff',
                              league_ids_preround: [haupt.id], league_class_id: nil, field_size: nil, age_group: nil)
    assert_equal 'GF', playoff.field_size
    assert_equal 'Damen', playoff.age_group
    assert_equal '2fbl', playoff.league_class_id
    assert playoff.female
  end

  test 'Hauptrunde je Team: gespeichertes Vorrundenteam, auch aus der zweiten Vorrunde, mehrstufig' do
    a = liga(name: 'RL A')
    b = liga(name: 'RL B')
    club = create(:club)
    team_b = create(:team, league: b, club:, name: 'Team B')
    meister = liga(name: 'RL-Meisterschaft', league_modus: 'champ', continuation_type: 'league_championship',
                   league_ids_preround: [a.id, b.id])
    m_team = create(:team, league: meister, club:, name: 'Team M', preround_team: team_b)
    relegation = liga(name: 'Relegation', league_modus: 'league', continuation_type: 'relegation',
                      league_ids_preround: [meister.id])
    r_team = create(:team, league: relegation, club:, name: 'Team R', preround_team: m_team)

    assert_equal team_b, m_team.main_round_team
    assert_equal team_b, r_team.main_round_team
    assert_equal b, r_team.main_round_league
  end

  test 'Mannschaft, die selbst weiterspielt, ist ihre eigene Hauptrunde' do
    haupt = liga
    team = create(:team, league: haupt)
    liga(league_modus: 'playoff', continuation_type: 'playoff', league_ids_preround: [haupt.id])
    assert_equal team, team.main_round_team
  end

  test 'Änderungen an Wettbewerbsfeldern werden versioniert' do
    l = liga
    assert_difference -> { l.versions.count }, 1 do
      l.update!(age_group: 'Damen')
    end
  end
end
