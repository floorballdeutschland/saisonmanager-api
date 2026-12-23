# Mails zur Erst-/Zweitlizenz (api#891), verschickt über GfRoleNotifier.
class GfRoleMailer < ApplicationMailer
  ANOMALY_TEXTS = {
    'two_erst' => 'zwei erteilte Erstlizenzen',
    'zweit_without_erst' => 'mehrere erteilte Zweitlizenzen ohne Erstlizenz',
    'zweit_beside_unassigned' => 'eine Zweitlizenz neben einer erteilten Ligalizenz ohne Zuordnung',
    'erst_beside_unassigned' => 'eine Erstlizenz neben einer erteilten Ligalizenz ohne Zuordnung',
    'two_unassigned' => 'zwei erteilte Ligalizenzen ohne Zuordnung'
  }.freeze

  def role_promoted(player, team, recipients)
    @player = player
    @team = team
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
    templated_mail(
      to: recipients,
      placeholders: { player_name: "#{player.first_name} #{player.last_name}", action: details[:action] }
    )
  end

  def role_anomaly(player, anomaly, teams, recipients)
    @player = player
    @anomaly_text = ANOMALY_TEXTS.fetch(anomaly.to_s, anomaly.to_s)
    @teams = teams
    templated_mail(
      to: recipients,
      placeholders: { player_name: "#{player.first_name} #{player.last_name}", anomaly: @anomaly_text }
    )
  end
end
