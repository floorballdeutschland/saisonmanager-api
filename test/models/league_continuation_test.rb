require 'test_helper'
require 'rake'

# Art der Fortführung und Zuordnung zum Vorrundenteam (api#1065).
class LeagueContinuationTest < ActiveSupport::TestCase
  setup do
    @go = create(:game_operation)
    @haupt = create(:league, game_operation: @go, name: 'Hauptrunde')
  end

  test 'unbekannte Art ist ungültig' do
    league = build(:league, game_operation: @go, continuation_type: 'finale')
    assert_not league.valid?
  end

  test 'Relegation ohne Quellligen ist ungültig, DM und Trophy nicht' do
    assert_not build(:league, game_operation: @go, continuation_type: 'relegation').valid?
    assert build(:league, game_operation: @go, continuation_type: 'relegation', league_ids_preround: [@haupt.id]).valid?
    assert build(:league, game_operation: @go, continuation_type: 'dm').valid?
    assert build(:league, game_operation: @go, continuation_type: 'trophy').valid?
  end

  test 'Altliga ohne Art bleibt ohne Quellligen speicherbar' do
    league = create(:league, game_operation: @go, league_modus: 'playoff')
    league.name = 'umbenannt'
    assert league.save
  end

  test 'gespeicherte Zuordnung schlägt die Heuristik, auch vereinsübergreifend' do
    sg = create(:team, league: @haupt, club: create(:club), name: 'SG Nord')
    folge = create(:league, game_operation: @go, league_ids_preround: [@haupt.id], continuation_type: 'playoff')
    eigen = create(:team, league: folge, club: create(:club), name: 'Nord', preround_team: sg)

    assert_equal sg, folge.preround_team_matches[eigen.id]
    row = folge.continuation_team_overview.find { |r| r[:team_id] == eigen.id }
    assert_equal 'mapped', row[:form]
    assert_equal sg.id, row[:preround_team_id]
  end

  test 'rake leagues:set_continuation_types setzt eindeutige Fälle, Probelauf schreibt nichts' do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    trophy = create(:league, game_operation: @go, season_id: '18', name: 'U15 Herren Trophy', league_modus: 'champ')
    runde = create(:league, game_operation: @go, season_id: '18', name: 'Meisterrunde U13',
                            league_ids_preround: [@haupt.id])
    po_ohne = create(:league, game_operation: @go, season_id: '18', name: '1. FBL Playoffs', league_modus: 'playoff')
    task = Rake::Task['leagues:set_continuation_types']
    run = lambda do
      task.reenable
      task.invoke
    end

    ENV['SEASON'] = '18'
    begin
      assert_output(/PROBELAUF/) { run.call }
      assert_nil trophy.reload.continuation_type

      ENV['APPLY'] = '1'
      assert_output(/ohne Quellligen.*: 1/) { run.call }
    ensure
      ENV.delete('APPLY')
      ENV.delete('SEASON')
    end
    assert_equal 'trophy', trophy.reload.continuation_type
    assert_equal 'placement', runde.reload.continuation_type
    assert_nil po_ohne.reload.continuation_type
  end

  test 'Liga ohne Quellligen meldet no_preround' do
    trophy = create(:league, game_operation: @go, continuation_type: 'trophy')
    create(:team, league: trophy)

    assert_equal ['no_preround'], trophy.continuation_team_overview.pluck(:form)
  end
end
