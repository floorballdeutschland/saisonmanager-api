# Regeln eines Landesverbands für Zweitlizenz und Tausch (#1063):
#   - eigene Adresse für die Mails zu diesen Anträgen, leer = SBK-Adresse
#   - Zweitlizenz in Herrenligen nur bis zu dieser Altersklasse, leer = keine Grenze
#   - Tausch nur zwischen Mannschaften desselben Vereins
class AddGfRulesToStateAssociations < ActiveRecord::Migration[7.2]
  def change
    add_column :state_associations, :second_license_email, :string
    add_column :state_associations, :second_license_men_max_class, :string
    add_column :state_associations, :gf_swap_within_club_only, :boolean, null: false, default: false
  end
end
