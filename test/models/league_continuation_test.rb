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

  test 'set_continuation_types überspringt ungültige Ligen und meldet Namen ohne Quellligen (#1079)' do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    kaputt = create(:league, game_operation: @go, season_id: '18', name: 'Platzierungsrunde',
                             league_ids_preround: [@haupt.id])
    kaputt.update_columns(league_class_id: 'gibtsnicht')
    gut = create(:league, game_operation: @go, season_id: '18', name: 'Zwischenrunde Nord',
                          league_ids_preround: [@haupt.id])
    create(:league, game_operation: @go, season_id: '18', name: 'Meisterrunde Süd')
    task = Rake::Task['leagues:set_continuation_types']

    ENV['SEASON'] = '18'
    ENV['APPLY'] = '1'
    out = begin
      capture_io do
        task.reenable
        task.invoke
      end.first
    ensure
      ENV.delete('APPLY')
      ENV.delete('SEASON')
    end
    assert_match(/übersprungen, Liga nicht gültig.*: 1\n  Liga #{kaputt.id}/, out)
    assert_match(/Name klingt nach Fortführung.*: 1\n  Liga \d+ Meisterrunde Süd/, out)
    assert_match(/Rollenabgleich: \d+ Profile geändert/, out)
    assert_nil kaputt.reload.continuation_type
    assert_equal 'placement', gut.reload.continuation_type
  end

  test 'Übersicht: neu ohne Vorrunde und Lücke in der Kette (#1079)' do
    zwischen = create(:league, game_operation: @go, name: 'Zwischenrunde', continuation_type: 'placement',
                               league_ids_preround: [@haupt.id])
    endrunde = create(:league, game_operation: @go, name: 'Endrunde', continuation_type: 'playoff',
                               league_ids_preround: [zwischen.id])
    club = create(:club)
    create(:team, league: @haupt, club:, name: 'A')
    team_z = create(:team, league: zwischen, club:, name: 'A ZR')
    team_e = create(:team, league: endrunde, club:, name: 'A ER', preround_team: team_z)
    neu = create(:team, league: endrunde, club: create(:club), name: 'Neu')
    neu.update!(preround_team_id: neu.id)

    rows = endrunde.continuation_team_overview.index_by { |r| r[:team_id] }
    assert_equal 'mapped', rows[team_e.id][:form]
    assert rows[team_e.id][:chain_gap], 'Zwischenstufe ohne gespeicherte Zuordnung'
    assert_equal 'new_team', rows[neu.id][:form]
    assert_nil rows[neu.id][:preround_team_id]
    assert_not rows[neu.id][:chain_gap]
    assert_empty endrunde.preround_team_matches.slice(neu.id)

    team_z.update!(preround_team_id: Team.find_by(name: 'A').id)
    assert_not endrunde.continuation_team_overview.find { |r| r[:team_id] == team_e.id }[:chain_gap]
  end
end
