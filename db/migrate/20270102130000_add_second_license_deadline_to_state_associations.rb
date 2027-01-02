# Eigene Frist eines Landesverbands für Zweitlizenz-Anträge ("MM-DD"), leer =
# nur die bundesweite Frist (#1063; SBK Ost § 5 Abs. 3: 15.01.).
class AddSecondLicenseDeadlineToStateAssociations < ActiveRecord::Migration[7.2]
  def change
    add_column :state_associations, :second_license_deadline, :string
  end
end
