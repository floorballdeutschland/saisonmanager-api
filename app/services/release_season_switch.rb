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
# Saison einer Freigabe ist die ihres Antrags (Festlegung 23.12.2026).
#
# Offene Freigabeanträge der verlassenen Saison schließt der Wechsel ebenfalls
# (Status „expired“, wie der Fristablauf; Festlegung 23.12.2026). Erteilt nach
# dem Wechsel wären sie sofort abgelaufen. Für die neue Saison beantragt der
# Verein neu.
#
# Nur beim Wechsel nach vorn. Ein Rückwärtswechsel (Korrektur) beendet nichts.
class ReleaseSeasonSwitch
  Result = Struct.new(:closed, :players, :expired_requests, keyword_init: true)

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

  # Offene Freigabeanträge, die zu einer Saison vor der neuen gehören: beantragt
  # bis zum formalen Ende der Saison vor `to_season_id` (31.07., deutsche Zeit).
  def self.open_release_requests(to_season_id)
    to_year = Setting.season_start_year(to_season_id)
    return TransferRequest.none if to_year.nil?

    ende = Setting.deadline_date('secondary_club_valid_until', to_year)
    cutoff = Setting.berlin_zone.local(ende.year, ende.month, ende.day).end_of_day
    TransferRequest.where(request_type: 'release', status: %w[pending_club pending_player pending_lv])
                   .where(created_at: ..cutoff)
  end

  def self.call(from_season_id:, to_season_id:, user_id:, now: Time.current)
    return Result.new(closed: 0, players: 0, expired_requests: 0) unless forward?(from_season_id, to_season_id)

    expired_requests = 0
    open_release_requests(to_season_id).find_each do |request|
      request.expire!
      expired_requests += 1 if request.status == 'expired'
    end

    closed = 0
    players = 0
    candidates(to_season_id).map(&:first).each do |player|
      player.with_lock do
        count = 0
        player.clubs.each do |c|
          next unless closable?(c, to_season_id)

          c['valid_until'] = now
          c['valid_set_by'] = user_id
          count += 1
        end
        next if count.zero?

        player.save!(validate: false)
        closed += count
        players += 1
      end
    end
    Result.new(closed:, players:, expired_requests:)
  end
end
