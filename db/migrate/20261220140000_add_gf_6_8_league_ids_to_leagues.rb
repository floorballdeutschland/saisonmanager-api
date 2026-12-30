# Relegation / Meisterschaft nach § 6.8 LZO (api#891 Abschnitt 9): die
# ausdrücklich gewählten betroffenen Ligen. Leer = Schalter aus.
class AddGf68LeagueIdsToLeagues < ActiveRecord::Migration[7.2]
  def change
    add_column :leagues, :gf_6_8_league_ids, :integer, array: true, null: false, default: []
  end
end
