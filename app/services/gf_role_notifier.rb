# Mails des Abgleichs der Erst-/Zweitlizenz (api#891 Abschnitt 1):
#
#   - Umwandlung (Zweit- wird Erstlizenz): an den Verein der Mannschaft der
#     umgewandelten Lizenz, an lizenzdokumente@ nur bei FD-Beteiligung.
#   - Widerspruch: an die SBK des zuständigen Spielbetriebs, bei FD-Beteiligung
#     an lizenzdokumente@.
#
# FD-Beteiligung: eine der Lizenzen des Wettbewerbs liegt in einer Liga des
# FD-Spielbetriebs (`national`). Verschickt wird nach dem Commit und nur, wenn
# GfRoleReconciliation.mails? (Nutzeranfrage, nicht unterdrückt, eingeschaltet).
class GfRoleNotifier
  def self.license_documents_email
    ENV.fetch('LICENSE_DOCUMENTS_NOTIFY_EMAIL', 'lizenzdokumente@floorball.de')
  end

  def self.deliver(player, notifications)
    return unless GfRoleReconciliation.mails?

    notifications.each do |n|
      case n[:kind]
      when :promoted then deliver_promoted(player, n)
      when :anomaly then deliver_anomaly(player, n)
      end
    end
  rescue StandardError => e
    # Eine Mail darf den bereits gespeicherten Abgleich nicht nachträglich zu
    # einem Fehler machen.
    Rails.logger.error("GfRoleNotifier: #{e.class}: #{e.message}")
    Sentry.capture_exception(e) if defined?(Sentry)
  end

  # Korrektur oder nachträgliche Kennzeichnung (#1061), nach dem Commit. An
  # lizenzdokumente@, wenn FD beteiligt ist, sonst an die SBK des zuständigen
  # Spielbetriebs, wenn sie nicht selbst gehandelt hat.
  def self.deliver_correction(player, note, actor_ph:, actor:)
    return unless note && GfRoleReconciliation.mails?

    pair = note[:pair]
    authority = GfRoleAuthority.for_pair(pair)
    to = []
    if fd_involved?(player, pair.season_id, pair.female)
      to << license_documents_email
    else
      sbk = Array(actor_ph[:sbk]).flatten.map(&:to_i)
      acted_self = actor_ph[:admin].blank? && (sbk.include?(0) || sbk.include?(authority&.game_operation_id.to_i))
      to << authority&.game_operation&.state_association&.effective_sbk_email unless acted_self
    end
    to = to.compact_blank.uniq
    return if to.empty?

    GfRoleMailer.role_corrected(player, correction_details(player, note, actor), to).deliver_later
  rescue StandardError => e
    Rails.logger.error("GfRoleNotifier: #{e.class}: #{e.message}")
    Sentry.capture_exception(e) if defined?(Sentry)
  end

  def self.correction_details(player, note, actor)
    pair = note[:pair]
    event = note[:event]
    label = lambda do |license_id|
      team = player.gf_team_of(player.license_by_id(license_id) || {})
      team ? "#{team.name}#{" (#{team.league.name})" if team.league}" : '–'
    end
    after = [label.call(pair.erst_license_id), label.call(pair.zweit_license_id)]
    corrected = note[:kind] == :correction
    {
      action: corrected ? 'korrigiert' : 'Tausch als Korrektur gekennzeichnet',
      competition: pair.female ? 'Damen' : 'Herren',
      before_erst: corrected ? after[1] : after[0], before_zweit: corrected ? after[0] : after[1],
      after_erst: after[0], after_zweit: after[1],
      by: [actor&.first_name, actor&.last_name].compact_blank.join(' ').presence || actor&.user_name,
      at: Time.current.in_time_zone('Europe/Berlin').strftime('%d.%m.%Y %H:%M'),
      reason: corrected ? event.reason : event.reclassified_reason
    }
  end

  def self.competition_licenses(player, season_id, female)
    player.gf_league_licenses(season_id, female, statuses: License::NAMES.keys)
  end

  def self.fd_involved?(player, season_id, female)
    competition_licenses(player, season_id, female).any? do |l|
      player.gf_league_of(l)&.game_operation&.national
    end
  end

  def self.deliver_promoted(player, note)
    team = Team.find_by(id: note[:team_id])
    return unless team

    to = Array(team.club&.notification_emails).compact_blank
    to << license_documents_email if fd_involved?(player, note[:season_id], note[:female])
    return if to.empty?

    GfRoleMailer.role_promoted(player, team, to.uniq).deliver_later
  end

  def self.deliver_anomaly(player, note)
    approved = player.gf_league_licenses(note[:season_id], note[:female])
    teams = approved.filter_map { |l| player.gf_team_of(l) }
    authority = teams.size >= 2 ? GfRoleAuthority.for_teams(teams[0], teams[1]) : nil
    go = authority&.game_operation || teams.first&.league&.game_operation

    to = []
    to << go&.state_association&.effective_sbk_email
    to << license_documents_email if fd_involved?(player, note[:season_id], note[:female])
    to = to.compact_blank.uniq
    return if to.empty?

    GfRoleMailer.role_anomaly(player, note[:anomaly], teams, to).deliver_later
  end
end
