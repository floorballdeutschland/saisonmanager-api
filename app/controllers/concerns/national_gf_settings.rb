# Kontingent für FD-Ligen und Schalter „Zweitlizenz- und Tauschantrag im SM“
# (#1063) in der Maske des Verbands Floorball Deutschland. Gespeichert wird im
# Setting, aus dem FD-Ligen ihre Regeln lesen. Das Kontingent pflegt, wer die
# Einstellungen dieses Verbands setzen darf (SBK FD), den Schalter nur der
# bundesweite Admin: Er gilt für alle Spielbetriebe.
module NationalGfSettings
  extend ActiveSupport::Concern

  private

  # Speichert Verband und Setting gemeinsam oder gar nicht. Gibt Fehlertexte zurück.
  def update_with_national_gf_settings(attrs)
    national = national_gf_attributes!(attrs)
    errors = national_gf_limit_errors(national)
    return errors if errors.any?

    setting = Setting.first if national.any?
    ActiveRecord::Base.transaction do
      errors += @state_association.errors.full_messages unless @state_association.update(attrs)
      errors += setting.errors.full_messages if setting && !setting.update(national)
      raise ActiveRecord::Rollback if errors.any?
    end
    Setting.flush_current_cache if setting && errors.empty?
    errors
  end

  # Nimmt die Werte für das Setting aus `attrs`. Die eigenen Regeln eines
  # Landesverbands (Zweitlizenz-Frist, Altersgrenze, Tausch nur im Verein)
  # entfallen an diesem Verband: Für FD-Ligen gilt die LZO.
  def national_gf_attributes!(attrs)
    return {} unless @state_association.national_gf_settings?

    %i[second_license_deadline second_license_men_max_class gf_swap_within_club_only].each { |key| attrs.delete(key) }
    national = StateAssociation::QUOTA_SETTINGS.select { |key| attrs.key?(key) }.to_h { |key| [key, attrs.delete(key)] }
    # Nur, wenn die Maske die FD-Werte auch zeigt (`gf_national`): Eine vor dem
    # Ausrollen geöffnete schickt die ungenutzten, leeren Spalten mit und würde
    # das Kontingent still löschen.
    return {} unless params[:state_association][:gf_national] == true
    # Ein auf einen Spielbetrieb beschränkter Admin ändert das FD-Kontingent nicht.
    return {} unless nationwide_state_association_manager?

    %i[gf_quota_limit gf_quota_top_limit].each { |key| national[key] = national[key].presence if national.key?(key) }
    if national.key?(:gf_quota_top_classes)
      national[:gf_quota_top_classes] = Array(national[:gf_quota_top_classes]).map { |c| c.to_s.strip.downcase }.compact_blank.uniq
    end
    # Fehlende Haken heißen beim Setting nicht „unbekannt“ (NOT NULL).
    %i[gf_quota_u19_not_counted gf_quota_u19_second_allowed].each do |key|
      value = ActiveModel::Type::Boolean.new.cast(national.delete(key))
      national[key] = value unless value.nil?
    end

    enabled = params[:state_association][:gf_license_requests_enabled]
    national[:gf_license_requests_enabled] = enabled if [true, false].include?(enabled) && nationwide_admin?
    national
  end

  # Was das Konto an diesem Verband ändern darf; die Maske sperrt den Rest.
  def national_gf_rights
    return {} unless @state_association.national_gf_settings?

    { gf_quota_writable: nationwide_state_association_manager?, gf_switch_writable: nationwide_admin? }
  end

  # Dieselbe Grenze wie am Verband (StateAssociationGfQuota).
  def national_gf_limit_errors(national)
    valid = %i[gf_quota_limit gf_quota_top_limit].all? { |key| national[key].nil? || national[key].to_s.match?(/\A\d{1,2}\z/) }
    valid ? [] : ['Die Grenzen des Kontingents müssen ganze Zahlen von 0 bis 99 sein.']
  end

  def nationwide_admin?
    Array(current_user.permission_hash[:admin]).include?(0)
  end
end
