module Admin
  # Ligagruppen eines Spielbetriebs (api#1012, fe#724): fassen Ligen in der
  # Navigation zusammen. Berechtigt wie das Anlegen einer Liga (Admin oder SBK
  # des Spielbetriebs), denn wer Ligen anlegt, ordnet sie auch ein.
  class LeagueGroupsController < ApplicationController
    before_action :set_game_operation
    before_action :authorize_game_operation!
    before_action :set_league_group, only: %i[update destroy]

    # GET /api/v2/admin/game_operations/:game_operation_id/league_groups
    def index
      counts = League.unscoped.where(league_group_id: @game_operation.league_groups.select(:id))
                     .group(:league_group_id).count
      render json: @game_operation.league_groups.order(:name).map { |g| g.admin_hash(counts[g.id] || 0) }
    end

    # POST /api/v2/admin/game_operations/:game_operation_id/league_groups
    def create
      group = @game_operation.league_groups.build(league_group_params)
      if group.save
        flush_league_list_cache
        render json: group.admin_hash(0), status: :created
      else
        render json: { message: group.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end
    end

    # PATCH /api/v2/admin/game_operations/:game_operation_id/league_groups/:id
    def update
      if @league_group.update(league_group_params)
        flush_league_list_cache
        render json: @league_group.admin_hash
      else
        render json: { message: @league_group.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end
    end

    # DELETE /api/v2/admin/game_operations/:game_operation_id/league_groups/:id
    # Die Ligen bleiben, sie stehen danach ungruppiert in der Navigation.
    def destroy
      @league_group.destroy!
      flush_league_list_cache
      head :no_content
    end

    private

    def set_game_operation
      @game_operation = GameOperation.find_by(id: params[:game_operation_id])
      render json: { message: 'Spielbetrieb nicht gefunden' }, status: :not_found unless @game_operation
    end

    def set_league_group
      @league_group = @game_operation.league_groups.find_by(id: params[:id])
      render json: { message: 'Ligagruppe nicht gefunden' }, status: :not_found unless @league_group
    end

    def authorize_game_operation!
      return if @game_operation.user_permissions(current_user).include?(:create_league)

      render json: { message: 'Keine Berechtigung' }, status: :forbidden
    end

    def league_group_params
      params.require(:league_group).permit(:name)
    end

    # Die oeffentliche Ligenliste (GameOperations#index_leagues) liegt 5 Minuten
    # im Cache, je Saison ein Eintrag. Eine umbenannte oder geloeschte Gruppe
    # soll in der Navigation sofort stimmen, nicht erst nach Ablauf.
    def flush_league_list_cache
      Rails.cache.delete_matched("game_operations/#{@game_operation.id}/leagues/*")
    rescue NotImplementedError
      nil
    end
  end
end
