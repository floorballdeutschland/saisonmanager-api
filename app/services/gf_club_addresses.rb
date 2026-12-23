# Adressen der an einem Zweitlizenz- oder Tauschantrag beteiligten Vereine
# (#1063, Festlegung 23.12.2026): Die Anfrage an die Person darf nicht beim
# Verein landen, sonst stimmte er an ihrer Stelle zu.
#
# - Die Kontaktadressen eines Vereins und seiner Mannschaften (laufende und
#   kommende Saison, auch als SG-Partner) sind nie die Adresse der Person; sie
#   werden als Empfänger nicht angenommen. Ein Feld mit mehreren Adressen zählt
#   jede einzeln, `name+zusatz@` zählt wie `name@` (dasselbe Postfach).
# - Adressen von VM- und TM-Konten sperren wir nicht: Oft ist der Elternteil
#   selbst Vereins- oder Teammanager, oder der Spieler verwaltet seinen Verein.
#   Die SBK sieht aber, dass die Adresse zu einem Vereinskonto gehört.
#
# Das schützt vor Versehen und naheliegenden Vereinsadressen; eine private
# Adresse eines Vereinsmitglieds erkennt es nicht.
class GfClubAddresses
  SEPARATORS = /[;,\s]+/

  def initialize(club_ids)
    @club_ids = Array(club_ids).compact.map(&:to_i).uniq
  end

  def self.normalize(email)
    local, domain = email.to_s.strip.downcase.split('@', 2)
    return nil if local.blank? || domain.blank?

    "#{local.split('+', 2).first}@#{domain}"
  end

  def contact?(email)
    key = self.class.normalize(email)
    key.present? && contact_addresses.include?(key)
  end

  # Gehört die Adresse zu einem VM- oder TM-Konto eines beteiligten Vereins?
  # Liest nur Konten mit dieser Adresse (auch ohne Zusatz nach `+`).
  def account?(email)
    keys = [email.to_s.strip.downcase.presence, self.class.normalize(email)].compact.uniq
    return false if keys.empty? || @club_ids.empty?

    User.not_archived.where('lower(trim(email)) IN (?)', keys).any? { |user| club_account?(user) }
  end

  private

  def contact_addresses
    @contact_addresses ||= begin
      raw = Club.where(id: @club_ids).pluck(:contact_email) +
            club_teams.pluck(:contact_email, :feedback_contact_email).flatten
      raw.compact.flat_map { |field| field.split(SEPARATORS) }.filter_map { |m| self.class.normalize(m) }.to_set
    end
  end

  # Mannschaften der Vereine in der laufenden und der kommenden Saison, auch
  # SG-Mannschaften, in denen ein Verein Partner ist.
  def club_teams
    return Team.none if @club_ids.empty?

    current = Setting.current_season_id.to_i
    seasons = League.where(season_id: [current.to_s, (current + 1).to_s]).select(:id)
    Team.where(league_id: seasons)
        .where('club_id IN (:ids) OR (syndicate AND syndicate_clubs && ARRAY[:ids]::integer[])', ids: @club_ids)
  end

  def club_account?(user)
    ph = user.permission_hash
    return true if Array(ph[:vm]).flatten.map(&:to_i).intersect?(@club_ids)

    Array(ph[:tm]).flatten.map(&:to_i).intersect?(club_team_ids)
  end

  def club_team_ids
    @club_team_ids ||= club_teams.pluck(:id)
  end
end
