module Admin
  # Zweitlizenz- und Tauschanträge für SBK und Admin (#1063): Liste der Anträge
  # im eigenen Spielbetrieb, Zustimmung bzw. Entscheidung der SBK, Abbruch durch
  # den Admin.
  class GfLicenseRequestsController < ApplicationController
    # GET admin/gf_license_requests?all=true
    def index
      return forbidden unless ph[:admin].present? || ph[:sbk].present?

      requests = GfLicenseRequest.includes(:consents, :player).where(season_id: Setting.current_season_id.to_i)
      requests = requests.where(status: GfLicenseRequest::OPEN_STATUSES) unless params[:all] == 'true'
      visible = requests.order(created_at: :desc).select { |r| sbk_visible?(r) }
      render json: visible.map { |r| request_json(r) }
    end

    # POST admin/gf_license_consents/:id/decide { given, reason }
    def decide
      consent = GfLicenseConsent.find(params[:id])
      return forbidden unless consent.party == 'game_operation' && go_permitted?(consent.game_operation_id)

      error = GfLicenseRequestFlow.new(consent.gf_license_request.player, user: current_user, ph:)
                                  .decide_consent!(consent, ActiveModel::Type::Boolean.new.cast(params[:given]),
                                                   reason: params[:reason])
      return render json: { message: error }, status: :unprocessable_entity if error

      render json: request_json(consent.gf_license_request.reload)
    end

    # POST admin/gf_license_requests/:id/close { reason } – nur Admin.
    def close
      return forbidden if ph[:admin].blank?

      request = GfLicenseRequest.find(params[:id])
      return render json: { message: 'Der Antrag ist nicht mehr offen.' }, status: :unprocessable_entity unless request.open?
      return render json: { message: 'Bitte einen Grund angeben.' }, status: :unprocessable_entity if params[:reason].blank?

      flow = GfLicenseRequestFlow.new(request.player, user: current_user, ph:)
      ActiveRecord::Base.transaction { flow.refuse!(request, "FD-Administration: #{params[:reason]}") }
      GfLicenseRequestNotifier.closed(request.reload)
      render json: request_json(request)
    end

    private

    def ph
      @ph ||= current_user.permission_hash
    end

    def forbidden
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    def go_permitted?(go_id)
      return true if ph[:admin].present?

      sbk = Array(ph[:sbk]).flatten
      sbk.include?(0) || sbk.map(&:to_i).include?(go_id.to_i)
    end

    def request_go_ids(request)
      ids = Team.includes(:league).where(id: [request.team_id, request.existing_team_id].compact)
                .filter_map { |t| t.league&.game_operation_id }
      ids + request.consents.filter_map(&:game_operation_id)
    end

    def sbk_visible?(request)
      request_go_ids(request).any? { |id| go_permitted?(id) }
    end

    def request_json(request)
      request.as_summary_json.merge(
        consents: request.consents.sort_by(&:id).map do |c|
          c.as_summary_json.merge(
            may_decide: c.status == 'pending' && c.party == 'game_operation' && go_permitted?(c.game_operation_id) &&
                        request.club_consents_complete?
          )
        end,
        may_close: ph[:admin].present? && request.open?
      )
    end
  end
end
