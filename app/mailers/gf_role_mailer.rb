# Mails zur Erst-/Zweitlizenz (api#891), verschickt über GfRoleNotifier.
class GfRoleMailer < ApplicationMailer
  ANOMALY_TEXTS = {
    'two_erst' => 'zwei erteilte Erstlizenzen',
    'zweit_without_erst' => 'mehrere erteilte Zweitlizenzen ohne Erstlizenz',
    'zweit_beside_unassigned' => 'eine Zweitlizenz neben einer erteilten GF-Lizenz ohne Zuordnung',
    'erst_beside_unassigned' => 'eine Erstlizenz neben einer erteilten GF-Lizenz ohne Zuordnung',
    'two_unassigned' => 'zwei erteilte GF-Lizenzen ohne Zuordnung'
  }.freeze

  def role_promoted(player, team, recipients)
    @player = player
    @team = team
    @profile_url = profile_url(player, team)
    templated_mail(
      to: recipients,
      placeholders: { player_name: "#{player.first_name} #{player.last_name}", team_name: team.name }
    )
  end

  # Korrektur einer Zuordnung oder nachträgliche Kennzeichnung eines Tauschs als
  # Korrektur (#1061).
  def role_corrected(player, details, recipients)
    @player = player
    @details = details
    @profile_url = profile_url(player)
    templated_mail(
      to: recipients,
      placeholders: { player_name: "#{player.first_name} #{player.last_name}", action: details[:action] }
    )
  end

  def role_anomaly(player, anomaly, teams, recipients)
    @player = player
    @anomaly_text = ANOMALY_TEXTS.fetch(anomaly.to_s, anomaly.to_s)
    @teams = teams
    @profile_url = profile_url(player, Array(teams).first)
    templated_mail(
      to: recipients,
      placeholders: { player_name: "#{player.first_name} #{player.last_name}", anomaly: @anomaly_text }
    )
  end

  private

  # Direktlink ins Spielerprofil (Fund 33): über den Heimatverein, sonst den
  # Verein der Mannschaft; ohne Verein die Startseite.
  def profile_url(player, team = nil)
    club_id = player.home_club(Date.current)&.id || team&.club_id
    return FrontendUrl.base unless club_id

    "#{FrontendUrl.base}/verwaltung/vereine/#{club_id}/spieler/#{player.id}/bearbeiten"
  end
end
