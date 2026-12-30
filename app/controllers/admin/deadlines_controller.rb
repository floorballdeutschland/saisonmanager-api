module Admin
  # Fristen und Zeitwerte aus SPO/LZO (api#1062), gespeichert in
  # Setting#deadlines, gelesen über Setting.deadline / SettingDeadlines.
  #
  # Lesen darf jeder angemeldete Benutzer: Das Frontend setzt die Werte in Texte
  # und Rechnungen ein (Wunschdatum, Gültigkeit), statt eigene Zahlen zu führen.
  # Ändern darf nur der bundesweite Admin.
  class DeadlinesController < ApplicationController
    before_action :authorize_national_admin!, only: :update

    # GET /api/v2/admin/settings/deadlines
    def index
      render json: { deadlines: Setting.deadlines_overview }
    end

    # PUT /api/v2/admin/settings/deadlines
    # deadlines: { key => Wert oder null }. null bzw. leer = zurück auf die Vorgabe.
    def update
      input = params.require(:deadlines).to_unsafe_h
      setting = Setting.first
      return render json: { error: 'Keine Einstellungen vorhanden' }, status: :not_found if setting.nil?

      stored = (setting.deadlines.is_a?(Hash) ? setting.deadlines : {}).deep_dup
      input.each do |key, value|
        if value.blank? || value.to_s == Setting.deadline_definitions.dig(key.to_s, :default).to_s
          stored.delete(key.to_s)
        else
          stored[key.to_s] = value
        end
      end

      setting.deadlines = stored
      if setting.save
        render json: { deadlines: Setting.deadlines_overview }
      else
        render json: { error: setting.errors.full_messages.join(', ') }, status: :unprocessable_entity
      end
    end

    private

    def authorize_national_admin!
      return if current_user&.permission_hash&.dig(:admin).present?

      render json: { error: 'Nicht berechtigt' }, status: :forbidden
    end
  end
end
