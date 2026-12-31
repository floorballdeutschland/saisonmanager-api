# Spielberechtigung je Person für eine FD-Runde mit LV-Lizenzen, deren Antrag
# nach `fd_rounds_license_end` gestellt wurde (SPO § 23.16, LZO § 4.13/4.14,
# #1062 Teil B). Erteilt von der SBK FD oder dem Admin, mit Begründung; die
# Lizenz selbst bleibt unberührt.
class RoundEligibilityGrant < ApplicationRecord
  has_paper_trail

  belongs_to :league
  belongs_to :player

  validates :reason, presence: true
  validates :player_id, uniqueness: { scope: :league_id }
end
