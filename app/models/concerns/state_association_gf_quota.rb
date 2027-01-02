# Doppellizenz-Kontingent eines Landesverbands (#1063, § 6.6 / § 6.7 LZO bzw.
# Ordnung des LV). Teil des Blocks „Einstellungen“, im Verbund von der Wurzel
# geerbt. Leere Grenze = keine Prüfung.
#
# Am Verband des bundesweiten Spielbetriebs (Floorball Deutschland) zeigt und
# speichert die Maske die Werte, die für FD-Ligen gelten (Setting, siehe
# GfQuota.rules_for), dazu den Schalter für den Zweitlizenz- und Tauschantrag.
# Die gleichnamigen Spalten dieses Verbands bleiben ungenutzt.
module StateAssociationGfQuota
  extend ActiveSupport::Concern

  QUOTA_SETTINGS = %i[gf_quota_limit gf_quota_top_limit gf_quota_top_classes gf_quota_u19_not_counted
                      gf_quota_u19_second_allowed].freeze

  included do
    validates :gf_quota_limit, :gf_quota_top_limit,
              numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than: 100 }, allow_nil: true
    before_validation do
      self.gf_quota_top_classes = Array(gf_quota_top_classes).map { |c| c.to_s.strip.downcase }.compact_blank.uniq
    end
  end

  def effective_gf_quota_limit
    effective_setting(:gf_quota_limit)
  end

  def effective_gf_quota_top_limit
    effective_setting(:gf_quota_top_limit)
  end

  def effective_gf_quota_top_classes
    Array(effective_setting(:gf_quota_top_classes))
  end

  def effective_gf_quota_u19_not_counted
    effective_setting(:gf_quota_u19_not_counted)
  end

  def effective_gf_quota_u19_second_allowed
    effective_setting(:gf_quota_u19_second_allowed)
  end

  def national_gf_settings?
    id.present? && GameOperation.where(state_association_id: id).any?(&:national?)
  end

  def gf_quota_json
    return national_gf_json if national_gf_settings?

    QUOTA_SETTINGS.each_with_object({ gf_national: false }) do |key, hash|
      hash[key] = public_send(key)
      hash[:"effective_#{key}"] = public_send(:"effective_#{key}")
    end
  end

  private

  def national_gf_json
    setting = Setting.current
    json = { gf_national: true, gf_license_requests_enabled: setting&.gf_license_requests_enabled ? true : false }
    QUOTA_SETTINGS.each do |key|
      json[key] = json[:"effective_#{key}"] = setting&.public_send(key)
    end
    json
  end
end
