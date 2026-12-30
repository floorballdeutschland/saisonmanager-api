# Eindeutige Lizenz-IDs je Profil (api#1065, Vorarbeit zu #891).
#
# Kopien in Fortführungen (`source_license_id`), das feste Paar aus Erst- und
# Zweitlizenz und die Verlaufseinträge der Korrektur (#1061) verweisen auf eine
# Lizenz. Der Schlüssel ist immer (player_id, Lizenz-ID); innerhalb eines Profils
# muss die ID deshalb eindeutig sein.
#
# Zwischen Profilen ist dieselbe ID gewollt: `_merge_licenses` übernimmt die Lizenzen
# der Dublette mit ihrer ID, und `unmerge_from!` findet die Kopien am Master genau
# darüber wieder (Prüflauf 19.12.2026: 2.522 IDs in mehreren Profilen, fast alle an
# zusammengeführten Dubletten).
#
# Altbestand mit dem Schlüssel `_id` statt `id` (19.12.2026: 27.392 Einträge) stellt
# `rake licenses:normalize_ids` um. Bis dahin zählt `_id` als ID.
module PlayerLicenseIds
  extend ActiveSupport::Concern

  included do
    validate :license_ids_unique, if: :will_save_change_to_licenses?
  end

  class_methods do
    def license_entry_id(license)
      return nil unless license.is_a?(Hash)

      license['id'].presence || license['_id'].presence
    end

    # Doppelte IDs in einem Lizenz-Array.
    def duplicate_license_ids(licenses)
      Array(licenses).filter_map { |l| license_entry_id(l) }.tally.select { |_id, n| n > 1 }.keys
    end
  end

  # Die Lizenz mit dieser ID, auch aus dem Altbestand mit `_id`.
  def license_by_id(license_id)
    return nil if license_id.blank?

    Array(licenses).find { |l| self.class.license_entry_id(l) == license_id.to_s }
  end

  private

  # Nur neu entstandene Dubletten: Ein Profil aus dem Altbestand mit doppelter ID
  # bleibt bearbeitbar (Löschen, Sperren), bis `licenses:normalize_ids` es repariert.
  def license_ids_unique
    dups = self.class.duplicate_license_ids(licenses) - self.class.duplicate_license_ids(licenses_in_database)
    return if dups.empty?

    errors.add(:licenses, "enthalten doppelte Lizenz-IDs (#{dups.map { |d| d.to_s[0, 8] }.join(', ')})")
  end
end
