module Admin
  class SettingsController < ApplicationController
    before_action :require_admin!, only: %i[create_season update_season season_switch_preview]
    before_action :require_admin_or_rsk!, only: %i[seasons]

    def seasons
      render json: {
        current_season_id: Setting.current_season_id,
        seasons: Setting.seasons
      }
    end

    def create_season
      name = params[:name].to_s.strip
      return render json: { error: 'Name darf nicht leer sein' }, status: :unprocessable_entity if name.blank?

      setting = Setting.first
      next_id = (setting.seasons.keys.map(&:to_i).max || 0) + 1

      # min_league_id / min_team_id grenzen die neue Saison gegen alle bisherigen Liga-/Team-IDs ab.
      # Spätere Liga-/Team-Erstellungen erhalten höhere IDs und werden so der neuen Saison zugeordnet
      # (Setting.current_min_team / current_min_league filtern darauf).
      min_league_id = (League.maximum(:id) || 0) + 1
      min_team_id   = (Team.maximum(:id) || 0) + 1

      setting.seasons = setting.seasons.merge(
        next_id.to_s => { 'name' => name, 'min_league_id' => min_league_id, 'min_team_id' => min_team_id }
      )
      setting.save!

      render json: {
        id: next_id,
        name: name,
        current: false,
        min_league_id: min_league_id,
        min_team_id: min_team_id
      }, status: :created
    end

    def update_season
      new_id = params[:season_id].to_i
      setting = Setting.first
      unless setting.seasons.key?(new_id.to_s)
        return render json: { error: 'Unbekannte Saison-ID' }, status: :unprocessable_entity
      end

      old_id = Setting.current_season_id
      closed = nil
      gf_closed = []
      Setting.transaction do
        systems = (setting.systems || {}).dup
        systems['1'] = (systems['1'] || {}).merge('current_season_id' => new_id)
        setting.systems = systems
        setting.save!

        # Freigaben gelten bis zum Saisonwechsel (api#1062): Der Wechsel nach
        # vorn beendet die der verlassenen Saison.
        closed = ReleaseSeasonSwitch.call(from_season_id: old_id, to_season_id: new_id,
                                          user_id: current_user.id)
        # Kombinationen aus Erst- und Zweitlizenz enden mit ihrer Saison
        # (api#891), ohne Umwandlung.
        if ReleaseSeasonSwitch.forward?(old_id, new_id)
          GfLicensePair.dissolve_season_end!(before_season_id: new_id, by: current_user.id)
          # Offene Zweitlizenz- und Tauschanträge enden mit ihrer Saison (#1063).
          gf_closed = GfLicenseRequest.close_season_end!(new_id, user: current_user)
        else
          GfLicensePair.restore_season_end!(season_id: new_id, by: current_user.id)
        end
      end
      gf_closed.each { |request| GfLicenseRequestNotifier.closed(request.reload) }

      render json: { current_season_id: new_id, closed_releases: closed.closed,
                     expired_release_requests: closed.expired_requests, closed_gf_requests: gf_closed.size,
                     withdrawn_release_licenses: closed.withdrawn_licenses }
    end

    # Was ein Wechsel auf season_id auslösen würde, für die Rückfrage in der
    # Oberfläche: ob es ein Wechsel nach vorn ist, wie viele Freigaben er
    # beendet, wie viele Lizenzen darauf er entwertet und wie viele offene
    # Freigabeanträge er schließt.
    def season_switch_preview
      new_id = params[:season_id].to_i
      unless Setting.first.seasons.key?(new_id.to_s)
        return render json: { error: 'Unbekannte Saison-ID' }, status: :unprocessable_entity
      end

      forward = ReleaseSeasonSwitch.forward?(Setting.current_season_id, new_id)
      candidates = forward ? ReleaseSeasonSwitch.candidates(new_id) : []
      closing = candidates.sum { |_, entries| entries.size }
      withdrawing = candidates.sum { |player, entries| ReleaseSeasonSwitch.dependent_licenses(player, entries, new_id).size }
      gf_closing = forward ? GfLicenseRequest.closing_before(new_id).size : 0
      expiring = forward ? ReleaseSeasonSwitch.open_release_requests(new_id).count : 0
      render json: { forward:, closing_releases: closing, expiring_release_requests: expiring,
                     closing_gf_requests: gf_closing, withdrawing_release_licenses: withdrawing }
    end

    private

    def require_admin!
      ph = current_user.permission_hash
      return if ph[:admin].present?

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end

    def require_admin_or_rsk!
      ph = current_user.permission_hash
      # Ansetzer brauchen die Saisonliste für die Ansetzungs-/Verfügbarkeits-Ansichten
      # (deren Frontend ruft seasons beim Laden auf), daher hier ebenfalls erlaubt.
      return if ph[:admin].present? || ph[:rsk].present? || ph[:ansetzer].present?

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end
  end
end
