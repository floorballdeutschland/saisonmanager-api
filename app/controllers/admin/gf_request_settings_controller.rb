module Admin
  # Schalter „Zweitlizenz- und Tauschantrag im SM“ und Kontingent des
  # FD-Spielbetriebs (#1063). Lesen alle Angemeldeten mit Admin- oder SBK-Recht,
  # ändern nur der bundesweite Admin.
  class GfRequestSettingsController < ApplicationController
    FIELDS = %i[gf_license_requests_enabled gf_quota_limit gf_quota_top_limit gf_quota_u19_not_counted
                gf_quota_u19_second_allowed].freeze

    def show
      ph = current_user.permission_hash
      return forbidden unless ph[:admin].present? || ph[:sbk].present?

      render json: settings_json
    end

    def update
      # Bundesweit: Ein auf einen Spielbetrieb beschränkter Admin ändert weder
      # den Schalter für alle noch das FD-Kontingent (Review 30.12.2026).
      return forbidden unless Array(current_user.permission_hash[:admin]).include?(0)

      setting = Setting.first
      attrs = params.permit(*FIELDS, gf_quota_top_classes: []).to_h
      if attrs.key?('gf_quota_top_classes')
        attrs['gf_quota_top_classes'] = Array(attrs['gf_quota_top_classes']).map { |c| c.to_s.downcase }.compact_blank
      end
      %w[gf_quota_limit gf_quota_top_limit].each { |k| attrs[k] = attrs[k].presence if attrs.key?(k) }
      return render json: { message: setting.errors.full_messages.to_sentence }, status: :unprocessable_entity unless setting.update(attrs)

      Setting.flush_current_cache
      render json: settings_json
    end

    private

    def forbidden
      render json: { message: 'Keine Berechtigung.' }, status: :forbidden
    end

    def settings_json
      setting = Setting.current
      (FIELDS + [:gf_quota_top_classes]).index_with { |key| setting&.public_send(key) }
    end
  end
end
