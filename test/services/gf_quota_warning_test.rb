require 'test_helper'

# Kontingent § 6.6 LZO als Warnung (api#891 Abschnitt 10).
class GfQuotaWarningTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
    AgeClass.seed_defaults!
    @fd = create(:game_operation, :national)
    @lv = create(:game_operation)
    @bl1 = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '1fbl')
    @bl2 = create(:league, game_operation: @fd, league_modus: 'league', league_class_id: '2fbl')
    @rl = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl')
    @rl2 = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl')
    @team = create(:team, league: @bl1, club: create(:club), name: 'Bundesligateam')
    @team_2fbl = create(:team, league: @bl2, club: create(:club))
    @team_rl = create(:team, league: @rl, club: create(:club))
    @u19 = create(:league, game_operation: @lv, league_modus: 'league', age_group: 'U19 Junioren',
                           deadline: Date.new(2007, 1, 1), before_deadline: false)
  end

  def pair(erst, zweit, birthdate: Date.new(1995, 5, 5))
    player = create(:player, birthdate:)
    GfLicensePair.create!(player_id: player.id, season_id: 18, female: false,
                          erst_license_id: SecureRandom.uuid, erst_team_id: erst.id, erst_club_ids: [erst.club_id],
                          zweit_license_id: SecureRandom.uuid, zweit_team_id: zweit.id,
                          zweit_club_ids: [zweit.club_id])
  end

  test 'sechs Kombinationen: keine Warnung; die siebte warnt am FD-Team, nicht am LV-Team' do
    6.times { pair(@team, @team_rl) }
    assert_empty GfQuotaWarning.new(GfLicensePair.last).messages

    siebte = pair(@team, @team_rl)
    messages = GfQuotaWarning.new(siebte).messages
    assert_equal 1, messages.size
    assert_match(/Bundesligateam hat 7 Personen/, messages.first)
    # Fund 21 (Staging-Test 28.12.2026): flüssiger Warntext.
    assert_equal 'Kontingent nach § 6.6 LZO überschritten: Bundesligateam hat 7 Personen mit zwei GF-Lizenzen ' \
                 '(höchstens 6).', messages.first
  end

  test 'U19-Spielberechtigte zählen nicht mit' do
    6.times { pair(@team, @team_rl) }
    junior = pair(@team, @team_rl, birthdate: Date.new(2008, 3, 1))
    assert_empty GfQuotaWarning.new(junior).messages
  end

  test 'mehr als zwei Personen mit 1. und 2. FBL warnen an beiden Teams' do
    2.times { pair(@team, @team_2fbl) }
    dritte = pair(@team_2fbl, @team)
    messages = GfQuotaWarning.new(dritte).messages
    assert_equal 2, messages.size
    assert(messages.all? { |m| m.include?('1. FBL und 2. FBL') })
  end

  test 'aufgelöste und nicht gezählte Kombinationen zählen nicht' do
    6.times { pair(@team, @team_rl) }
    GfLicensePair.last.update!(dissolved_at: Time.current, dissolved_reason: 'transfer')
    neue = pair(@team, @team_rl)
    assert_empty GfQuotaWarning.new(neue).messages
  end

  test 'Fund 21: Warntext für Ligen eines Landesverbands' do
    @lv.state_association.update!(gf_quota_limit: 1)
    2.times { pair(@team_rl, create(:team, league: @rl2, club: create(:club))) }
    warnings = GfQuota.new(@team_rl).warnings
    assert_equal 1, warnings.size
    assert_match(/\AKontingent nach der Ordnung des Landesverbands überschritten: /, warnings.first)
  end

  # Fund 18/19 (Staging-Test 28.12.2026): Tabelle mit Rollen, Liga und
  # Spielbetrieb; nicht gezählte U19-Spielberechtigte eigens.
  test 'Kontingent-Übersicht nennt Rollen, andere Liga und nicht gezählte U19' do
    adult = pair(@team, @team_rl)
    junior = pair(@team_rl, @team, birthdate: Date.new(2008, 3, 1))
    summary = GfQuota.new(@team).summary

    person = summary[:persons].sole
    assert_equal adult.player_id, person[:player_id]
    assert_equal 'erstlizenz', person[:role_here]
    assert_equal 'zweitlizenz', person[:other_role]
    assert_equal @team_rl.id, person[:other_team_id]
    assert_equal @rl.name, person[:other_league_name]
    assert_equal @lv.short_name.presence || @lv.name, person[:other_game_operation]

    skipped = summary[:not_counted].sole
    assert_equal junior.player_id, skipped[:player_id]
    assert_equal 'u19', skipped[:reason]
    assert_equal @team_rl.name, skipped[:other_team_name]
    assert_equal @rl.name, skipped[:other_league_name]
  end

  # Review 29.12.2026: keine Abfragen je Person für Liga und Spielbetrieb.
  test 'Personenzeilen der Übersicht fragen Liga und Spielbetrieb nicht nach' do
    team_rl2 = create(:team, league: @rl2, club: create(:club))
    # Fortführung mit gespeichertem Vorrundenteam: zählt mit der Liga der Hauptrunde.
    playoff = create(:league, game_operation: @lv, league_modus: 'league', league_class_id: 'rl',
                              league_ids_preround: [@rl.id])
    playoff_team = create(:team, league: playoff, club: @team_rl.club, preround_team: @team_rl)
    pair(@team, playoff_team)
    2.times { pair(@team, team_rl2) }
    2.times { pair(@team, @team_2fbl) }
    quota = GfQuota.new(@team)
    entries = quota.send(:all_entries)
    players = Player.where(id: entries.map(&:player_id)).index_by(&:id)
    teams = quota.send(:summary_teams, entries)
    rows = nil
    queries = count_queries { rows = entries.map { |e| quota.send(:person_json, e, players, teams) } }
    assert_equal 0, queries
    assert_equal [@bl2.name, @rl.name, @rl2.name], rows.map { |r| r[:other_league_name] }.uniq.sort
    assert(rows.all? { |r| r[:other_game_operation].present? })
  end

  def count_queries(&)
    count = 0
    counter = ->(*, payload) { count += 1 unless payload[:name].in?(%w[SCHEMA TRANSACTION]) || payload[:cached] }
    ActiveSupport::Notifications.subscribed(counter, 'sql.active_record', &)
    count
  end
end
