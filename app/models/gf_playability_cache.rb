# Vorab geladene Daten für GfPlayability in Listen (Lizenzliste, Review
# 23.12.2026): erteilte Freigaben je Spieler und die Altersklasse U19, statt
# einer Abfrage je Zeile. Gilt für eine Anfrage; Rails setzt CurrentAttributes
# danach (und zwischen Tests) zurück.
class GfPlayabilityCache < ActiveSupport::CurrentAttributes
  attribute :approved_releases, :u19

  # Erteilte Freigaben der Spieler, einmal für die ganze Liste.
  def self.preload_releases(player_ids)
    ids = Array(player_ids).compact.uniq
    return if ids.empty?

    loaded = TransferRequest.where(player_id: ids, request_type: 'release', status: 'approved').group_by(&:player_id)
    self.approved_releases = (approved_releases || {}).merge(ids.to_h { |id| [id, loaded[id] || []] })
  end

  def self.releases_for(player_id, season_id)
    list = approved_releases&.[](player_id) ||
           TransferRequest.where(player_id:, request_type: 'release', status: 'approved').to_a
    list.select { |r| r.season_id.to_i == season_id.to_i }
  end

  def self.u19_age_class
    self.u19 = { value: AgeClass.find_by(key: 'U19') } if u19.nil?
    u19[:value]
  end
end
