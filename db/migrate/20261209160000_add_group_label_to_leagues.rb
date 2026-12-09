# Kurzbezeichnung einer Liga innerhalb ihrer Ligagruppe (api#1012, fe#724),
# z. B. "Staffel Nord/West" in der Gruppe "2. FBL Herren". Nur fuer die
# Navigation; der Liganame bleibt ueberall sonst unveraendert.
class AddGroupLabelToLeagues < ActiveRecord::Migration[8.1]
  def change
    add_column :leagues, :group_label, :string,
               comment: 'Bezeichnung in der Ligagruppe (Navigation); nil = aus dem Namen abgeleitet'
  end
end
