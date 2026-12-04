# Reiner Lesezugang zu den Overlay-Daten eines Spieltags, je Verein
# (feedback#82). Eigene Tabelle statt einer Spalte an game_day_overlay_links:
# Das Steuer-Token des Ausrichters ist eines je Spieltag (eindeutiger Index),
# und sein Erzeugen und Zurueckziehen raeumt alle Links des Spieltags ab. Ein
# Lesetoken darin wuerde dabei still mit verschwinden.
class CreateGameDayOverlayReadLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :game_day_overlay_read_links do |t|
      t.references :game_day, null: false, foreign_key: true, index: false
      t.references :club, null: false, foreign_key: true
      t.references :created_by, null: false, foreign_key: { to_table: :users }
      t.string :token_digest, null: false
      t.datetime :valid_from
      t.datetime :expires_at, null: false
      t.timestamps
    end

    add_index :game_day_overlay_read_links, %i[game_day_id club_id], unique: true
    add_index :game_day_overlay_read_links, :token_digest, unique: true
  end
end
