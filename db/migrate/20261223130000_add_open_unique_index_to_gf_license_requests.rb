# Höchstens ein offener Zweitlizenz- bzw. Tauschantrag je Person und
# Wettbewerb (#1063, Review 23.12.2026). Bisher schützte nur die Sperre am
# Spieler; der Index hält es auch bei einem Weg ohne Sperre.
class AddOpenUniqueIndexToGfLicenseRequests < ActiveRecord::Migration[7.2]
  def change
    add_index :gf_license_requests, %i[player_id kind season_id female], unique: true,
                                                                       where: "status IN ('pending_consents', 'ready')",
                                                                       name: 'index_gf_license_requests_one_open'
  end
end
