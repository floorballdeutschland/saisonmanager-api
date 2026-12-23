# Spielberechtigung je Person für eine FD-Runde mit LV-Lizenzen, deren Antrag
# nach der Frist gestellt wurde (SPO § 23.16, LZO § 4.13/4.14, #1062 Teil B).
# Erteilt von der SBK FD oder dem Admin, mit Begründung.
class CreateRoundEligibilityGrants < ActiveRecord::Migration[7.2]
  def change
    create_table :round_eligibility_grants do |t|
      t.bigint :league_id, null: false
      t.bigint :player_id, null: false
      t.string :reason, null: false
      t.integer :created_by
      t.timestamps
    end
    add_index :round_eligibility_grants, %i[league_id player_id], unique: true
    add_index :round_eligibility_grants, :player_id
  end
end
