module Admin
  # Altersgrenzen je Altersklasse (#1064). Lesen dürfen Admin und SBK (die
  # Ligamaske zeigt die berechneten Werte), ändern nur der bundesweite Admin.
  class AgeClassesController < ApplicationController
    before_action :authorize_reader!
    before_action :authorize_national_admin!, only: %i[update]

    # GET /api/v2/admin/age_classes
    def index
      render json: overview
    end

    # GET /api/v2/admin/age_classes/check?season_id=18
    # Prüflauf: Ligen der Saison, deren gespeicherte Werte von der Altersklasse
    # abweichen (mit Ausnahme gekennzeichnet).
    def check
      season_id = params[:season_id].presence || Setting.current_season_id
      changes = AgeClassSync.new(season_ids: [season_id], dry_run: true).run
      render json: { season_id: season_id.to_s, leagues: changes.map(&:to_h) }
    end

    # PUT /api/v2/admin/age_classes
    # { age_classes: [{ key, kind, years, reference_day, female_overage_years }], from_season: "19" }
    def update
      errors = []
      ActiveRecord::Base.transaction do
        Array(params[:age_classes]).each do |raw|
          attrs = raw.permit(:key, :kind, :years, :reference_day, :female_overage_years)
          age_class = AgeClass.find_or_initialize_by(key: attrs[:key])
          age_class.assign_attributes(attrs.except(:key))
          errors << "#{age_class.key}: #{age_class.errors.full_messages.to_sentence}" unless age_class.save
        end
        update_from_season(errors) if params.key?(:from_season)
        raise ActiveRecord::Rollback if errors.any?
      end
      return render json: { error: errors.join('; ') }, status: :unprocessable_entity if errors.any?

      changes = AgeClassSync.new.run
      render json: overview.merge(updated_leagues: changes.reject(&:override).size)
    end

    private

    def update_from_season(errors)
      value = params[:from_season].presence
      if value && Setting.season_start_year(value).nil?
        errors << 'Unbekannte Saison'
        return
      end
      Setting.first&.update!(age_classes_from_season: value)
      Setting.flush_current_cache
    end

    def overview
      current = Setting.current_season_id
      next_id = Setting.season_id_starting_in(Setting.season_start_year(current).to_i + 1)
      season_ids = [current, next_id].compact.map(&:to_s).uniq
      {
        from_season: Setting.age_classes_from_season,
        seasons: Setting.seasons_hash.keys.map { |sid| { id: sid.to_s, name: Setting.season_name(sid) } },
        age_classes: AgeClass.order(:id).map { |a| a.as_admin_json(season_ids) }
      }
    end

    def authorize_reader!
      ph = current_user&.permission_hash || {}
      return if ph[:admin].present? || ph[:sbk].present?

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end

    def authorize_national_admin!
      return if current_user&.permission_hash&.dig(:admin).present?

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end
  end
end
