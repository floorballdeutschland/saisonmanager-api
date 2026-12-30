# Fristen je Landesverband (#1062 Teil B), vererbt wie die übrigen Werte aus
# dem Block „Einstellungen“ (StateAssociation::INHERITED_SETTINGS):
# - license_deadline: Ende der Lizenzierung ("MM-DD", leer = keine Frist)
# - license_request_cutoff: Antragsschluss vor dem Spieltag ("W-HH:MM",
#   leer = keiner)
# - express_request_cutoff: Express-Antrag bis "W-HH:MM" vor dem Spieltag oder
#   "Nh" Stunden vor Spielbeginn; leer = bis Spielbeginn
class AddLicenseDeadlinesToStateAssociations < ActiveRecord::Migration[7.2]
  def change
    change_table :state_associations, bulk: true do |t|
      t.string :license_deadline
      t.string :license_request_cutoff
      t.string :express_request_cutoff
    end
  end
end
