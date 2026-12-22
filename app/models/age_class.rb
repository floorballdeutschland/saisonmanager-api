# Altersgrenze je Altersklasse (#1064). Bundesweit; abweichende Regeln laufen
# über eine Ausnahme an der Liga (League#age_limit_override).
#
# Die Grenze einer Saison rechnet sich aus deren Startjahr: U19 mit 18 Jahren,
# Saison 2026/27 → geboren ab 01.01.2008. Regeln „am Spieltag“ (Ü30,
# Mindestalter 15 im Großfeld der Erwachsenen) stehen weiter an der Liga
# (minimum_age), ein dort gesetztes Mindestalter geht vor.
class AgeClass < ApplicationRecord
  has_paper_trail

  KINDS = %w[born_from born_until none].freeze
  U_CLASSES = %w[U19 U17 U15 U13 U11 U9 U7 U5].freeze
  DEFAULTS = (U_CLASSES.map { |key| { key:, kind: 'born_from', years: key.delete('U').to_i - 1 } } +
              %w[Herren Damen Ü30].map { |key| { key:, kind: 'none', years: nil } }).freeze

  validates :key, presence: true, uniqueness: true
  validates :kind, inclusion: { in: KINDS }
  validates :years, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than: 100 },
                    unless: -> { kind == 'none' }
  validates :reference_day, format: { with: /\A(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])\z/, message: 'als MM-TT angeben' }
  validates :female_overage_years, numericality: { only_integer: true, greater_than: 0, less_than: 10 },
                                   allow_nil: true
  validate :overage_only_with_born_from

  before_validation do
    self.years = nil if kind == 'none'
    self.female_overage_years = nil if female_overage_years.blank?
  end

  # Legt die Vorgaben an, die fehlen (Migration, Tests, neue Umgebung).
  def self.seed_defaults!
    DEFAULTS.each do |attrs|
      find_or_create_by!(key: attrs[:key]) do |age_class|
        age_class.kind = attrs[:kind]
        age_class.years = attrs[:years]
      end
    end
  end

  # "U19 Junioren" → "U19", "Herren" → "Herren"
  def self.key_for(age_group)
    age_group.to_s.strip.split(/\s+/).first.presence
  end

  def self.for_age_group(age_group)
    key = key_for(age_group)
    key && find_by(key:)
  end

  # Spielberechtigt in der Altersklasse `key` (z. B. "U19") in der Saison,
  # einschließlich Overage für Spielerinnen. Ohne Altersklasse oder ohne
  # Grenze: true.
  def self.eligible?(key, birthdate, season_id, gender = nil)
    age_class = find_by(key:)
    age_class.nil? || age_class.eligible?(birthdate, season_id, gender)
  end

  # { deadline:, before_deadline:, female_overage_years: } für die Saison oder
  # nil, wenn die Altersklasse keine Grenze hat oder die Saison kein Startjahr.
  def limits_for(season_id)
    year = Setting.season_start_year(season_id)
    return nil if kind == 'none' || year.nil? || years.nil?

    month, day = reference_day.split('-').map(&:to_i)
    day = 28 if month == 2 && day == 29
    { deadline: Date.new(year - years, month, day), before_deadline: kind == 'born_until',
      female_overage_years: kind == 'born_from' ? female_overage_years : nil }
  end

  def eligible?(birthdate, season_id, gender = nil)
    limits = limits_for(season_id)
    dob = parse_date(birthdate)
    return true if limits.nil? || dob.nil?
    return dob <= limits[:deadline] if limits[:before_deadline]
    return true if dob >= limits[:deadline]

    overage = limits[:female_overage_years]
    overage.present? && gender.to_s.strip.upcase == 'W' && dob >= limits[:deadline].advance(years: -overage)
  end

  # Text wie an der Liga: "geboren ab 01.01.2008".
  def limits_text(season_id)
    limits = limits_for(season_id)
    return 'keine Altersgrenze' unless limits

    text = "#{limits[:before_deadline] ? 'geboren bis' : 'geboren ab'} #{limits[:deadline].strftime('%d.%m.%Y')}"
    return text unless limits[:female_overage_years]

    "#{text}, Spielerinnen: geboren ab " \
      "#{limits[:deadline].advance(years: -limits[:female_overage_years]).strftime('%d.%m.%Y')}"
  end

  def as_admin_json(season_ids = [])
    {
      id:, key:, kind:, years:, reference_day:, female_overage_years:,
      seasons: season_ids.map do |sid|
        limits = limits_for(sid)
        { season_id: sid.to_s, season_name: Setting.season_name(sid), text: limits_text(sid),
          deadline: limits&.dig(:deadline)&.iso8601 }
      end
    }
  end

  private

  def parse_date(value)
    return value if value.is_a?(Date)
    return nil if value.blank?

    Date.parse(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  def overage_only_with_born_from
    return if female_overage_years.blank? || kind == 'born_from'

    errors.add(:female_overage_years, 'gilt nur bei einem Höchstalter („geboren ab“)')
  end
end
