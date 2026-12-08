# Endplatzierung bei Turnieren (#998).
#
# games.decides_place: Platz, den der Sieger eines Platzierungsspiels erhält
# (Finale = 1, Spiel um Platz 3 = 3); der Verlierer erhält den nächsten. Leer
# bei allen übrigen Spielen, also bei jedem Bestandsspiel.
#
# leagues.final_standing_tiebreak: Wie Teams ohne Platzierungsspiel bei
# gleichem Gruppenplatz gewertet werden: `shared` (geteilter Platz, Standard)
# oder `compare` (Vergleich über die Gruppentabellen). Siehe LeagueFinalStanding.
class AddFinalStandingToGamesAndLeagues < ActiveRecord::Migration[7.2]
  def change
    add_column :games, :decides_place, :integer,
               comment: 'Platzierungsspiel: Platz des Siegers, der Verlierer erhält den nächsten (#998)'
    add_column :leagues, :final_standing_tiebreak, :string, default: 'shared', null: false,
                                                            comment: 'Endplatzierung: shared oder compare (#998)'
  end
end
