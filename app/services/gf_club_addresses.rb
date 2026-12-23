# Adressen der an einem Zweitlizenz- oder Tauschantrag beteiligten Vereine
# (#1063, Festlegung 23.12.2026): Die Anfrage an die Person darf nicht beim
# Verein landen, sonst stimmte er an ihrer Stelle zu.
#
# - Die Kontaktadresse eines Vereins ist nie die Adresse der Person; sie wird
#   als Empfänger nicht angenommen.
# - Adressen von VM- und TM-Konten sperren wir nicht: Oft ist der Elternteil
#   selbst Vereins- oder Teammanager, oder der Spieler verwaltet seinen Verein.
#   Die SBK sieht aber, dass die Adresse zu einem Vereinskonto gehört.
class GfClubAddresses
  def initialize(club_ids)
    @club_ids = Array(club_ids).compact.map(&:to_i).uniq
  end

  def contact?(email)
    key = normalize(email)
    key.present? && contact_addresses.include?(key)
  end

  # Nur die Konten mit genau dieser Adresse lesen, nicht alle VM/TM-Konten.
  def account?(email)
    key = normalize(email)
    return false if key.blank? || @club_ids.empty?

    User.not_archived.where('lower(trim(email)) = ?', key).any? { |user| club_account?(user) }
  end

  private

  def normalize(email)
    email.to_s.strip.downcase.presence
  end

  def contact_addresses
    @contact_addresses ||= Club.where(id: @club_ids).pluck(:contact_email).filter_map { |m| normalize(m) }.to_set
  end

  def club_account?(user)
    ph = user.permission_hash
    return true if Array(ph[:vm]).flatten.map(&:to_i).intersect?(@club_ids)

    Array(ph[:tm]).flatten.map(&:to_i).intersect?(club_team_ids)
  end

  def club_team_ids
    @club_team_ids ||= Team.where(club_id: @club_ids, league_id: League.current_season.select(:id)).pluck(:id)
  end
end
