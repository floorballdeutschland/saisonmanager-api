# Über welchen Streamschlüssel ein Spiel läuft, als Verweis auf die Mannschaft, der
# der Schlüssel gehört (#877). Gebraucht im Pokal und in jedem Wettbewerb, in dem
# Mannschaften aus verschiedenen Ligen aufeinandertreffen: Dort gibt es keine
# ausrichtende Mannschaft in der Liga des Spieltags, und der Schlüssel wird je Spiel
# ermittelt oder von Hand gewählt (GameStreamKey). Ohne den Vermerk könnte der
# Wächter nicht nachvollziehen, über welchen Schlüssel ein Spiel nach einer Auswahl
# von Hand läuft. Kein Fremdschlüssel: Ein gelöschtes Team soll das Spiel nicht
# mitnehmen, der Verweis gilt dann einfach als leer.
class AddStreamKeyTeamIdToGames < ActiveRecord::Migration[7.2]
  def change
    add_column :games, :stream_key_team_id, :bigint
  end
end
