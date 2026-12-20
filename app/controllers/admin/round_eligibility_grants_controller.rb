module Admin
  # Spielberechtigung je Person für eine FD-Runde mit LV-Lizenzen, deren Antrag
  # nach der Frist gestellt wurde (SPO § 23.16, LZO § 4.13/4.14, #1062 Teil B).
  # Lesen, erteilen und zurücknehmen dürfen die SBK FD (Spielbetrieb der Liga)
  # und der Admin.
  class RoundEligibilityGrantsController < ApplicationController
    before_action :load_league_and_authorize!

    # GET /api/v2/admin/leagues/:league_id/eligibility_grants
    def index
      grants = RoundEligibilityGrant.where(league_id: @league.id).order(:created_at)
      users = User.where(id: grants.filter_map(&:created_by)).index_by(&:id)
      render json: grants.map { |g| grant_json(g, users[g.created_by]) }
    end

    # POST /api/v2/admin/leagues/:league_id/eligibility_grants  { player_id, reason }
    def create
      player = Player.find_by(id: params[:player_id])
      return render json: { message: 'Spieler nicht gefunden.' }, status: :not_found unless player

      grant = RoundEligibilityGrant.new(league_id: @league.id, player_id: player.id,
                                        reason: params[:reason].to_s.strip, created_by: current_user.id)
      if grant.save
        render json: grant_json(grant, current_user), status: :created
      else
        render json: { message: grant.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end
    end

    # DELETE /api/v2/admin/leagues/:league_id/eligibility_grants/:id
    def destroy
      RoundEligibilityGrant.find_by!(league_id: @league.id, id: params[:id]).destroy!
      render json: { success: true }
    end

    private

    def load_league_and_authorize!
      @league = League.unscoped.find(params[:league_id])
      ph = current_user.permission_hash
      sbk = Array(ph[:sbk]).flatten.map(&:to_i)
      allowed = ph[:admin].present? ||
                (@league.game_operation&.national && (sbk.include?(0) || sbk.include?(@league.game_operation_id.to_i)))
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden unless allowed
    end

    def grant_json(grant, user)
      {
        id: grant.id, league_id: grant.league_id, player_id: grant.player_id, reason: grant.reason,
        created_at: grant.created_at.iso8601,
        created_by: user && ([user.first_name, user.last_name].compact_blank.join(' ').presence || user.user_name)
      }
    end
  end
end
