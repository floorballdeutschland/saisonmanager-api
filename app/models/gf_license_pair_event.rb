# Ereignis an einem Paar aus Erst- und Zweitlizenz (api#891 Abschnitt 3):
# assign (Erstzuordnung), swap (Tausch, zählt nach § 6.5.a), restore
# (Wiederherstellung nach Zurücksetzen oder nach Transfer, kein Tausch),
# correction (Korrektur einer Fehleingabe, #1061), reclassify, dissolve.
# `entry_id` ist eine feste Kennung für Verweise (#1061).
class GfLicensePairEvent < ApplicationRecord
  KINDS = %w[assign swap restore correction reclassify dissolve].freeze

  belongs_to :gf_license_pair

  validates :kind, inclusion: { in: KINDS }
end
