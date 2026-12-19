# Lesende Helfer zur Erst-/Zweitlizenz (api#891): Wettbewerb einer Lizenz,
# Basis-Status, Ligalizenzen eines Wettbewerbs, aktives Paar, Tauschzähler.
# Abgleich und Schreibwege: PlayerGfRoles, GfRoleAssignment.
module PlayerGfLookup
  extend ActiveSupport::Concern

  class_methods do
    # Rolle einer Lizenz, bei einer Kopie die der Quelllizenz.
    def gf_role_of(license, licenses)
      source_id = license.is_a?(Hash) && license[License::COPIED_FROM_KEY]
      return license['gf_role'] if source_id.blank?

      source = Array(licenses).find { |l| license_entry_id(l) == source_id.to_s }
      source ? source['gf_role'] : nil
    end
  end

  # --- Lesen ----------------------------------------------------------------

  def gf_copy?(license)
    license[License::COPIED_FROM_KEY].present?
  end

  # Ausnahme, die der Admin bewusst zulässt (dritte GF-Lizenz, geduldeter Fall
  # § 6.3.c). Gilt bis einschließlich `until_season_id`, ohne Angabe für immer.
  def gf_exception?(license)
    exc = license['gf_exception']
    return false unless exc.is_a?(Hash)
    return true if exc['until_season_id'].blank?

    license['season_id'].to_i <= exc['until_season_id'].to_i
  end

  def gf_teams
    ids = Array(licenses).filter_map { |l| l.is_a?(Hash) && l['team_id'].presence&.to_i }.uniq.sort
    return @gf_teams if @gf_teams_ids == ids

    @gf_teams_ids = ids
    @gf_teams = Team.includes(:league).where(id: ids).index_by(&:id)
  end

  def gf_team_of(license)
    gf_teams[license['team_id'].to_i]
  end

  def gf_league_of(license)
    gf_team_of(license)&.league
  end

  # Wettbewerb einer Lizenz als [season_id, female] oder nil, wenn sie nicht zum
  # Ligenwettbewerb GF-Erwachsene gehört.
  def gf_competition_key(license)
    return nil if license['season_id'].blank?

    league = gf_league_of(license)
    return nil unless league&.gf_league_competition?

    [license['season_id'].to_i, league.female ? true : false]
  end

  def gf_base_status(license)
    LicenseEffectiveStatus.base_status_id(license)
  end

  # Erteilte Ligalizenzen eines Wettbewerbs, die für Rolle und Paar zählen: ohne
  # Kopien und ohne Lizenzen mit Ausnahme.
  def gf_league_licenses(season_id, female, statuses: [License::APPROVED])
    Array(licenses).select do |l|
      next false unless l.is_a?(Hash)
      next false if gf_copy?(l) || gf_exception?(l)
      next false unless gf_competition_key(l) == [season_id.to_i, female ? true : false]

      statuses.include?(gf_base_status(l))
    end
  end

  def gf_active_pair(season_id, female)
    return nil if new_record?

    GfLicensePair.active_for(id, season_id, female)
  end

  def gf_swap_count(season_id, female)
    return 0 if new_record?

    GfLicensePair.swap_count(id, season_id, female)
  end

  # Rolle einer Lizenz, bei einer Kopie die der Quelllizenz.
  def gf_role_for(license)
    self.class.gf_role_of(license, licenses)
  end
end
