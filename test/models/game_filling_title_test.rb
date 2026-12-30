require 'test_helper'

# Anzeigetext der Autobelegung („Gewinner Halbfinale 1“), #1000.
class GameFillingTitleTest < ActiveSupport::TestCase
  setup do
    go = GameOperation.create!(name: 'Test GO', short_name: 'TGO')
    @league = League.create!(game_operation: go, name: 'DM', season_id: '1', table_modus: 'classic',
                             league_modus: 'champ', field_size: 'GF', age_group: 'Herren')
    club = Club.create!
    arena = Arena.create!(name: 'Testhalle', city: 'Teststadt')
    @game_day = GameDay.create!(league: @league, arena: arena, club: club, number: 1, date: '2025-01-01')
    @home = Team.create!(league: @league, club: club, name: 'Heim')
    @guest = Team.create!(league: @league, club: club, name: 'Gast')
  end

  def game(number, **attrs)
    Game.create!({
      game_day: @game_day, game_number: number.to_s, home_team: @home, guest_team: @guest,
      started: false, ended: false, forfait: 0, overtime: false, legacy: false, events: []
    }.merge(attrs))
  end

  # Die Parameter-Spalten sind Strings: Die ID des Bezugsspiels kommt als
  # "46296" an. Verglichen mit der Integer-ID fand die Suche nie ein Spiel.
  test 'nennt Gewinner und Verlierer des Bezugsspiels trotz String-Parameter' do
    semi1 = game(1, series_title: 'Halbfinale', series_number: '1')
    semi2 = game(2, series_title: 'Halbfinale', series_number: '2')
    final = game(3, series_title: 'Finale',
                    home_team_filling_rule: 'game_winner', home_team_filling_parameter: semi1.id.to_s,
                    guest_team_filling_rule: 'game_loser', guest_team_filling_parameter: semi2.id.to_s)

    assert_equal 'Gewinner Halbfinale 1', final.home_team_filling_title
    assert_equal 'Verlierer Halbfinale 2', final.guest_team_filling_title
  end

  test 'nennt ohne Rundentitel die Spielnummer' do
    semi = game(7)
    final = game(8, home_team_filling_rule: 'game_winner', home_team_filling_parameter: semi.id.to_s)

    assert_equal 'Gewinner Spiel 7', final.home_team_filling_title
  end

  test 'meldet ein Bezugsspiel aus einer anderen Liga weiterhin als Fehler' do
    final = game(9, home_team_filling_rule: 'game_winner', home_team_filling_parameter: '999999')

    assert_equal 'Fehler', final.home_team_filling_title
  end

  test 'Gruppenplatz bleibt unverändert' do
    semi = game(10, home_team_filling_rule: 'place_a', home_team_filling_parameter: '1')

    assert_equal 'Gruppe A / Platz 1', semi.home_team_filling_title
  end
end
