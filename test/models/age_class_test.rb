require 'test_helper'

# Altersgrenzen je Altersklasse (#1064). Fixture-Saisons: 17 = 2024/25,
# 18 = 2025/26.
class AgeClassTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
    Setting.current.seasons = Setting.current.seasons.merge('19' => { 'name' => 'Saison 2026/27' })
    Setting.current.save!
    Setting.flush_current_cache
    AgeClass.seed_defaults!
    @go = create(:game_operation)
  end

  test 'U19: Höchstalter aus dem Startjahr der Saison' do
    u19 = AgeClass.find_by!(key: 'U19')
    assert_equal Date.new(2008, 1, 1), u19.limits_for('19')[:deadline]
    assert_equal Date.new(2007, 1, 1), u19.limits_for('18')[:deadline]
    assert_not u19.limits_for('19')[:before_deadline]
    assert_equal 'geboren ab 01.01.2008', u19.limits_text('19')
    assert u19.eligible?(Date.new(2008, 6, 1), '19')
    assert_not u19.eligible?(Date.new(2007, 12, 31), '19')
  end

  test 'Mindestalter („geboren bis“) und keine Grenze' do
    herren = AgeClass.find_by!(key: 'Herren')
    assert_nil herren.limits_for('19')
    assert AgeClass.eligible?('Herren', Date.new(2015, 1, 1), '19')

    herren.update!(kind: 'born_until', years: 15)
    assert_equal({ deadline: Date.new(2011, 1, 1), before_deadline: true, female_overage_years: nil },
                 herren.limits_for('19'))
    assert herren.eligible?(Date.new(2010, 5, 1), '19')
    assert_not herren.eligible?(Date.new(2012, 5, 1), '19')
  end

  test 'Overage nur für Spielerinnen und nur bei Höchstalter' do
    u17 = AgeClass.find_by!(key: 'U17')
    u17.update!(female_overage_years: 1)
    born = Date.new(2009, 6, 1) # ein Jahr zu alt für U17 2026/27 (ab 2010)
    assert u17.eligible?(born, '19', 'W')
    assert_not u17.eligible?(born, '19', 'M')
    assert_match(/Spielerinnen: geboren ab 01\.01\.2009/, u17.limits_text('19'))

    u17.kind = 'none'
    u17.female_overage_years = 1
    assert_not u17.valid?
  end

  test 'Junioren und Juniorinnen gehören zur selben Altersklasse' do
    assert_equal 'U19', AgeClass.key_for('U19 Junioren')
    assert_equal 'U19', AgeClass.key_for('U19 Juniorinnen')
    assert_equal 'Ü30', AgeClass.key_for('Ü30')
  end

  test 'Liga übernimmt die Grenzen erst ab der Startsaison; Ausnahme nur mit Begründung' do
    old = create(:league, game_operation: @go, season_id: '18', age_group: 'U19 Junioren',
                          deadline: Date.new(2006, 9, 1), before_deadline: false)
    Setting.current.update!(age_classes_from_season: '19')
    Setting.flush_current_cache

    old.update!(name: 'umbenannt')
    assert_equal Date.new(2006, 9, 1), old.reload.deadline, 'laufende Saison behält ihren Wert'
    assert old.age_limit_deviation?

    fresh = create(:league, game_operation: @go, season_id: '19', age_group: 'U19 Juniorinnen',
                            deadline: Date.new(2000, 1, 1))
    assert_equal Date.new(2008, 1, 1), fresh.deadline
    assert_not fresh.age_limit_deviation?

    fresh.age_limit_override = true
    fresh.deadline = Date.new(2007, 9, 1)
    assert_not fresh.valid?
    fresh.age_limit_override_reason = 'Sonderregel des LV'
    fresh.save!
    assert_equal Date.new(2007, 9, 1), fresh.reload.deadline
    assert fresh.age_limit_deviation?
    assert fresh.age_class_hash[:age_limit_deviation]
  end

  test 'Mindestalter an der Liga bleibt neben der Altersklasse stehen' do
    Setting.current.update!(age_classes_from_season: '19')
    Setting.flush_current_cache
    league = create(:league, game_operation: @go, season_id: '19', age_group: 'Herren', minimum_age: 15,
                             deadline: Date.new(2010, 1, 1), before_deadline: true)
    assert_equal Date.new(2010, 1, 1), league.deadline, 'Klasse ohne Grenze lässt die Werte der Liga stehen'
    assert_equal 15, league.minimum_age
    assert_not league.age_limit_deviation?
  end

  test 'Ü30 mit eigenem Stichtag: Abgleich lässt ihn stehen, Abgleich mit Historie' do
    ue30 = create(:league, game_operation: @go, season_id: '19', age_group: 'Ü30', deadline: Date.new(1996, 1, 1),
                           before_deadline: true)
    u19 = create(:league, game_operation: @go, season_id: '19', age_group: 'U19 Junioren',
                          deadline: Date.new(2000, 1, 1))
    Setting.current.update!(age_classes_from_season: '19')
    Setting.flush_current_cache

    versions = u19.versions.count
    changes = AgeClassSync.new.run
    assert_equal [u19.id], changes.map(&:league_id)
    assert_equal Date.new(1996, 1, 1), ue30.reload.deadline
    assert_equal Date.new(2008, 1, 1), u19.reload.deadline
    assert_equal versions + 1, u19.versions.count, 'Abgleich steht in der Historie'
  end

  test 'Ü30 ist kein Erst-/Zweitlizenz-Wettbewerb' do
    league = create(:league, game_operation: @go, age_group: 'Ü30', field_size: 'GF')
    assert_not league.gf_adult_competition?
  end
end
