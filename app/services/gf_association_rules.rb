# Eigene Regeln eines Landesverbands für Zweitlizenz und Tausch (#1063). Sie
# gelten, sobald eine der beteiligten Mannschaften in einer seiner Ligen spielt,
# auch wenn die andere in einer FD-Liga oder einem anderen Verband spielt. FD hat
# keine solchen Regeln (dort gilt die LZO).
#
# Texte sind Absagen, nil heißt: nichts einzuwenden.
class GfAssociationRules
  def initialize(teams)
    @teams = Array(teams).compact.map(&:main_round_team).compact.uniq(&:id)
  end

  # Herrenligen: Zweitlizenz nur bis zu einer Altersklasse (SBK Ost § 4 Abs. 11:
  # U21). Damenligen haben keine Grenze. Ohne Geburtsdatum keine Absage.
  def age_reason(player, season_id)
    @teams.each do |team|
      next if team.league&.female

      key = association(team)&.effective_second_license_men_max_class
      next if key.blank?

      age_class = self.class.age_class(key)
      next if age_class.eligible?(player.birthdate, season_id, player.gender)

      return "Zweitlizenzen in Herrenligen von #{association(team).settings_source.name} gibt es nur bis zur " \
             "Altersklasse #{key} (#{age_class.limits_text(season_id)}, Ordnung des Landesverbands)."
    end
    nil
  end

  # Tausch nur innerhalb eines Vereins (SBK Ost § 5 Abs. 7). Bei einer
  # Spielgemeinschaft genügt ein gemeinsamer Verein.
  def swap_reason
    return nil if @teams.size < 2 || @teams.map(&:all_club_ids).reduce(:&).any?

    own = @teams.filter_map { |team| association(team) }.find(&:effective_gf_swap_within_club_only)
    return nil unless own

    "Zwischen zwei Vereinen ist ein Tausch bei #{own.settings_source.name} nicht möglich, dafür ist ein Transfer " \
      'nötig (Ordnung des Landesverbands).'
  end

  # Gepflegte Altersklasse (#1064), sonst nach derselben Formel gerechnet: U21
  # gibt es nicht als Liga, als Grenze hier schon.
  def self.age_class(key)
    AgeClass.find_by(key:) || AgeClass.new(key:, kind: 'born_from', years: key.delete('U').to_i - 1, reference_day: '01-01')
  end

  private

  def association(team)
    go = team.league&.game_operation
    go.state_association if go && !go.national?
  end
end
