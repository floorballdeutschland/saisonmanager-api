# Wer die Adresse der Person geändert hat und wann, für die SBK sichtbar
# (#1063, Festlegung 23.12.2026).
class AddEmailChangeToGfLicenseConsents < ActiveRecord::Migration[7.2]
  def change
    add_column :gf_license_consents, :email_changed_at, :datetime
    add_column :gf_license_consents, :email_changed_by, :integer
  end
end
