module Admin
  # Zweitlizenz- und Tauschanträge für SBK und Admin (#1063): Liste der Anträge
  # im eigenen Spielbetrieb, Zustimmung bzw. Entscheidung der SBK, Abbruch durch
  # den Admin.
  class GfLicenseRequestsController < ApplicationController
    include GfRequestClubFlags

    # GET admin/gf_license_requests?all=true&season_id=&envelope=true
    #
    # `envelope=true` (Fund 12, Staging-Test 28.12.2026): immer 200 mit
    # `{ sbk:, admin:, requests: }`; die Oberfläche richtet ihre Abschnitte
    # nach diesen Flags statt nach zwischengespeicherten Rechten. Ohne Recht
    # bleibt die Liste leer. Ohne `envelope` wie bisher (403 bzw. Liste).
    def index
      allowed = ph[:admin].present? || ph[:sbk].present?
      if params[:envelope] == 'true'
        requests = allowed ? visible_requests.map { |r| request_json(r) } : []
        return render json: { sbk: ph[:sbk].present?, admin: ph[:admin].present?, requests: }
      end
      return forbidden unless allowed

      render json: visible_requests.map { |r| request_json(r) }
    end

    # POST admin/gf_license_consents/:id/decide { given, reason, free_of_charge }
    # Kostenfrei ablehnen: Admin immer, die SBK nur bei vollem Kontingent.
    def decide
      consent = GfLicenseConsent.find(params[:id])
      return forbidden unless consent.party == 'game_operation' && go_permitted?(consent.game_operation_id)

      request = consent.gf_license_request
      flow = GfLicenseRequestFlow.new(request.player, user: current_user, ph:)
      free = free_of_charge?
      if free && (refusal = flow.free_rejection_refusal(request))
        return render json: { message: refusal }, status: :forbidden
      end

      given = { true => true, 'true' => true, false => false, 'false' => false }[params[:given]]
      return render json: { message: 'Bitte zustimmen oder ablehnen.' }, status: :unprocessable_entity if given.nil?

      error = flow.decide_consent!(consent, given, reason: params[:reason], free:)
      return render json: { message: error }, status: :unprocessable_entity if error

      render json: request_json(request.reload)
    end

    # POST admin/gf_license_consents/:id/review_form
    #   { accept: true|false, with_swap, reason, document_uploaded_at }
    # Hochgeladenes Formular bestätigen oder zurückweisen (#1087): die SBK, die
    # über den Antrag entscheidet, und der Admin.
    def review_form
      consent = GfLicenseConsent.find(params[:id])
      request = consent.gf_license_request
      return forbidden unless GfConsentForm.reviewer?(ph, request)

      form = GfConsentForm.new(consent, user: current_user, ph:, version: params[:document_uploaded_at])
      error = case params[:accept]
              when true, 'true' then form.accept!(with_swap: params[:with_swap].to_s == 'true')
              when false, 'false' then form.reject!(params[:reason])
              else 'Bitte bestätigen oder zurückweisen.'
              end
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
      if free_of_charge? && (refusal = flow.free_rejection_refusal(request))
        return render json: { message: refusal }, status: :unprocessable_entity
      end

      done = ActiveRecord::Base.transaction do
        flow.refuse!(request, "FD-Administration: #{params[:reason]}", free: free_of_charge?)
      end
      return render json: { message: 'Der Antrag ist nicht mehr offen.' }, status: :unprocessable_entity unless done

      GfLicenseRequestNotifier.closed(request.reload)
      render json: request_json(request)
    end

    # POST admin/gf_license_consents/:id/resend { email } – Anfrage erneut
    # senden. Admin und die SBK, die die Lizenz erteilt (beim Tausch: eine der
    # beiden). Bei der Person wird ein neuer Link erzeugt, der alte gilt nicht
    # mehr; ohne Adresse gilt die bisherige, sonst die aus dem Profil.
    #
    # Eine andere Adresse gibt nur der Admin ein (Festlegung 23.12.2026): Die
    # SBK pflegt keine dieser Adressen. Die der Person ändert der Verein, die der
    # Vereine und SBKs steht im jeweiligen Profil. Wartezeit und Adressprüfung
    # in GfConsentResend.
    def resend
      consent = GfLicenseConsent.find(params[:id])
      request = consent.gf_license_request
      return forbidden unless may_resend_as_sbk?(request)

      email = params[:email].to_s.strip.presence
      if email && ph[:admin].blank?
        return render json: { message: 'Eine andere Adresse kann nur der Admin eingeben.' }, status: :forbidden
      end

      error = GfConsentResend.new(consent, user: current_user, ph:).call(email)
      return render json: { message: error.message }, status: error.status if error

      render json: request_json(request.reload)
    end

    private

    def ph
      @ph ||= current_user.permission_hash
    end

    def forbidden
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    def free_of_charge?
      [true, 'true'].include?(params[:free_of_charge])
    end

    # Erteilende SBK: Spielbetrieb der neuen Lizenz, beim Tausch einer der
    # beiden Mannschaften.
    def may_resend_as_sbk?(request)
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
      # Beim Tausch zwischen gleichen Ligaklassen bestätigt FD das Formular, auch
      # ohne beteiligten Spielbetrieb (#1087).
      request_go_ids(request).any? { |id| go_permitted?(id) } ||
        (request.consents.any?(&:document_pending?) && GfConsentForm.reviewer?(ph, request))
    end

    # `may_decide_club` (Review 29.12.2026): Der Admin entscheidet eine offene
    # Vereinszustimmung über user/gf_license_consents/:id/decide; für alle
    # anderen false.
    def may_decide_club?(consent, request, admin)
      admin && request.open? && consent.status == 'pending' && %w[home_club other_club].include?(consent.party)
    end

    def visible_requests
      gf_requests_scope.select { |r| sbk_visible?(r) }
    end

    # Der Admin bekommt zusätzlich die Flags der Vereinsseite (Fund 6): Er sieht
    # die Anträge nur noch in dieser Liste, nicht doppelt in der Vereinsliste.
    # Entscheiden nur bei offenem Antrag (Fund 14).
    def request_json(request)
      resend_allowed = may_resend_as_sbk?(request)
      admin = ph[:admin].present?
      json = request.as_summary_json.merge(
        # Name der entscheidenden Person nur für SBK und Admin (Fund 35).
        decided_by_name: request.decided_by_name,
        free_rejection_allowed: request.open? &&
          GfLicenseRequestFlow.new(request.player, user: current_user, ph:).free_rejection_allowed?(request),
        consents: request.consents.sort_by(&:id).map do |c|
          consent = c.as_summary_json(with_recipients: true, with_signers: true,
                                      with_custody: document_viewer?(c)).merge(
                                        may_decide: request.open? && c.status == 'pending' && c.party == 'game_operation' &&
                                                    go_permitted?(c.game_operation_id) && request.club_consents_complete?,
                                        may_resend: c.status == 'pending' && request.open? && resend_allowed && !c.document_pending? &&
                                                    # Die SBK ist erst nach Person und Vereinen dran.
                                                    (c.party != 'game_operation' || request.club_consents_complete?) &&
                                                    # Formular gewählt: Eine Adresse trägt nur Verein oder Admin nach.
                                                    (admin || !c.person? || c.email.present?),
                                        may_review_form: may_review_form?(c, request),
                                        may_accept_with_swap: may_review_form?(c, request) &&
                                                              GfConsentForm.own_swap_consent(c, request).present?,
                                        may_decide_club: may_decide_club?(c, request, admin)
                                      ).merge(form_flags(c))
          next consent unless admin

          consent.merge(club_consent_flags(c, request).slice(:may_upload, :may_download, :may_print_form, :may_use_form,
                                                             :person_minor))
        end,
        may_close: admin && request.open?
      )
      admin ? json.merge(club_request_flags(request)) : json
    end
  end
end
