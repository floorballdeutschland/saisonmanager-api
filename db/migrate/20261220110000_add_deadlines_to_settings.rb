# Fristen und Zeitwerte aus SPO/LZO in den Einstellungen (api#1062). Leer heißt:
# überall die Vorgabe aus SettingDeadlines::DEADLINE_DEFINITIONS.
class AddDeadlinesToSettings < ActiveRecord::Migration[7.2]
  def change
    add_column :settings, :deadlines, :jsonb, default: {}, null: false,
                                              comment: 'Abweichende Fristen (api#1062); fehlender Schlüssel = Vorgabe'
  end
end
