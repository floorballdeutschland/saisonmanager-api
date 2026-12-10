# Gruppe von Ligen eines Spielbetriebs fuer die Navigation (api#1012, fe#724).
#
# Bewusst getrennt vom Ligamodus: Der Modus steuert Fachlogik (Sperren,
# Ligaseite, Farbschema), die Gruppe nur die Darstellung. So lassen sich z. B.
# Trophys und Deutsche Meisterschaften (beide Modus `champ`) getrennt zeigen,
# ohne fuer jeden Wettbewerb einen eigenen Modus einzufuehren.
#
# Gruppen haengen am Spielbetrieb, nicht an der Saison: Sie gelten
# saisonuebergreifend und wandern beim Kopieren einer Liga mit. Eine eigene
# Reihenfolge gibt es nicht -- eine Gruppe steht dort, wo ihre erste Liga nach
# `order_key` steht.
class LeagueGroup < ApplicationRecord
  NAME_MAX_LENGTH = 60

  belongs_to :game_operation
  # Der Fremdschluessel leert league_group_id beim Loeschen (on_delete:
  # :nullify); nullify hier haelt zusaetzlich geladene Objekte konsistent.
  has_many :leagues, dependent: :nullify

  normalizes :name, with: ->(name) { name.to_s.squish }

  validates :name, presence: true, length: { maximum: NAME_MAX_LENGTH }
  validates :name, uniqueness: { scope: :game_operation_id, case_sensitive: false }

  # league_count: Ligen aller Saisons in dieser Gruppe. Listen reichen den
  # Wert gesammelt herein (eine Abfrage statt einer je Gruppe).
  def admin_hash(league_count = nil)
    {
      id:,
      game_operation_id:,
      name:,
      league_count: league_count || League.unscoped.where(league_group_id: id).count
    }
  end
end
