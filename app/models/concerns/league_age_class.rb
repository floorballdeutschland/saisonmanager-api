# Altersgrenzen der Liga aus der Altersklasse (#1064).
#
# Ab der Saison `Setting#age_classes_from_season` übernimmt eine Liga Stichtag,
# Richtung und Overage aus ihrer Altersklasse (AgeClass); die Werte stehen
# weiter in deadline/before_deadline/female_overage_years, damit alle
# bisherigen Prüfungen (age_eligible?) unverändert lesen. Ligen älterer
# Saisons behalten ihre gespeicherten Werte. Eine Ausnahme an der Liga
# (age_limit_override) braucht eine Begründung; dann bleiben die eigenen
# Werte stehen und die Maske zeigt die Abweichung.
module LeagueAgeClass
  extend ActiveSupport::Concern

  included do
    before_validation :apply_age_class_limits
    validates :age_limit_override_reason, presence: { message: 'ist bei einer Ausnahme Pflicht' },
                                          if: :age_limit_override
  end

  class_methods do
    # Ligen, deren Saison ab `from_season` beginnt.
    def age_class_season_ids(from_season = Setting.age_classes_from_season)
      from_year = Setting.season_start_year(from_season)
      return [] unless from_year

      Setting.seasons_hash.keys.select { |sid| Setting.season_start_year(sid).to_i >= from_year }
    end
  end

  def age_class
    AgeClass.for_age_group(effective_age_group)
  end

  # Gilt für diese Liga die Berechnung aus der Altersklasse? Eine Klasse
  # ohne Grenze (Herren, Damen, Ü30: kind none) setzt nichts: Die Liga behält
  # ihre eigenen Werte (Review 23.12.2026, sonst löschte der Abgleich etwa den
  # Stichtag einer Ü30-Liga).
  def age_limits_from_class?
    from_year = Setting.season_start_year(Setting.age_classes_from_season)
    own_year = Setting.season_start_year(season_id)
    from_year.present? && own_year.present? && own_year >= from_year && age_class_sets_limits?
  end

  def age_class_sets_limits?
    age_class&.limits_for(season_id).present?
  end

  # Berechnete Werte für Maske und Prüflauf: nil ohne Altersklasse.
  def age_class_limits
    age_class_obj = age_class
    return nil unless age_class_obj

    limits = age_class_obj.limits_for(season_id)
    { key: age_class_obj.key, text: age_class_obj.limits_text(season_id),
      deadline: limits&.dig(:deadline), before_deadline: limits ? limits[:before_deadline] : false,
      female_overage_years: limits&.dig(:female_overage_years) }
  end

  # Weichen die gespeicherten Werte von der Altersklasse ab?
  def age_limit_deviation?
    computed = age_class_limits
    return false unless computed && computed[:deadline]

    deadline != computed[:deadline] ||
      (deadline.present? && before_deadline.present? != computed[:before_deadline]) ||
      female_overage_years != computed[:female_overage_years]
  end

  def age_class_hash
    computed = age_class_limits
    {
      age_limit_override:, age_limit_override_reason:,
      age_limits_from_class: age_limits_from_class?,
      age_class_limits: computed&.merge(deadline: computed[:deadline]&.iso8601),
      age_limit_deviation: age_limit_deviation?
    }
  end

  private

  def apply_age_class_limits
    self.age_limit_override_reason = age_limit_override_reason.presence
    return if age_limit_override || !age_limits_from_class?

    computed = age_class_limits
    self.deadline = computed[:deadline]
    self.before_deadline = computed[:before_deadline]
    self.female_overage_years = computed[:female_overage_years]
  end
end
