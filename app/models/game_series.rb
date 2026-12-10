# Eine Playoff-Serie (Best-of-n), beim Lesen aus den Spielen abgeleitet (#1010).
#
# In Playoff-Serien werden alle möglichen Spiele vorab angesetzt, damit die
# Termine früh feststehen. Ist eine Serie entschieden, stehen die übrigen
# Spiele trotzdem weiter im Spielplan, im Kalender und in den Listen kommender
# Spiele. Diese Klasse erkennt solche Spiele, ohne sie zu ändern: Wird ein
# Ergebnis korrigiert, stimmt die Anzeige sofort wieder, und Tabellen,
# Statistiken und Lizenzen bleiben unberührt.
#
# Was eine Serie ist:
# - Spiele einer Liga im Modus `playoff` mit gleichem `series_title` und
#   gleicher `series_number` zwischen denselben zwei Teams (Heim/Gast egal).
#   Ohne `series_title` gibt es keine Serie. Die Altsaisons pflegen den Titel
#   bei Mehrspiel-Serien nicht und bleiben damit, wie sie sind (siehe die
#   Bestandsprüfung in api#1010).
# - Die Länge ist die Zahl der angesetzten Spiele. Nur eine ungerade Zahl ab 3
#   ergibt eine Serie (Best-of-3, -5, -7, ...); entschieden ist sie mit
#   `n / 2 + 1` Siegen.
#
# Es zählen nur beendete Spiele mit Sieger. Ein laufendes Spiel darf den Stand
# nicht bewegen: Für Abrufende ohne Echtzeit-Freigabe blendet
# ApplicationController#delay_live_scores dessen Ergebnis aus, und ein
# Serienstand, der es mitzählte, verriete es durch die Hintertür. Ein Spiel
# ohne Sieger (Datenfehler, beidseitige Wertung) zählt ebenfalls nicht.
class GameSeries
  # Die Angaben je Spiel einer Serie, nach Spiel-ID.
  #
  # `complete: true` sagt zu, dass `games` alle Spiele der betroffenen Serien
  # enthält (ganzer Spielplan einer Liga, alle Spiele eines Teams). Sonst, etwa
  # bei einem einzelnen Spieltag oder einem einzelnen Spiel, werden die übrigen
  # Serienspiele nachgeladen.
  def self.attributes_by_game_id(games, complete: false)
    candidates = Array(games).select { |game| key_for(game) }
    return {} if candidates.empty?

    league_ids = playoff_league_ids(candidates.map { |game| game.game_day&.league_id }.compact.uniq)
    return {} if league_ids.empty?

    candidates = candidates.select { |game| league_ids.include?(game.game_day.league_id) }
    pool = complete ? candidates : sibling_games(league_ids)

    from_games(pool).each_with_object({}) do |series, out|
      series.games.each { |game| out[game.id] = series.attributes_for(game) }
    end
  end

  # Die Spiele aus `games`, die entfallen, weil ihre Serie entschieden ist.
  def self.obsolete_game_ids(games, complete: false)
    attributes_by_game_id(games, complete:).select { |_, attrs| attrs[:series_game_obsolete] }.keys.to_set
  end

  # Ob ein einzelnes Spiel entfällt. Für Listen mit vielen Spielen besser
  # einmal `obsolete_game_ids` über alle aufrufen.
  def self.obsolete_game?(game)
    obsolete_game_ids([game]).include?(game.id)
  end

  # Gruppiert bereits geladene Spiele zu Serien. Die Spiele müssen ihren
  # Spieltag mitbringen; Liga-Modus und Vollständigkeit prüft der Aufrufer.
  def self.from_games(games)
    games.select { |game| key_for(game) }
         .group_by { |game| key_for(game) }
         .filter_map { |_, series_games| new(series_games) if valid_length?(series_games.size) }
  end

  def self.valid_length?(count)
    count >= 3 && count.odd?
  end

  def self.key_for(game)
    title = game.series_title.to_s.squish.downcase.presence
    return unless title && game.home_team_id && game.guest_team_id && game.game_day

    [game.game_day.league_id, title, game.series_number.to_s.squish.downcase,
     [game.home_team_id, game.guest_team_id].sort]
  end

  def self.playoff_league_ids(ids)
    return [] if ids.empty?

    League.unscoped.where(id: ids, league_modus: 'playoff').pluck(:id)
  end

  # Alle Spiele mit Serien-Titel der Ligen. Das sind in einer Playoff-Liga
  # wenige Dutzend, ein eigener Query je Aufruf ist daher unkritisch.
  def self.sibling_games(league_ids)
    Game.joins(:game_day).includes(:game_day)
        .where(game_days: { league_id: league_ids })
        .where.not(series_title: [nil, ''])
        .to_a
  end

  # Sieger eines Spiels für den Serienstand, oder nil, wenn es nicht zählt.
  def self.winner_team_id(game)
    return unless game.ended || game.forfait?

    result = game.result
    return if result.nil? || result[:home_goals] == result[:guest_goals]

    result[:home_goals] > result[:guest_goals] ? game.home_team_id : game.guest_team_id
  end

  attr_reader :games, :team_ids

  def initialize(games)
    @games = games.sort_by { |game| self.class.chronological_key(game) }
    first = @games.first
    # Feste Reihenfolge für Stand und Überschrift: die Teams wie im ersten
    # Spiel der Serie, unabhängig davon, wer später Heimrecht hat.
    @team_ids = [first.home_team_id, first.guest_team_id]
  end

  def self.chronological_key(game)
    time = game.start_time.to_s.strip.match(/\A(\d{1,2})[:.](\d{2})/)
    [game.game_day&.date.to_s, time ? (time[1].to_i * 60) + time[2].to_i : 24 * 60,
     game.game_number.to_i, game.id.to_i]
  end

  def length
    games.size
  end

  def wins_needed
    (length / 2) + 1
  end

  # Siege je Team, in der Reihenfolge von `team_ids`.
  def wins
    @wins ||= games.each_with_object([0, 0]) do |game, counts|
      index = team_ids.index(self.class.winner_team_id(game))
      counts[index] += 1 if index
    end
  end

  def decided?
    wins.max >= wins_needed
  end

  def winner_team_id
    return unless decided?

    team_ids[wins.index(wins.max)]
  end

  # Ein Spiel entfällt, wenn die Serie entschieden ist und es weder begonnen
  # noch gewertet wurde. Ein trotzdem ausgetragenes Spiel bleibt, wie es ist.
  def obsolete?(game)
    decided? && !game.started && !game.ended && !game.forfait?
  end

  def attributes_for(game)
    {
      series_length: length,
      series_game_index: games.index(game) + 1,
      series_team_ids: team_ids,
      series_wins: wins,
      series_decided: decided?,
      series_winner_team_id: winner_team_id,
      series_game_obsolete: obsolete?(game)
    }
  end
end
