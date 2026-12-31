# Kontingent nach § 6.6 / § 6.7 LZO als Warnung (api#891 Abschnitt 10) nach
# einer Erteilung oder Zuordnung. Regeln und Zählung aus GfQuota (#1063):
# je Spielbetrieb, FD-Ligen nach den Einstellungen (Vorgabe LZO FD), LV-Ligen
# nach der Verbandsmaske (leer = keine Prüfung).
#
# Die Erteilung bleibt möglich; die Maske zeigt die Warnung.
class GfQuotaWarning
  def initialize(pair)
    @pair = pair
  end

  def messages
    return [] unless @pair&.active? && !@pair.not_counted

    teams = Team.includes(:league).where(id: [@pair.erst_team_id, @pair.zweit_team_id]).filter_map(&:main_round_team)
    teams.uniq(&:id).flat_map { |team| GfQuota.new(team, season_id: @pair.season_id).warnings }
  end
end
