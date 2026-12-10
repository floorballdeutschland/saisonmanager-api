require 'test_helper'

# „ohne Gruppe" kam aus dem Spielformular als Text "null" an und erschien in
# der Gruppentabelle als „Gruppe NULL" (#1044).
class GameGroupIdentifierTest < ActiveSupport::TestCase
  setup do
    create(:setting)
    @league = create(:league)
    @game_day = create(:game_day, league: @league, number: 1)
  end

  test 'Platzhalter und Leertext werden zu keiner Gruppe' do
    ['null', 'NULL', ' null ', 'undefined', '', '   '].each do |wert|
      game = create(:game, game_day: @game_day, group_identifier: wert)

      assert_nil game.reload.group_identifier, "#{wert.inspect} sollte keine Gruppe sein"
    end
  end

  test 'eine echte Gruppe bleibt erhalten' do
    game = create(:game, game_day: @game_day, group_identifier: 'group_a')

    assert_equal 'group_a', game.reload.group_identifier
  end

  test 'ein Platzierungsspiel mit "null" erscheint nicht als eigene Gruppe' do
    create(:game, game_day: @game_day, group_identifier: 'group_a')
    halbfinale = create(:game, game_day: @game_day, group_identifier: 'group_a')
    halbfinale.update!(group_identifier: 'null', series_title: 'Halbfinale')

    assert_nil halbfinale.reload.group_identifier
    assert_equal ['group_a'], @league.reload.grouped_table.keys
  end
end
