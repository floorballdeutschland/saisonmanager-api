# Ende der Lizenzierung je Landesverband (MM-DD, leer = keine Frist) und ob der
# Antragsschluss vor dem Spieltag (LZO § 4.8) auch für die Ligen dieses
# Verbands gilt (#1062 Teil B). Beides vererbt sich wie die übrigen Werte aus
# dem Block „Einstellungen“ (StateAssociation::INHERITED_SETTINGS).
class AddLicenseDeadlinesToStateAssociations < ActiveRecord::Migration[7.2]
  def change
    change_table :state_associations, bulk: true do |t|
      t.string :license_deadline
      t.boolean :license_request_cutoff_enabled, default: false, null: false
    end
  end
end
