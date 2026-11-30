# Mails aus dem Abgleich der Erst-/Zweitlizenz-Zuordnung (PlayerGfRoles, #891).
# Verschickt erst nach dem Commit des Spielerprofils.
class GfRoleMailer < ApplicationMailer
  # Lizenzstelle von FD. Über ENV überschreibbar, damit Staging nicht ins
  # Produktiv-Postfach schreibt.
  NOTIFY_EMAIL = ENV.fetch('LICENSE_DOCUMENTS_NOTIFY_EMAIL', 'lizenzdokumente@floorball.de').freeze

  ANOMALY_TEXTS = {
    'mehrere_erstlizenzen' => 'Es bestehen mehrere erteilte Erstlizenzen.',
    'mehrere_zweitlizenzen' => 'Es bestehen mehrere erteilte Zweitlizenzen, aber keine Erstlizenz.',
    'zweitlizenz_neben_lizenz_ohne_zuordnung' =>
      'Neben einer Zweitlizenz besteht eine erteilte Lizenz ohne Zuordnung, aber keine Erstlizenz.'
  }.freeze

  # Eine Zweitlizenz wurde automatisch Erstlizenz, weil die bisherige
  # Erstlizenz nicht mehr gilt (§ 6.1 LZO). An den Verein der Mannschaft und
  # an die Lizenzstelle.
  def promoted(player, license_id)
    license = Array(player.licenses).find { |l| l['id'] == license_id }
    @player = player
    @team = license && Team.find_by(id: license['team_id'])
    return unless @team

    @league = @team.league
    @season = Setting.season_name(license['season_id'])
    club_emails = Array(@team.club&.notification_emails)

    templated_mail(
      to: club_emails.presence || NOTIFY_EMAIL,
      cc: club_emails.present? ? NOTIFY_EMAIL : nil,
      subject: "Zweitlizenz wird Erstlizenz: #{player_name} (#{@team.name})",
      placeholders: placeholders
    )
  end

  # Die Zuordnung ist widersprüchlich und lässt sich nicht automatisch
  # auflösen (§ 6.3 LZO). Welche Lizenz Erstlizenz ist, entscheidet die SBK.
  def anomaly(player, season_id, female, kind)
    @player = player
    @season = Setting.season_name(season_id)
    @competition = female ? 'Damen-Großfeld' : 'Herren-Großfeld'
    @text = ANOMALY_TEXTS.fetch(kind, kind)

    templated_mail(
      to: NOTIFY_EMAIL,
      subject: "Erst-/Zweitlizenz prüfen: #{player_name}",
      placeholders: { player_name:, season: @season, competition: @competition }
    )
  end

  private

  def player_name
    "#{@player.first_name} #{@player.last_name}"
  end

  def placeholders
    { player_name:, team_name: @team.name, league_name: @league&.name, season: @season }
  end
end
