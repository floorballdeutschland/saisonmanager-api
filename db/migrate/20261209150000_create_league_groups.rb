# Ligagruppen je Spielbetrieb (api#1012, fe#724): fassen Ligen fuer die
# Navigation zusammen, z. B. "1. FBL Herren" (Hauptrunde + Playoffs) oder
# "Trophys". Reine Darstellung -- die Fachlogik haengt weiter am Ligamodus.
class CreateLeagueGroups < ActiveRecord::Migration[8.1]
  def change
    create_table :league_groups do |t|
      t.references :game_operation, null: false, foreign_key: true
      t.string :name, null: false
      t.timestamps
    end
    add_index :league_groups, 'game_operation_id, lower(name)', unique: true,
                                                                name: 'index_league_groups_on_go_and_lower_name'

    add_reference :leagues, :league_group, null: true,
                                           foreign_key: { on_delete: :nullify },
                                           comment: 'Gruppe in der Navigation (api#1012); nil = ungruppiert'
  end
end
