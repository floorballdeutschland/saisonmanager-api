# frozen_string_literal: true

# Kennzeichnet alte Lizenzen in Fortführungen als Kopien (api#891 Abschnitt 7,
# mehrstufig seit #1079). Grundlage für `licenses:mark_copies` und die
# Leseprüfung `leagues:check_continuation_chains`.
#
# Bis #891 beantragte ein Verein für die Fortführung (Playoff, Platzierung …)
# eine eigene Lizenz, obwohl es dieselbe Lizenz ist wie in der Hauptrunde. Seit
# #891 ist sie eine Kopie (`copied_from_license_id`): keine eigene Rolle, keine
# Gebühr, folgt dem Status der Quelle.
#
# Gekennzeichnet wird eine Lizenz L an Team T, wenn
#   - T eine Fortführung ist (Team#preround_chain hat mehr als eine Stufe),
#   - die Person in derselben Saison an einer früheren Stufe der Kette eine
#     erteilte Lizenz hat, die selbst keine Kopie ist, und
#   - L noch keine Kopie ist.
# Quelle ist die erteilte Lizenz an der Stufe, die der Hauptrunde am nächsten
# liegt: das Original. Liegt die erste erteilte Lizenz in einer Zwischenrunde,
# ist sie die Quelle (#1079, Lücke 1).
#
# Zwei Mannschaften eines Vereins in derselben Fortführung, die die Heuristik
# auf dasselbe Vorrundenteam abbildet, bleiben außen vor und werden gemeldet:
# Welche die Fortsetzung ist, kann nur die SBK festlegen (Review 30.12.2026).
class LicenseCopyMarker
  attr_reader :season, :chains, :ambiguous

  def initialize(season)
    @season = season.to_s
    teams = Team.joins(:league).where(leagues: { season_id: @season }).includes(:league, :preround_team).to_a
    steps = teams.to_h { |t| [t.id, t.preround_chain_steps] }.select { |_, s| s.size > 1 }
    @ambiguous = ambiguous_teams(steps)
    # Je Fortführungsteam die früheren Stufen, die Hauptrunde zuerst.
    @chains = steps.except(*@ambiguous.map(&:id)).transform_values { |s| s.drop(1).map { |t, _| t.id }.reverse }
  end

  def continuation_team_count
    @chains.size
  end

  # Kennzeichnet in `licenses` (wird verändert) und gibt [[Lizenz, Quelle], …]
  # zurück. `skipped` sammelt Lizenzen, deren Kette Lizenzen der Person hat,
  # aber keine erteilte.
  def mark(licenses, skipped = nil)
    found = []
    licenses.each do |l|
      next unless own_season_license?(l)

      stages = @chains[l['team_id'].to_i]
      next unless stages

      source = nil
      stages.each do |stage_id|
        source = approved_own_license(licenses, stage_id)
        break if source
      end
      unless source
        skipped&.<<(l) if licenses.any? { |s| season_license?(s) && stages.include?(s['team_id'].to_i) }
        next
      end

      l[License::COPIED_FROM_KEY] = Player.license_entry_id(source).to_s
      found << [l, source]
    end
    found
  end

  private

  def season_license?(license)
    license.is_a?(Hash) && license['season_id'].to_s == @season
  end

  def own_season_license?(license)
    season_license?(license) && license[License::COPIED_FROM_KEY].blank?
  end

  # Die jüngste erteilte eigene Lizenz an dieser Stufe. Einer abgelehnten oder
  # beantragten folgte die Kopie beim nächsten Speichern in deren Status
  # (PlayerLicenseCopies); ohne erteilte Quelle bleibt die Lizenz eigene.
  def approved_own_license(licenses, team_id)
    licenses.reverse.find do |s|
      own_season_license?(s) && s['team_id'].to_i == team_id && Player.license_entry_id(s) &&
        LicenseEffectiveStatus.base_status_id(s) == License::APPROVED
    end
  end

  def ambiguous_teams(steps)
    heuristic = steps.values.select { |s| s[1][1] == :heuristic }
    heuristic.group_by { |s| [s[0][0].league_id, s[1][0].id, s[0][0].club_id] }
             .values.select { |group| group.size > 1 }.flatten(1).map { |s| s[0][0] }
  end
end
