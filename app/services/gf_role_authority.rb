# Zuständigkeit für Tausch und Korrektur der Erst-/Zweitlizenz (api#891
# Abschnitt 8):
#
#   - Spielbetrieb der Liga mit der höheren Ligaklasse (bei Fortführungen die
#     Hauptrunde, je Team aufgelöst),
#   - gleiche Ligaklasse in zwei Spielbetrieben: FD (`national`),
#   - gleicher Spielbetrieb: dieser.
#
# Admin ist immer zuständig. Die Erstzuordnung beim Erteilen nimmt die
# erteilende SBK vor; innerhalb der Korrekturfrist (#1061) darf zusätzlich die
# SBK der Erstzuordnung korrigieren.
class GfRoleAuthority
  Result = Struct.new(:game_operation, :reason, keyword_init: true) do
    def game_operation_id
      game_operation&.id
    end

    def label
      game_operation&.short_name.presence || game_operation&.name
    end
  end

  REASONS = {
    higher_class: 'höhere Ligaklasse',
    same_class_different_operations: 'gleiche Ligaklasse in verschiedenen Spielbetrieben',
    same_operation: 'gleicher Spielbetrieb'
  }.freeze

  def self.for_teams(team_a, team_b)
    league_a = team_a&.main_round_league
    league_b = team_b&.main_round_league
    return nil unless league_a && league_b

    go_a = league_a.game_operation
    go_b = league_b.game_operation
    return Result.new(game_operation: go_a, reason: :same_operation) if go_a&.id == go_b&.id

    rank_a = League.class_rank(league_a.league_class_id)
    rank_b = League.class_rank(league_b.league_class_id)
    if rank_a == rank_b
      return Result.new(game_operation: GameOperation.find_by(national: true) || go_a,
                        reason: :same_class_different_operations)
    end

    Result.new(game_operation: rank_a < rank_b ? go_a : go_b, reason: :higher_class)
  end

  def self.for_pair(pair)
    for_teams(Team.find_by(id: pair.erst_team_id), Team.find_by(id: pair.zweit_team_id))
  end

  # Darf der Nutzer als zuständige SBK handeln?
  def self.permitted?(ph, result)
    return true if ph[:admin].present?
    return false if result.nil? || ph[:sbk].blank?

    sbk = Array(ph[:sbk]).flatten.map(&:to_i)
    sbk.include?(0) || sbk.include?(result.game_operation_id.to_i)
  end
end
