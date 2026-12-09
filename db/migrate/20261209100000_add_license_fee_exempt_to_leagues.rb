# Lizenzen kostenfrei je Liga (#1005), etwa fuer Auswahlturniere wie die U17
# Trophy. Setzen und sehen duerfen das Feld nur bundesweite Admins; die
# Gebuehrenrechnung laesst die Lizenzen solcher Ligen weg.
class AddLicenseFeeExemptToLeagues < ActiveRecord::Migration[7.2]
  def change
    add_column :leagues, :license_fee_exempt, :boolean, default: false, null: false,
                                                        comment: 'Lizenzen dieser Liga kostenfrei (#1005), nur bundesweite Admins'
  end
end
