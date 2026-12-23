# Ligenwettbewerb GF-Erwachsene (api#891): Nur hier gibt es die Erst-/
# Zweitlizenz-Rolle. Ein Wettbewerb ist die Kombination aus Altersklasse,
# Spielform und Geschlecht; Ü-Ligen sind wie U-Ligen eigene Wettbewerbe
# (Festlegung 19.12.2026).
#
# Außerdem die Pflichtfelder einer Liga im Ligenwettbewerb und ihre Übernahme
# aus der Vorrunde (Abschnitt 2 und 8).
module LeagueGfCompetition
  extend ActiveSupport::Concern

  # Die beiden Altersklassen des Erwachsenenbereichs. „Ü30“ und eine leere
  # Altersklasse gehören bewusst nicht dazu (anders als `gf_adult?`).
  ADULT_AGE_GROUPS = %w[Herren Damen].freeze

  # Fortführungen, die nicht zum Ligenwettbewerb zählen: Die DM nimmt Teams aus
  # vielen Ligen auf, die Trophy ist ein Auswahlwettbewerb (#1065, Festlegung
  # 19.12.2026).
  NON_LEAGUE_CONTINUATIONS = %w[dm trophy].freeze

  # Felder, deren Änderung die Rollen der Lizenzen dieser Liga betrifft.
  GF_COMPETITION_FIELDS = %w[age_group field_size female league_modus continuation_type
                             league_ids_preround league_id_preround].freeze

  included do
    before_validation :inherit_competition_fields_from_preround
    validate :competition_fields_present
    after_update_commit :reconcile_gf_roles_after_competition_change
  end

  # Großfeld der Erwachsenen (Herren, Damen) nach den geerbten Werten.
  def gf_adult_competition?
    effective_field_size == 'GF' && ADULT_AGE_GROUPS.include?(effective_age_group.to_s)
  end

  # Gehört die Liga zum Ligenwettbewerb GF-Erwachsene?
  #
  #   - Hauptrunde im Modus Liga (auch Playoff ohne eigene Art),
  #   - Fortführungen außer DM und Trophy, auch im Modus `champ`: Sie gehören
  #     über ihre Hauptrunde zum Ligenwettbewerb,
  #   - nicht: Pokal, DM, Trophy, Jugend, Ü-Ligen.
  def gf_league_competition?
    return false unless gf_adult_competition?
    return false if NON_LEAGUE_CONTINUATIONS.include?(continuation_type.to_s)
    return true if continuation_type.present?

    %w[league playoff].include?(league_type.to_s)
  end

  # Liga im Sinne der SPO: Staffeln derselben Liga tragen dieselbe Kennung,
  # ohne Kennung ist der Datensatz eine eigene Liga (api#891 Abschnitt 6).
  def division_identity
    # Staffeln einer Liga liegen immer im selben Spielbetrieb: Dieselbe Kennung
    # in zwei Spielbetrieben (z. B. „vl-herren-gf“ in zwei LV) sind zwei Ligen.
    division_key.present? ? "key:#{season_id}:#{game_operation_id}:#{division_key.strip.downcase}" : "league:#{id}"
  end

  # Reine Pokalliga im GF-Erwachsenenbereich (FD-Pokal Herren/Damen).
  def gf_cup_competition?
    gf_adult_competition? && league_type.to_s == 'cup'
  end

  # Zählt eine Lizenz einer Mannschaft mit dieser Hauptliga für die Grenze von
  # zwei GF-Erwachsenenlizenzen (§ 6.2/6.3)? Ligenwettbewerb und reine
  # Pokal-Mannschaften; DM und Trophy nicht.
  def gf_counting_competition?
    gf_league_competition? || gf_cup_competition?
  end

  private

  # Ändert sich, was den Wettbewerb ausmacht, werden die Rollen der betroffenen
  # Lizenzen neu abgeglichen (api#891 Abschnitt 2), ohne Mails.
  def reconcile_gf_roles_after_competition_change
    return if legacy_league
    return unless saved_changes.keys.intersect?(GF_COMPETITION_FIELDS)

    GfRoleReconciliation.reconcile_team_ids!(Team.where(league_id: id).pluck(:id), reason: "league #{id}")
  end

  # Fortführungen übernehmen Feldgröße, Altersklasse, Ligaklasse und `female` aus
  # ihrer (ersten) Vorrunde, wenn sie fehlen (api#891 Abschnitt 2 und 8).
  # `female` hat keinen leeren Wert; übernommen wird es beim Anlegen und wenn
  # sich die Vorrunden ändern.
  def inherit_competition_fields_from_preround
    return if legacy_league
    return if preround_league_ids.empty?

    source = preround_leagues.first
    return unless source

    self.field_size = source.effective_field_size if field_size.blank?
    self.age_group = source.effective_age_group if age_group.blank?
    self.league_class_id = source.league_class_id if league_class_id.blank? && source.league_class_id.present?
    self.female = source.female if new_record? || will_save_change_to_league_ids_preround?
  end

  # Feldgröße und Altersklasse sind Pflicht, im Modus Liga auch die Ligaklasse
  # (api#891). Geprüft nur beim Anlegen und beim Ändern dieser Felder, und nur
  # für Ligen mit Modus: Altligen (`legacy_league`, rund 1.600 ohne Modus)
  # bleiben speicherbar, ebenso Kopien alter Ligen ohne Modus.
  def competition_fields_present
    return if legacy_league
    return if league_modus.blank?
    return unless new_record? || will_save_change_to_field_size? || will_save_change_to_age_group? ||
                  will_save_change_to_league_modus? || will_save_change_to_league_class_id?

    errors.add(:field_size, 'muss angegeben werden') if field_size.blank?
    errors.add(:age_group, 'muss angegeben werden') if age_group.blank?
    return unless league_modus == 'league' && continuation_type.blank? && league_class_id.blank?

    errors.add(:league_class_id, 'muss im Modus Liga angegeben werden')
  end
end
