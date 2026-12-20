# Ereignis an einem Paar aus Erst- und Zweitlizenz (api#891 Abschnitt 3):
# assign (Erstzuordnung), swap (Tausch, zählt nach § 6.5.a), restore
# (Wiederherstellung nach Zurücksetzen oder nach Transfer, kein Tausch),
# correction (Korrektur einer Fehleingabe, #1061), reclassify, dissolve.
# `entry_id` ist eine feste Kennung für Verweise (#1061).
#
# Ein Tausch, der nachträglich als Korrektur gekennzeichnet wurde
# (`reclassified_as = 'correction'`), bleibt stehen, zählt aber nicht mehr als
# Tausch (#1061).
class GfLicensePairEvent < ApplicationRecord
  KINDS = %w[assign swap restore correction reclassify dissolve].freeze

  # Manuelle Zuordnungen: Bezugspunkt der Korrekturfrist (#1061).
  MANUAL_KINDS = %w[assign swap correction].freeze

  belongs_to :gf_license_pair

  validates :kind, inclusion: { in: KINDS }

  scope :counted_swaps, -> { where(kind: 'swap', reclassified_at: nil) }

  # Zeitpunkt der Zuordnung. Aus dem Altbestand übernommene Ereignisse
  # (Bestandsabgleich) tragen den ursprünglichen Zeitpunkt in `data`.
  def effective_at
    raw = data.is_a?(Hash) ? data['created_at'] : nil
    parsed = begin
      Time.zone.parse(raw.to_s) if raw.present?
    rescue ArgumentError
      nil
    end
    parsed || created_at
  end

  def legacy?
    reason == 'legacy'
  end

  def reclassified?
    reclassified_at.present?
  end

  def reclassify!(as:, reason:, by:, entry_id: nil)
    update!(reclassified_as: as, reclassified_reason: reason, reclassified_by: by,
            reclassified_at: Time.current, reclassified_entry_id: entry_id)
  end
end
