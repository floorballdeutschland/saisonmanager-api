# Macht aus einem angesetzten Spiel das dritte Spiel einer 2:0 entschiedenen
# Best-of-3-Serie (#1010, GameSeries): Es bleibt unverändert im Spielplan,
# findet aber nicht statt.
#
# Die Liga wird auf Modus „playoff“ gestellt, das Spiel bekommt Serien-Titel
# und -Nummer, und zwei gewonnene Serienspiele derselben Paarung kommen an
# eigenen Spieltagen weit in der Vergangenheit dazu. So fallen sie aus jedem
# Zeitfenster der geprüften Listen und stören deren Ergebnis nicht.
module ObsoleteSeriesGame
  def make_series_obsolete!(game)
    game_day = game.game_day
    league = game_day.league
    league.update_column(:league_modus, 'playoff')
    home = game.home_team || create(:team, league:)
    guest = game.guest_team || create(:team, league:)
    game.update_columns(home_team_id: home.id, guest_team_id: guest.id,
                        series_title: 'Halbfinale', series_number: '1',
                        started: false, ended: false)

    %w[2020-01-04 2020-01-05].each do |date|
      day = create(:game_day, league:, date:)
      create(:game, game_day: day, home_team: home, guest_team: guest, start_time: '19:00',
                    series_title: 'Halbfinale', series_number: '1', started: true, ended: true,
                    events: [{ 'row' => 1, 'period' => 1, 'home_goals' => 3, 'guest_goals' => 1 }])
    end

    raise 'Serienspiel entfällt nicht' unless GameSeries.obsolete_game?(game.reload)

    game
  end
end
