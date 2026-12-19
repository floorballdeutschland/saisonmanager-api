# Kontingent nach § 6.6 / § 6.7 LZO als Warnung (api#891 Abschnitt 10,
# Vorstufe zu #1063).
#
# Je Großfeldteam höchstens sechs Personen mit zwei GF-Ligalizenzen, die nicht
# mehr U19-spielberechtigt sind; davon höchstens zwei mit 1. FBL + 2. FBL.
#
#   - Gezählt wird an beiden Teams einer Kombination, egal welche Lizenz dort
#     die Erstlizenz ist, und immer am Team der Hauptrunde.
#   - Gezählt wird nach der gespeicherten Kombination (aktives Paar), nicht nach
#     dem Lizenzstatus: Eine nur zurückgesetzte Lizenz gibt keinen Platz frei.
#   - Nur Teams in FD-Ligen (Vorgaben der LZO FD); LV-Werte folgen mit #1063.
#   - U19-Grenze: bis #1064 der häufigste U19-Stichtag der Saison.
#
# Die Erteilung bleibt möglich; die Maske zeigt die Warnung.
class GfQuotaWarning
  LIMIT = 6
  TOP_LIMIT = 2
  TOP_CLASSES = %w[1fbl 2fbl].freeze

  def initialize(pair)
    @pair = pair
  end

  def messages
    return [] unless @pair&.active? && !@pair.not_counted

    teams = Team.includes(:league).where(id: [@pair.erst_team_id, @pair.zweit_team_id]).filter_map(&:main_round_team)
    teams.uniq(&:id).flat_map { |team| team_messages(team) }
  end

  private

  def team_messages(team)
    league = team.league
    return [] unless league&.game_operation&.national?

    pairs = counted_pairs(team)
    result = []
    if pairs.size > LIMIT
      result << "Kontingent § 6.6 LZO: #{team.name} hat #{pairs.size} Personen mit zwei GF-Ligalizenzen " \
                "(höchstens #{LIMIT})."
    end
    top = pairs.count { |p| top_combination?(p) }
    if top > TOP_LIMIT
      result << "Kontingent § 6.6 LZO: #{team.name} hat #{top} Personen mit Lizenzen in 1. und 2. FBL " \
                "(höchstens #{TOP_LIMIT})."
    end
    result
  end

  def counted_pairs(team)
    pairs = GfLicensePair.active.where(season_id: @pair.season_id, female: @pair.female, not_counted: false)
                         .where('erst_team_id = :id OR zweit_team_id = :id', id: team.id).to_a
    birthdates = Player.where(id: pairs.map(&:player_id)).pluck(:id, :birthdate).to_h
    pairs.reject { |p| u19_eligible?(birthdates[p.player_id]) }
  end

  def top_combination?(pair)
    classes = Team.includes(:league).where(id: [pair.erst_team_id, pair.zweit_team_id])
                  .filter_map { |t| t.main_round_league&.league_class_id.to_s.downcase }
    classes.sort == TOP_CLASSES
  end

  def u19_eligible?(birthdate)
    return false if birthdate.blank? || u19_deadline.nil?

    birthdate.to_date >= u19_deadline
  end

  # Häufigster Stichtag („geboren ab“) der U19-Ligen der Saison.
  def u19_deadline
    return @u19_deadline if defined?(@u19_deadline)

    @u19_deadline = League.where(season_id: @pair.season_id.to_s, before_deadline: false)
                          .where('age_group ILIKE ?', 'U19%').where.not(deadline: nil)
                          .pluck(:deadline).tally.max_by { |_, n| n }&.first
  end
end
