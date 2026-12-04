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
class PlayerRankingController < ApplicationController
  SEARCH_MIN_LENGTH = 3
  SEARCH_LIMIT = 20
  PER_PAGE_DEFAULT = 50
  PER_PAGE_MAX = 200

  skip_before_action :authenticate_user
  before_action :authenticate_public_request
  before_action :require_detailed_stats_key!

  # GET scorer_ranking
  # Filter: season_id (ohne: alle Saisons, Karrierewerte), game_operation_id,
  # female (true/false), field_size (GF/KF). sort: points|goals|assists.
  def ranking
    sort = ScorerRanking::SORTS.key?(params[:sort].to_s) ? params[:sort].to_s : 'points'
    per_page = params[:per_page].to_i.clamp(1, PER_PAGE_MAX)
    per_page = PER_PAGE_DEFAULT if params[:per_page].blank?
    page = [params[:page].to_i, 1].max

    entries = ranking_service.ranking(sort:)
    slice = entries.slice((page - 1) * per_page, per_page) || []

    render json: {
      season_id: ranking_service.season_id&.to_i,
      sort:,
      page:,
      per_page:,
      total: entries.size,
      entries: slice.map { |entry| ranking_entry(entry) }
    }
  end

  # GET players/search?q=
  def search
    query = params[:q].to_s.squish
    if query.length < SEARCH_MIN_LENGTH
      return render json: { message: "Mindestens #{SEARCH_MIN_LENGTH} Zeichen." }, status: :bad_request
    end

    hits = ScorerRanking.new.search(query, limit: SEARCH_LIMIT)
    render json: hits.map { |entry| search_entry(entry) }
  end

  private

  def require_detailed_stats_key!
    return if api_key_request? && @authenticated_api_key.feature?(:detailed_stats)

    render json: { success: false, message: 'Diese Daten sind für diesen API-Schlüssel nicht freigeschaltet.' },
           status: :forbidden
  end

  def ranking_service
    @ranking_service ||= ScorerRanking.new(
      season_id: params[:season_id],
      game_operation_id: params[:game_operation_id],
      female: boolean_param(:female),
      field_size: params[:field_size]
    )
  end

  def boolean_param(key)
    return nil if params[key].blank?

    ActiveModel::Type::Boolean.new.cast(params[key])
  end

  def ranking_entry(entry)
    result = entry.slice(:position, :player_id, :first_name, :last_name, :games, :goals, :assists,
                         :points, :penalty_minutes)
    result[:last_season_id] = entry[:last_season_id]
    # Mit Saisonfilter die Mannschaften und Ligen dieser Saison; ohne Filter
    # waere das die ganze Laufbahn je Eintrag, dafuer ist players/:id/stats da.
    result[:teams] = entry[:leagues].map { |l| l.except(:season_id) } if ranking_service.season_id
    result
  end

  def search_entry(entry)
    last = entry[:leagues].select { |l| l[:season_id] == entry[:last_season_id] }.max_by { |l| l[:games] }
    {
      player_id: entry[:player_id],
      first_name: entry[:first_name],
      last_name: entry[:last_name],
      last_season_id: entry[:last_season_id],
      last_season_name: season_name(entry[:last_season_id]),
      last_team: last&.except(:season_id, :games)
    }
  end

  def season_name(season_id)
    @season_names ||= Setting.current.seasons.to_h { |id, season| [id.to_i, season['name']] }
    @season_names[season_id]
  end
end
