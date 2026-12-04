# frozen_string_literal: true

# Scorer-Rangliste ueber Liga- und Saisongrenzen sowie die Spielersuche darauf
# (feedback#81). Beide Endpunkte (PlayerRankingController) liegen hinter dem
# Zusatzpaket `detailed_stats` und sind fuer die eigene Statistik-App gedacht.
#
# Datenquelle ist dieselbe wie bei der Scorerliste einer Liga
# (Game#evaluate_scorer, also der Spielbericht-Schnappschuss), damit die Zahlen
# mit `leagues/:id/scorer` und `players/:id/stats` uebereinstimmen.
#
# Was gecacht wird und was nicht:
#
# Gecacht werden nur die Rohzeilen je Saison (eine je Spieler und Liga). Eine
# abgeschlossene Saison aendert sich nicht mehr, ihre Zeilen halten eine Woche;
# die laufende Saison eine Viertelstunde. Der Kaltaufbau einer Saison liest
# jedes beendete Spiel dieser Saison und ist entsprechend teuer.
#
# NICHT im Cache stehen die beiden Schalter, die sofort wirken muessen:
# - `League#enable_scorer` (U13 und juenger ohne Scorer). Ligen ohne Scorerliste
#   werden bei jedem Abruf frisch herausgefiltert, wie in LeaguesController#scorer.
# - der ausgeblendete Nachname (PublicPlayerNames). Maskiert wird bei der
#   Ausgabe und VOR der Suche, damit ein ausgeblendeter Nachname nicht
#   auffindbar ist.
class ScorerRanking
  CLOSED_SEASON_TTL = 1.week
  CURRENT_SEASON_TTL = 15.minutes

  # Wie PlayersController#stats_by_season: Matchstrafen zaehlen 25 Minuten.
  # Die Schluessel sind die aus Game#empty_score.
  # rubocop:disable Naming/VariableNumber
  PENALTY_MINUTES = {
    penalty_2: 2, penalty_2and2: 4, penalty_5: 5, penalty_10: 10,
    penalty_ms_tech: 25, penalty_ms_full: 25, penalty_ms1: 25, penalty_ms2: 25, penalty_ms3: 25
  }.freeze
  # rubocop:enable Naming/VariableNumber

  # Sortierschluessel, absteigend. Bei Gleichstand im Schluessel teilen sich
  # Eintraege den Platz; danach entscheiden weniger Spiele, dann die ID, damit
  # die Seiten einer Blaetterung stabil bleiben.
  SORTS = {
    'points' => ->(e) { [e[:points], e[:goals]] },
    'goals' => ->(e) { [e[:goals], e[:points]] },
    'assists' => ->(e) { [e[:assists], e[:points]] }
  }.freeze

  attr_reader :season_id

  def initialize(season_id: nil, game_operation_id: nil, female: nil, field_size: nil)
    @season_id = season_id.presence&.to_s
    @game_operation_id = game_operation_id.presence&.to_i
    @female = female
    @field_size = field_size.presence&.to_s&.upcase
  end

  # Rohzeilen einer Saison: je Spieler und Liga ein Hash mit Zahlen und dem
  # Namen aus dem Spielbericht (ungemaskt).
  def self.season_rows(season_id)
    season_id = season_id.to_s
    ttl = season_id == Setting.current_season_id.to_s ? CURRENT_SEASON_TTL : CLOSED_SEASON_TTL

    Rails.cache.fetch("scorer_ranking/rows/v1/#{season_id}", expires_in: ttl) do
      build_season_rows(season_id)
    end
  end

  def self.build_season_rows(season_id)
    rows = {}

    # leagues.season_id ist varchar: als Zeichenkette vergleichen, nie per Range.
    Game.joins(game_day: :league)
        .where(leagues: { season_id: season_id.to_s }, ended: true)
        .includes(:home_team, :guest_team, game_day: :league)
        .find_each(batch_size: 500) do |game|
      next if game.result.nil?

      league_id = game.game_day.league_id
      game.evaluate_scorer.each do |player_id, score|
        next if player_id.blank?

        add_score(rows, league_id, player_id.to_i, score)
      end
    end

    fill_missing_names(rows.values)
  end

  def self.add_score(rows, league_id, player_id, score)
    row = rows[[player_id, league_id]] ||= {
      player_id:, league_id:, team_id: score[:team_id], team_name: score[:team_name],
      first_name: nil, last_name: nil, games: 0, goals: 0, assists: 0, penalty_minutes: 0
    }

    row[:games] += 1
    row[:goals] += score[:goals]
    row[:assists] += score[:assists]
    row[:penalty_minutes] += PENALTY_MINUTES.sum { |key, minutes| score[key].to_i * minutes }
    row[:first_name] = score[:first_name] if score[:first_name].present?
    row[:last_name] = score[:last_name] if score[:last_name].present?
  end

  # Wie League#scorer: Nur wenn der Schnappschuss keinen Namen traegt (sehr
  # alte Importe), kommt er aus dem Spielerprofil.
  def self.fill_missing_names(rows)
    missing = rows.select { |row| row[:first_name].blank? && row[:last_name].blank? }
    return rows if missing.empty?

    profiles = Player.where(id: missing.map { |row| row[:player_id] }.uniq)
                     .pluck(:id, :first_name, :last_name)
                     .to_h { |id, first, last| [id, [first, last]] }
    missing.each do |row|
      row[:first_name], row[:last_name] = profiles.fetch(row[:player_id], [nil, nil])
    end
    rows
  end

  # Rangliste: ein Eintrag je Spieler, summiert ueber alle Ligen im Filter.
  def ranking(sort: 'points')
    sorter = SORTS.fetch(sort.to_s, SORTS['points'])
    entries = aggregated.values
    entries.sort_by! { |e| [sorter.call(e).map(&:-@), e[:games], e[:player_id]] }

    previous = nil
    entries.each_with_index do |entry, index|
      key = sorter.call(entry)
      entry[:position] = previous && previous[:key] == key ? previous[:position] : index + 1
      previous = { key:, position: entry[:position] }
    end
  end

  # Spielersuche ueber den ausgegebenen (gemaskten) Namen. Jedes Wort der
  # Anfrage muss im Namen vorkommen, Gross- und Kleinschreibung und Akzente
  # egal. Die zuletzt aktiven Spieler zuerst.
  def search(query, limit:)
    words = normalize(query).split
    return [] if words.empty?

    aggregated.values
              .select { |entry| words.all? { |word| entry[:search_name].include?(word) } }
              .sort_by { |entry| [-entry[:last_season_id], -entry[:points], entry[:player_id]] }
              .first(limit)
  end

  private

  def aggregated
    @aggregated ||= build_aggregate
  end

  def build_aggregate
    leagues = filtered_leagues.index_by(&:id)
    hidden = PublicPlayerNames.hidden_ids
    result = {}

    season_ids(leagues.values).each do |sid|
      self.class.season_rows(sid).each do |row|
        league = leagues[row[:league_id]]
        next unless league

        merge_row(result, row, league, hidden)
      end
    end

    result.each_value { |entry| entry[:points] = entry[:goals] + entry[:assists] }
  end

  def merge_row(result, row, league, hidden)
    season = league.season_id.to_i
    entry = result[row[:player_id]] ||= new_entry(row, hidden)

    %i[games goals assists penalty_minutes].each { |key| entry[key] += row[key] }
    entry[:leagues] << {
      season_id: season, league_id: league.id, league_name: league.name,
      team_id: row[:team_id], team_name: row[:team_name], games: row[:games]
    }
    return unless season >= entry[:last_season_id]

    entry[:last_season_id] = season
    # Der Name aus der juengsten Saison, damit eine Namensaenderung (Heirat)
    # in der Suche gefunden wird. Maskiert, bevor er durchsucht wird.
    first, last = PublicPlayerNames.mask_names(row[:player_id], row[:first_name], row[:last_name], hidden)
    entry[:first_name] = first
    entry[:last_name] = last
    entry[:search_name] = normalize("#{first} #{last}")
  end

  def new_entry(row, hidden)
    first, last = PublicPlayerNames.mask_names(row[:player_id], row[:first_name], row[:last_name], hidden)
    {
      player_id: row[:player_id], first_name: first, last_name: last,
      search_name: normalize("#{first} #{last}"), last_season_id: -1,
      games: 0, goals: 0, assists: 0, penalty_minutes: 0, leagues: []
    }
  end

  def filtered_leagues
    scope = League.unscope(:order).where(enable_scorer: true)
    scope = scope.where(season_id: @season_id) if @season_id
    scope = scope.where(game_operation_id: @game_operation_id) if @game_operation_id
    scope = scope.where(female: @female) unless @female.nil?
    leagues = scope.to_a
    return leagues unless @field_size

    leagues.select { |league| league.effective_field_size.to_s.upcase == @field_size }
  end

  def season_ids(leagues)
    leagues.map { |league| league.season_id.to_s }.reject(&:blank?).uniq
  end

  def normalize(text)
    I18n.transliterate(text.to_s).downcase.squish
  end
end
