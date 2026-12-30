# Nachträgliche Kennzeichnung eines Tauschs als Korrektur (#1061). Der Eintrag
# bleibt stehen; diese Spalten halten fest, wer ihn wann und warum umgedeutet
# hat. `reclassified_entry_id` verweist auf die Korrektur, wenn die SBK einen
# fehlerhaften Tausch korrigiert hat (automatische Kennzeichnung).
class AddReclassificationToGfLicensePairEvents < ActiveRecord::Migration[7.2]
  def change
    change_table :gf_license_pair_events, bulk: true do |t|
      t.string :reclassified_as
      t.string :reclassified_reason
      t.integer :reclassified_by
      t.datetime :reclassified_at
      t.string :reclassified_entry_id
    end
  end
end
