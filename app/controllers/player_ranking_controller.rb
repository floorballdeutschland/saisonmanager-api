# frozen_string_literal: true

# Scorer-Rangliste ueber Ligen und Saisons und Spielersuche (feedback#81),
# gerechnet in ScorerRanking.
#
# Nur fuer API-Schluessel mit dem Zusatzpaket `detailed_stats`, und zwar
# ausschliesslich fuer solche: Anders als require_api_feature! laesst dieser
# Controller keine Sitzung durch. Die anonyme Website-Sitzung bekommt jedes
# Zusatzpaket, und ein `POST public_session` kann sich jeder holen; ueber sie
# waere eine Namenssuche ueber den gesamten Spielerbestand frei zugaenglich.
# Gedacht sind die Endpunkte fuer die eigene Statistik-App, die Website nutzt
# sie nicht.
#
# Auch ein angemeldeter Browser bekommt 403, selbst wenn er einen Schluessel
# mitschickt: authenticate_public_request nimmt dann die Anmeldung und liest
# den Schluessel gar nicht erst.
class PlayerRankingController < ApplicationController
  SEARCH_MIN_LENGTH = 3
  SEARCH_LIMIT = 20
  PER_PAGE_DEFAULT = 50
  PER_PAGE_MAX = 200
  PAGE_MAX = 100_000
  BOOLEANS = { 'true' => true, '1' => true, 'false' => false, '0' => false }.freeze

  class InvalidParam < StandardError; end

  skip_before_action :authenticate_user
  before_action :authenticate_public_request
  before_action :require_detailed_stats_key!

  rescue_from InvalidParam do |e|
    render json: { message: e.message }, status: :bad_request
  end

  # GET scorer_ranking
  # Filter: season_id (ohne: alle Saisons, Karrierewerte), game_operation_id,
  # female (true/false), field_size (GF/KF). sort: points|goals|assists.
  def ranking
    filters = ranking_filters
    sort = params[:sort].presence || 'points'
    raise InvalidParam, "sort muss #{ScorerRanking::SORTS.keys.join(', ')} sein." unless ScorerRanking::SORTS.key?(sort)

    per_page = integer_param(:per_page, PER_PAGE_DEFAULT, 1..PER_PAGE_MAX)
    page = integer_param(:page, 1, 1..PAGE_MAX)

    service = ScorerRanking.new(**filters)
    entries = service.ranking(sort:)
    slice = entries.slice((page - 1) * per_page, per_page) || []

    render json: {
      filters: filters.compact,
      sort:,
      page:,
      per_page:,
      total: entries.size,
      entries: slice.map { |entry| ranking_entry(entry, with_teams: filters[:season_id].present?) }
    }
  end

  # GET players/search?q=
  def search
    query = params[:q].to_s.squish
    raise InvalidParam, "Mindestens #{SEARCH_MIN_LENGTH} Zeichen." if query.length < SEARCH_MIN_LENGTH

    hits = ScorerRanking.new.search(query, limit: SEARCH_LIMIT)
    render json: hits.map { |entry| search_entry(entry) }
  end

  private

  def require_detailed_stats_key!
    return if api_key_request? && @authenticated_api_key.feature?(:detailed_stats)

    render json: { success: false, message: 'Diese Daten sind für diesen API-Schlüssel nicht freigeschaltet.' },
           status: :forbidden
  end

  # Ungueltige Filter gibt es als 400 zurueck statt als leere Liste: Ein
  # Tippfehler sah sonst aus wie "niemand hat getroffen".
  def ranking_filters
    {
      season_id: id_param(:season_id),
      game_operation_id: id_param(:game_operation_id),
      female: boolean_param(:female),
      field_size: field_size_param
    }
  end

  def id_param(key)
    value = params[key].presence
    return nil if value.nil?
    raise InvalidParam, "#{key} muss eine Zahl sein." unless value.to_s.match?(/\A\d+\z/)

    value.to_i
  end

  def boolean_param(key)
    value = params[key].presence
    return nil if value.nil?
    raise InvalidParam, "#{key} muss true oder false sein." unless BOOLEANS.key?(value.to_s)

    BOOLEANS[value.to_s]
  end

  def field_size_param
    value = params[:field_size].presence&.to_s&.upcase
    return nil if value.nil?
    raise InvalidParam, "field_size muss #{ScorerRanking::FIELD_SIZES.join(' oder ')} sein." unless ScorerRanking::FIELD_SIZES.include?(value)

    value
  end

  def integer_param(key, default, range)
    value = params[key].presence
    return default if value.nil?
    raise InvalidParam, "#{key} muss eine Zahl sein." unless value.to_s.match?(/\A\d+\z/)

    value.to_i.clamp(range.min, range.max)
  end

  def ranking_entry(entry, with_teams:)
    result = entry.slice(:position, :player_id, :first_name, :last_name, :games, :goals, :assists,
                         :points, :penalty_minutes, :last_season_id)
    # Mit Saisonfilter die Mannschaften und Ligen dieser Saison; ohne Filter
    # waere das die ganze Laufbahn je Eintrag, dafuer ist players/:id/stats da.
    result[:teams] = entry[:leagues].map { |l| l.except(:season_id) } if with_teams
    result
  end

  def search_entry(entry)
    last = entry[:leagues].select { |l| l[:season_id] == entry[:last_season_id] }.max_by { |l| l[:games] }
    {
      player_id: entry[:player_id],
      first_name: entry[:first_name],
      last_name: entry[:last_name],
      last_season_id: entry[:last_season_id],
      last_season_name: Setting.season_name(entry[:last_season_id]),
      last_team: last&.except(:season_id, :games)
    }
  end
end
