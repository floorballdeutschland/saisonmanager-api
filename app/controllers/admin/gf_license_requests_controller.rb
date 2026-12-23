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

    # POST admin/gf_license_consents/:id/decide { given, reason, free_of_charge }
    # Kostenfrei ablehnen: Admin immer, die SBK nur bei vollem Kontingent.
    def decide
      consent = GfLicenseConsent.find(params[:id])
      return forbidden unless consent.party == 'game_operation' && go_permitted?(consent.game_operation_id)

      request = consent.gf_license_request
      flow = GfLicenseRequestFlow.new(request.player, user: current_user, ph:)
      free = free_of_charge?
      return forbidden_free if free && !flow.free_rejection_allowed?(request)

      given = { true => true, 'true' => true, false => false, 'false' => false }[params[:given]]
      return render json: { message: 'Bitte zustimmen oder ablehnen.' }, status: :unprocessable_entity if given.nil?

      error = flow.decide_consent!(consent, given, reason: params[:reason], free:)
      return render json: { message: error }, status: :unprocessable_entity if error

      render json: request_json(request.reload)
    end

    # POST admin/gf_license_requests/:id/close { reason, free_of_charge } – nur Admin.
    def close
      return forbidden if ph[:admin].blank?

      request = GfLicenseRequest.find(params[:id])
      return render json: { message: 'Der Antrag ist nicht mehr offen.' }, status: :unprocessable_entity unless request.open?
      return render json: { message: 'Bitte einen Grund angeben.' }, status: :unprocessable_entity if params[:reason].blank?

      flow = GfLicenseRequestFlow.new(request.player, user: current_user, ph:)
      ActiveRecord::Base.transaction do
        flow.refuse!(request, "FD-Administration: #{params[:reason]}", free: free_of_charge?)
      end
      GfLicenseRequestNotifier.closed(request.reload)
      render json: request_json(request)
    end

    # POST admin/gf_license_consents/:id/resend { email } – Anfrage erneut
    # senden. Admin und die SBK, die die Lizenz erteilt (beim Tausch: eine der
    # beiden); eine andere Adresse nur der Admin. Bei der Person wird ein neuer
    # Link erzeugt, der alte gilt nicht mehr; ohne Adresse gilt die bisherige,
    # sonst die aus dem Profil.
    def resend
      consent = GfLicenseConsent.find(params[:id])
      request = consent.gf_license_request
      return forbidden unless may_resend?(request)
      unless request.open? && consent.status == 'pending'
        return render json: { message: 'Diese Zustimmung ist nicht mehr offen.' }, status: :unprocessable_entity
      end

      email = params[:email].to_s.strip.presence
      # Eine andere Adresse gibt nur der Admin ein; die SBK sendet an die
      # hinterlegte (Festlegung 23.12.2026). Sonst könnte sie den Link der
      # Person an sich selbst schicken und an ihrer Stelle zustimmen.
      if email && ph[:admin].blank?
        return render json: { message: 'Eine andere Adresse kann nur der Admin eingeben.' }, status: :forbidden
      end
      if email && !email.match?(URI::MailTo::EMAIL_REGEXP)
        return render json: { message: 'Bitte eine gültige E-Mail-Adresse angeben.' }, status: :unprocessable_entity
      end

      if consent.party == 'person'
        email ||= consent.email.presence ||
                  GfLicenseRequestFlow.new(request.player, user: current_user, ph:).person_email_on_file
      end
      GfLicenseRequestNotifier.ask(consent, to: email)
      return render json: { message: 'Keine Empfängeradresse vorhanden.' }, status: :unprocessable_entity if
        consent.reload.last_sent_at.nil?

      render json: request_json(request.reload)
    end

    private

    def ph
      @ph ||= current_user.permission_hash
    end

    def forbidden
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    def forbidden_free
      render json: { message: 'Kostenfrei ablehnen darf die SBK nur bei vollem Kontingent.' }, status: :forbidden
    end

    def free_of_charge?
      [true, 'true'].include?(params[:free_of_charge])
    end

    # Erteilende SBK: Spielbetrieb der neuen Lizenz, beim Tausch einer der
    # beiden Mannschaften.
    def may_resend?(request)
      return true if ph[:admin].present?

      team_ids = request.swap? ? [request.team_id, request.existing_team_id] : [request.team_id]
      Team.includes(:league).where(id: team_ids.compact).any? { |t| go_permitted?(t.league&.game_operation_id) }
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
      resend_allowed = may_resend?(request)
      request.as_summary_json.merge(
        free_rejection_allowed: request.open? &&
          GfLicenseRequestFlow.new(request.player, user: current_user, ph:).free_rejection_allowed?(request),
        consents: request.consents.sort_by(&:id).map do |c|
          c.as_summary_json(with_recipients: true).merge(
            may_decide: c.status == 'pending' && c.party == 'game_operation' && go_permitted?(c.game_operation_id) &&
                        request.club_consents_complete?,
            may_resend: c.status == 'pending' && request.open? && resend_allowed
          )
        end,
        may_close: ph[:admin].present? && request.open?
      )
    end
  end
end
