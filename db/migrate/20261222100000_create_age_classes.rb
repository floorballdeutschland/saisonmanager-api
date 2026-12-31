# Altersgrenzen je Altersklasse statt Stichtag je Liga (#1064). Die Ligen
# übernehmen die berechneten Grenzen ab der Saison `age_classes_from_season`
# (leer = noch nicht); Ausnahmen an der Liga nur mit Begründung.
class CreateAgeClasses < ActiveRecord::Migration[7.2]
  U_CLASSES = %w[U19 U17 U15 U13 U11 U9 U7 U5].freeze

  def up
    create_table :age_classes do |t|
      t.string :key, null: false, comment: 'Erstes Wort von leagues.age_group, z. B. U19, Herren, Ü30'
      t.string :kind, null: false, default: 'none',
                      comment: 'born_from = Höchstalter („geboren ab“), born_until = Mindestalter („geboren bis“), none'
      t.integer :years
      t.string :reference_day, null: false, default: '01-01', comment: 'MM-DD im Jahr (Saisonstart − Jahre)'
      t.integer :female_overage_years
      t.timestamps
    end
    add_index :age_classes, :key, unique: true

    change_table :leagues, bulk: true do |t|
      t.boolean :age_limit_override, null: false, default: false
      t.text :age_limit_override_reason
    end
    add_column :settings, :age_classes_from_season, :string,
               comment: 'Ab dieser Saison übernehmen Ligen die Grenzen der Altersklasse (#1064); leer = noch nicht'

    # Vorgaben wie AgeClass::DEFAULTS (hier fest, damit die Migration nicht vom
    # Modell abhängt): U-Klassen Höchstalter mit (n − 1) Jahren, sonst keine Grenze.
    now = Time.current
    rows = U_CLASSES.map do |key|
      { key:, kind: 'born_from', years: key.delete('U').to_i - 1, reference_day: '01-01', created_at: now,
        updated_at: now }
    end
    # Gleiche Schlüssel in jeder Zeile, sonst verweigert insert_all! (years: nil).
    rows += %w[Herren Damen Ü30].map do |key|
      { key:, kind: 'none', years: nil, reference_day: '01-01', created_at: now, updated_at: now }
    end
    Class.new(ActiveRecord::Base) { self.table_name = 'age_classes' }.insert_all!(rows)
  end

  def down
    remove_column :settings, :age_classes_from_season
    change_table :leagues, bulk: true do |t|
      t.remove :age_limit_override, :age_limit_override_reason
    end
    drop_table :age_classes
  end
end
