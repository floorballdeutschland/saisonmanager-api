# Beendet beim Saisonwechsel die Freigaben der verlassenen Saison (api#1062).
#
# Freigaben gelten bis zum Saisonwechsel, formal bis 31.07. (SPO § 2). Der Wechsel
# wird von Hand ausgeführt und liegt mal davor, mal danach:
#
#   - Wechsel vor dem 31.07.: Die Freigaben der alten Saison enden mit dem Wechsel,
#     nicht erst am 31.07.
#   - Wechsel nach dem 31.07.: Die Freigaben liefen bis jetzt über
#     `Player.effective_valid_until` weiter und enden ebenfalls mit dem Wechsel.
#
# In beiden Fällen wird `valid_until` auf den Zeitpunkt des Wechsels gesetzt. Damit
# weicht es vom formalen Ende ab, und die Freigabe gilt auch dann nicht wieder, wenn
# der Wechsel zurückgedreht wird.
#
# Betroffen sind nur Freigaben mit Saisonbezug (Player::RELEASE_SEASON_KEY), deren
# Saison vor der neuen liegt und die noch nicht vorzeitig beendet wurden. Die
# Saison einer Freigabe ist die beim Antrag laufende (`season_id` des Antrags),
# bei der direkten Zuweisung die laufende; maßgeblich ist der Wechsel, nicht
# der Kalendertag (Festlegung 23.12.2026).
#
# Offene Freigabeanträge der verlassenen Saison schließt der Wechsel ebenfalls
# (Status „expired“, wie der Fristablauf). Für die neue Saison beantragt der
# Verein neu.
#
# Lizenzen an Mannschaften der neuen Saison, die auf einer so beendeten
# Freigabe beruhen (etwa im August vor dem Wechsel beantragt), entwertet der
# Wechsel wie der Widerruf einer Freigabe (TransferRequest#revoke_release!):
# „zurückgezogen“, außer die Mannschaft ist eine SG mit dem Stammverein
# (Festlegung 23.12.2026). Die Vorschau zählt sie.
#
# Nur beim Wechsel nach vorn. Ein Rückwärtswechsel (Korrektur) beendet nichts.
class ReleaseSeasonSwitch
  Result = Struct.new(:closed, :players, :expired_requests, :withdrawn_licenses, keyword_init: true)

  def self.forward?(from_season_id, to_season_id)
    from_year = Setting.season_start_year(from_season_id)
    to_year = Setting.season_start_year(to_season_id)
    return to_year > from_year if from_year && to_year

    to_season_id.to_i > from_season_id.to_i
  end

  # Die Einträge, die der Wechsel beenden würde, je Spieler. Lesend, für den
  # Probelauf der Oberfläche und für call.
  def self.candidates(to_season_id)
    Player.where("jsonb_path_exists(players.clubs, '$[*] ? (exists(@.#{Player::RELEASE_SEASON_KEY}))')")
          .find_each.filter_map do |player|
      entries = Array(player.clubs).select { |c| closable?(c, to_season_id) }
      [player, entries] if entries.any?
    end
  end

  def self.closable?(entry, to_season_id)
    return false unless entry.is_a?(Hash)
    return false unless ActiveModel::Type::Boolean.new.cast(entry['home_club']) == false

    season_id = entry[Player::RELEASE_SEASON_KEY]
    formal = entry[Player::RELEASE_FORMAL_END_KEY]
    return false if season_id.blank? || formal.blank? || entry['valid_until'].blank?
    return false unless season_id.to_i < to_season_id.to_i

    # Noch nicht vorzeitig beendet: valid_until steht unverändert auf dem
    # formalen Ende.
    Player._membership_time(entry['valid_until']).to_i == Player._membership_time(formal).to_i
  rescue ArgumentError, TypeError
    false
  end

  # Offene Freigabeanträge einer Saison vor der neuen. Maßgeblich ist die beim
  # Antrag laufende Saison (`season_id`, bei der Anlage gestempelt), nicht der
  # Kalendertag: Der Wechsel wird von Hand mal vor, mal nach dem 31.07.
  # ausgeführt, und alles, was dann noch offen ist, gehört zur alten Saison
  # (Festlegung 23.12.2026).
  def self.open_release_requests(to_season_id)
    TransferRequest.where(request_type: 'release', status: %w[pending_club pending_player pending_lv])
                   .where(season_id: ...to_season_id.to_i)
  end

  def self.call(from_season_id:, to_season_id:, user_id:, now: Time.current)
    return Result.new(closed: 0, players: 0, expired_requests: 0, withdrawn_licenses: 0) unless
      forward?(from_season_id, to_season_id)

    expired_requests = 0
    open_release_requests(to_season_id).find_each do |request|
      request.expire!
      expired_requests += 1 if request.status == 'expired'
    end

    closed = 0
    players = 0
    withdrawn = 0
    candidates(to_season_id).map(&:first).each do |player|
      player.with_lock do
        entries = player.clubs.select { |c| closable?(c, to_season_id) }
        next if entries.empty?

        dependent_licenses(player, entries, to_season_id).each do |license|
          (license['history'] ||= []) << { 'license_status_id' => License::WITHDRAWN, 'created_by' => user_id,
                                  'reason' => 'Freigabe mit dem Saisonwechsel beendet', 'created_at' => now.iso8601 }
          withdrawn += 1
        end
        entries.each do |c|
          c['valid_until'] = now
          c['valid_set_by'] = user_id
        end
        player.save!(validate: false)
        closed += entries.size
        players += 1
      end
    end
    Result.new(closed:, players:, expired_requests:, withdrawn_licenses: withdrawn)
  end

  # Aktive Lizenzen (erteilt oder beantragt) an Mannschaften ab der neuen
  # Saison, deren Verein eine der beendeten Freigaben ist; nicht bei einer SG,
  # an der der Stammverein beteiligt ist.
  def self.dependent_licenses(player, entries, to_season_id)
    club_ids = entries.filter_map { |c| c['club_id']&.to_i }.to_set
    return [] if club_ids.empty?

    home_id = player.home_club_entry&.dig('club_id')&.to_i
    teams = Team.where(id: Array(player.licenses).filter_map { |l| l.is_a?(Hash) && l['team_id'] }).index_by(&:id)
    Array(player.licenses).select do |license|
      next false unless license.is_a?(Hash) && license['season_id'].to_i >= to_season_id.to_i
      next false unless License::ACTIVE_STATUSES.include?(LicenseEffectiveStatus.base_status_id(license))

      team = teams[license['team_id'].to_i]
      team && club_ids.include?(team.club_id) && !(home_id && team.all_club_ids.include?(home_id))
    end
  end
end
