# Liga-Kennung (api#891 Abschnitt 6): Staffeln derselben Liga im Sinne der SPO
# tragen dieselbe Kennung, auch über Spielbetriebe hinweg. Leer = der Datensatz
# ist eine eigene Liga. Grundlage der Prüfung „Zweitlizenz nicht in derselben
# Liga“ (§ 6.2.a / § 6.3.a LZO).
class AddDivisionKeyToLeagues < ActiveRecord::Migration[7.2]
  def change
    add_column :leagues, :division_key, :string
    add_index :leagues, %i[season_id division_key], where: 'division_key IS NOT NULL'
  end
end
