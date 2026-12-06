# frozen_string_literal: true

# Scorer-Rangliste ueber Liga- und Saisongrenzen sowie die Spielersuche darauf
# (feedback#81). Beide Endpunkte (PlayerRankingController) liegen hinter dem
# Zusatzpaket `detailed_stats` und sind fuer die eigene Statistik-App gedacht.
#
# Datenquelle ist dieselbe wie bei der Scorerliste einer Liga
# (Game#evaluate_scorer, also der Spielbericht-Schnappschuss). Gezaehlt werden
# wie dort nur beendete Spiele mit Ergebnis; `players/:id/stats` zaehlt auch
# beendete Altspiele ohne Ereignisse als Spiel mit, die Spielzahl kann dort
# also hoeher sein.
#
# Zwei Cache-Ebenen:
#
# 1. Rohzeilen je Saison (eine je Spieler und Liga, Namen UNGEMASKT). Eine
#    abgeschlossene Saison aendert sich nicht mehr, ihre Zeilen halten eine
#    Woche; die laufende Saison eine Viertelstunde. Die laufende Saison steht
#    im Schluessel, damit nach dem Saisonwechsel nichts mit der langen
#    Lebensdauer der Vorsaison weiterlebt. Der Kaltaufbau einer Saison liest
#    jedes beendete Spiel dieser Saison und ist teuer; `rake
#    scorer_ranking:warm` baut alle Saisons vorab.
# 2. Die Summe je Spieler fuer einen Filter, eine Viertelstunde. Im Schluessel
#    steht die Liste der Ligen MIT Scorerliste, frisch abgefragt: Wird
#    `enable_scorer` umgeschaltet, ist es ein anderer Schluessel.
#
# NICHT im Cache steht der ausgeblendete Nachname (PublicPlayerNames): Beide
# Ebenen halten den ungemaskten Namen, maskiert wird bei jedem Abruf, VOR der
# Suche. Ausblenden und Wiedereinblenden wirken damit sofort.
class ScorerRanking
  CLOSED_SEASON_TTL = 1.week
  CURRENT_SEASON_TTL = 15.minutes
  AGGREGATE_TTL = 15.minutes
  # Damit die Saisons eines Kaltaufbaus nicht alle im selben Augenblick
  # ablaufen und der naechste Abruf die ganze Geschichte auf einmal neu rechnet.
  CLOSED_SEASON_JITTER = 1.day
  # Laeuft ein Eintrag ab, rechnet der erste Abruf neu und die folgenden
  # bekommen so lange noch den alten, statt dieselbe Rechnung parallel zu starten.
  RACE_CONDITION_TTL = 2.minutes

  # Wie PlayersController#stats_by_season: Matchstrafen zaehlen 25 Minuten.
  # Die Schluessel sind die aus Game#empty_score.
  # rubocop:disable Naming/VariableNumber
  PENALTY_MINUTES = {
    penalty_2: 2, penalty_2and2: 4, penalty_5: 5, penalty_10: 10,
    penalty_ms_tech: 25, penalty_ms_full: 25, penalty_ms1: 25, penalty_ms2: 25, penalty_ms3: 25
  }.freeze
  # rubocop:enable Naming/VariableNumber

  # Sortierschluessel, absteigend. Bei Gleichstand im Schluessel teilen sich
  # Eintraege den Platz. Innerhalb eines Platzes wie in League#scorer mehr
  # Spiele zuerst, dann die ID, damit die Seiten einer Blaetterung stabil
  # bleiben.
  SORTS = {
    'points' => ->(e) { [e[:points], e[:goals]] },
    'goals' => ->(e) { [e[:goals], e[:points]] },
    'assists' => ->(e) { [e[:assists], e[:points]] }
  }.freeze

  FIELD_SIZES = %w[GF KF].freeze

  attr_reader :season_id

  def initialize(season_id: nil, game_operation_id: nil, female: nil, field_size: nil)
    @season_id = season_id.presence&.to_s
    @game_operation_id = game_operation_id.presence&.to_i
    @female = female
    @field_size = field_size.presence&.to_s&.upcase
  end

  # ── Ebene 1: Rohzeilen je Saison ────────────────────────────────────────

  def self.season_rows(season_id)
    season_id = season_id.to_s
    current = Setting.current_season_id.to_s
    ttl = if season_id == current
            CURRENT_SEASON_TTL
          else
            CLOSED_SEASON_TTL + rand(CLOSED_SEASON_JITTER.to_i).seconds
          end

    Rails.cache.fetch("scorer_ranking/rows/v2/#{current}/#{season_id}",
                      expires_in: ttl, race_condition_ttl: RACE_CONDITION_TTL) do
      build_season_rows(season_id)
    end
  end

  def self.build_season_rows(season_id)
    rows = {}

    # Ungemaskt aufbauen: Game#evaluate_scorer maskiert die Namen ueber
    # PublicPlayerNames.hidden_ids, und der Satz haelt sich in Current. Mit
    # einem leeren Satz kommen die Namen so in den Cache, wie sie im
    # Spielbericht stehen; maskiert wird erst bei der Ausgabe.
    Current.set(public_last_name_hidden_ids: Set.new) do
      # leagues.season_id ist varchar: als Zeichenkette vergleichen, nie per Range.
      Game.joins(game_day: :league)
          .where(leagues: { season_id: season_id.to_s }, ended: true)
          .includes(:home_team, :guest_team, game_day: :league)
          .find_each(batch_size: 500) do |game|
        add_game(rows, game)
      end
    end

    fill_missing_names(rows.values)
  end

  # Ein Spiel mit kaputten Daten darf nicht jede Rangliste der Saison mit
  # einem 500 beenden (und mit ihr jeden Kaltaufbau, der dann nie im Cache
  # landet). Es wird gemeldet und uebersprungen.
  def self.add_game(rows, game)
    return if game.result.nil?

    league_id = game.game_day.league_id
    game.evaluate_scorer.each do |player_id, score|
      # Spieler-IDs im JSONB sind nicht typgarantiert; etwas Nichtnumerisches
      # landete mit `to_i` sonst bei Spieler 0.
      next unless player_id.to_s.match?(/\A\d+\z/)

      add_score(rows, league_id, player_id.to_i, score)
    end
  rescue StandardError => e
    Rails.logger.error("ScorerRanking: Spiel #{game.id} uebersprungen: #{e.class}: #{e.message}")
    Sentry.capture_exception(e, extra: { game_id: game.id }) if defined?(Sentry)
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

  # Fuer `rake scorer_ranking:warm`: alle Saisons mit Ligen einmal aufbauen.
  def self.warm!
    League.unscope(:order).distinct.pluck(:season_id).compact_blank.each { |sid| season_rows(sid) }
  end

  # ── Ebene 2 und Ausgabe ─────────────────────────────────────────────────

  # Rangliste: ein Eintrag je Spieler, summiert ueber alle Ligen im Filter.
  def ranking(sort: 'points')
    sorter = SORTS.fetch(sort.to_s, SORTS['points'])
    entries = masked_entries
    entries.sort_by! { |e| [sorter.call(e).map(&:-@), -e[:games], e[:player_id]] }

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
    words = self.class.normalize(query).split
    return [] if words.empty?

    masked_entries
      .select { |entry| words.all? { |word| entry[:search_name].include?(word) } }
      .sort_by { |entry| [-entry[:last_season_id], -entry[:points], entry[:player_id]] }
      .first(limit)
  end

  def self.normalize(text)
    I18n.transliterate(text.to_s).downcase.squish
  end

  private

  # Die gecachten Summen mit dem Namen, wie er heute ausgegeben werden darf.
  def masked_entries
    hidden = PublicPlayerNames.hidden_ids

    aggregate.map do |entry|
      first, last = PublicPlayerNames.mask_names(entry[:player_id], entry[:raw_first_name],
                                                 entry[:raw_last_name], hidden)
      search_name = last.blank? ? entry[:norm_first] : "#{entry[:norm_first]} #{entry[:norm_last]}".strip
      entry.except(:raw_first_name, :raw_last_name, :norm_first, :norm_last)
           .merge(first_name: first, last_name: last, search_name:)
    end
  end

  def aggregate
    leagues = filtered_leagues
    key = Digest::SHA256.hexdigest(leagues.map(&:id).sort.join(','))

    Rails.cache.fetch("scorer_ranking/aggregate/v2/#{Setting.current_season_id}/#{key}",
                      expires_in: AGGREGATE_TTL, race_condition_ttl: RACE_CONDITION_TTL) do
      build_aggregate(leagues.index_by(&:id))
    end
  end

  def build_aggregate(leagues)
    result = {}

    leagues.values.map { |league| league.season_id.to_s }.compact_blank.uniq.each do |sid|
      self.class.season_rows(sid).each do |row|
        league = leagues[row[:league_id]]
        merge_row(result, row, league) if league
      end
    end

    result.each_value do |entry|
      entry[:points] = entry[:goals] + entry[:assists]
      entry[:norm_first] = self.class.normalize(entry[:raw_first_name])
      entry[:norm_last] = self.class.normalize(entry[:raw_last_name])
    end
    result.values
  end

  def merge_row(result, row, league)
    season = league.season_id.to_i
    entry = result[row[:player_id]] ||= {
      player_id: row[:player_id], raw_first_name: nil, raw_last_name: nil, last_season_id: -1,
      games: 0, goals: 0, assists: 0, penalty_minutes: 0, leagues: []
    }

    %i[games goals assists penalty_minutes].each { |key| entry[key] += row[key] }
    entry[:leagues] << {
      season_id: season, league_id: league.id, league_name: league.name,
      team_id: row[:team_id], team_name: row[:team_name], games: row[:games]
    }
    return unless season >= entry[:last_season_id]

    # Der Name aus der juengsten Saison, damit eine Namensaenderung (Heirat)
    # in der Suche gefunden wird.
    entry[:last_season_id] = season
    entry[:raw_first_name] = row[:first_name]
    entry[:raw_last_name] = row[:last_name]
  end

  def filtered_leagues
    scope = League.unscope(:order).where(enable_scorer: true)
    scope = scope.where(season_id: @season_id) if @season_id
    scope = scope.where(game_operation_id: @game_operation_id) if @game_operation_id
    # `female` ist nullbar (Vorgabe false). Eine Liga ohne Angabe gilt wie im
    # uebrigen Bestand als Herren- bzw. offene Liga.
    scope = scope.where(female: @female ? true : [false, nil]) unless @female.nil?
    leagues = scope.to_a
    return leagues unless @field_size

    # effective_field_size: Playoff-Ligen ohne eigene Angabe erben sie von der
    # Hauptrunde. Mit eigener Angabe ohne weitere Abfrage.
    leagues.select { |league| league.effective_field_size.to_s.upcase == @field_size }
  end
end
