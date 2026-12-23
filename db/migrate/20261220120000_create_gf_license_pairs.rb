# Festes Paar aus Erst- und Zweitlizenz je Saison und Wettbewerb (api#891
# Abschnitt 3). Die Rollen an den Lizenzen (`players.licenses[].gf_role`) bleiben
# die Anzeige; das Paar ist die Grundlage für Tausch, Wiederherstellung nach
# Zurücksetzen und Transfer, Zuständigkeit und Zählung.
class CreateGfLicensePairs < ActiveRecord::Migration[7.2]
  def change
    create_table :gf_license_pairs do |t|
      t.integer :player_id, null: false
      t.integer :season_id, null: false
      t.boolean :female, null: false, default: false
      # Lizenz-IDs (players.licenses[].id) mit Team und den Vereinen der
      # Mannschaft bei Entstehung (Team#all_club_ids, für „dieselbe Kombination
      # nach Transfer“). erst/zweit nach der letzten manuellen Zuordnung.
      t.string :erst_license_id, null: false
      t.integer :erst_team_id
      t.integer :erst_club_ids, array: true, null: false, default: []
      t.string :zweit_license_id, null: false
      t.integer :zweit_team_id
      t.integer :zweit_club_ids, array: true, null: false, default: []
      t.integer :created_by
      # Spielbetrieb der erteilenden SBK bei der Erstzuordnung (Korrektur #1061).
      t.integer :assigned_by_game_operation_id
      t.datetime :dissolved_at
      t.string :dissolved_reason
      t.integer :dissolved_by
      # Paar zählt nicht als Kombination der Saison (z. B. im Bestandsabgleich
      # durch not_league/not_adult beendet).
      t.boolean :not_counted, null: false, default: false
      t.timestamps
    end
    add_index :gf_license_pairs, %i[player_id season_id female]
    add_index :gf_license_pairs, %i[player_id season_id female], unique: true, where: 'dissolved_at IS NULL',
                                                                  name: 'index_gf_license_pairs_active'

    create_table :gf_license_pair_events do |t|
      t.references :gf_license_pair, null: false, foreign_key: true
      # assign, swap, restore, correction (#1061), reclassify, dissolve
      t.string :kind, null: false
      t.string :erst_license_id
      t.string :zweit_license_id
      # Feste Kennung für Verweise aus #1061 (Korrektur).
      t.string :entry_id, null: false
      t.integer :created_by
      t.integer :game_operation_id
      t.string :reason
      t.jsonb :data, null: false, default: {}
      t.datetime :created_at, null: false
    end
    add_index :gf_license_pair_events, :entry_id, unique: true

    # Mails des Abgleichs (Umwandlung, Widerspruch). Aus bis nach dem
    # Bestandsabgleich, dann vom Admin eingeschaltet.
    add_column :settings, :gf_role_mails_enabled, :boolean, null: false, default: false
  end
end
