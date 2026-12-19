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
