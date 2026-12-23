# Überträgt die Grenzen der Altersklassen in die Ligen (#1064): alle Ligen ab
# `Setting#age_classes_from_season` ohne Ausnahme. Läuft nach dem Speichern der
# Altersklassen bzw. der Startsaison; `dry_run` liefert nur die Abweichungen
# (Prüflauf, auch für Saisons vor der Startsaison).
class AgeClassSync
  Change = Struct.new(:league_id, :league_name, :season_id, :age_group, :before, :after, :override,
                      keyword_init: true)

  def initialize(season_ids: League.age_class_season_ids, dry_run: false)
    @season_ids = Array(season_ids).map(&:to_s)
    @dry_run = dry_run
  end

  def run
    return [] if @season_ids.empty?

    League.where(season_id: @season_ids).where.not(age_group: [nil, '']).find_each.filter_map do |league|
      next unless league.age_class && league.age_limit_deviation?

      change = change_for(league)
      apply(league) unless @dry_run || league.age_limit_override
      change
    end
  end

  private

  def change_for(league)
    computed = league.age_class_limits
    Change.new(league_id: league.id, league_name: league.name, season_id: league.season_id,
               age_group: league.age_group, override: league.age_limit_override,
               before: text(league.deadline, league.before_deadline, league.female_overage_years),
               after: computed[:text])
  end

  # Mit PaperTrail (Review 23.12.2026): Die Änderung steht in der Historie der
  # Liga und lässt sich nachvollziehen. Ohne Validierung, damit eine alte Liga
  # mit anderem Mangel den Abgleich nicht abbricht.
  def apply(league)
    computed = league.age_class_limits
    league.assign_attributes(deadline: computed[:deadline], before_deadline: computed[:before_deadline],
                             female_overage_years: computed[:female_overage_years])
    league.save!(validate: false)
  end

  def text(deadline, before, overage)
    return 'keine Altersgrenze' if deadline.blank?

    base = "#{before ? 'geboren bis' : 'geboren ab'} #{deadline.strftime('%d.%m.%Y')}"
    overage.present? ? "#{base}, Overage #{overage} J." : base
  end
end
