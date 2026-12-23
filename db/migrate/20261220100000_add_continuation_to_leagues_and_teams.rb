# Fortführungen (api#1065, Vorarbeit zu #891): Art der Fortführung an der Liga und
# die gespeicherte Zuordnung einer Mannschaft zu ihrem Vorrundenteam.
#
# Die Art wird nicht aus dem Ligamodus abgeleitet: `champ` deckt DM, Trophy und
# RL-Meisterschaft ab, und die bayerischen Meister- und Platzierungsrunden laufen im
# Modus `league`. Der Prüflauf vom 19.12.2026 hat gezeigt, dass sie sich auch aus dem
# Bestand nicht ableiten lässt.
class AddContinuationToLeaguesAndTeams < ActiveRecord::Migration[8.1]
  def change
    add_column :leagues, :continuation_type, :string,
               comment: 'Art der Fortführung (League::CONTINUATION_TYPES); nil = keine Fortführung'
    add_column :teams, :preround_team_id, :bigint,
               comment: 'Vorrundenteam dieser Mannschaft (eigene Fortführungs-Mannschaft); nil = keine Zuordnung'
    add_index :teams, :preround_team_id, where: 'preround_team_id IS NOT NULL'
  end
end
