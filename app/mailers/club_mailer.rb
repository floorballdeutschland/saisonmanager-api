class ClubMailer < ApplicationMailer
  def game_day_scan_reminder(club, game_day)
    @club = club
    @game_day = game_day
    @games = game_day.games_taking_place.sort_by { |game| game.start_time.to_s }
    @frontend_base_url = FrontendUrl.base

    # I18n.l auf game_day.date (Textspalte) warf hier ArgumentError, bevor die
    # Vorlage überhaupt gerendert wurde – die Mail war nie versendbar.
    date_label = MailerHelper.format_game_day_date(game_day.date)

    templated_mail(
      to: club.notification_emails,
      subject: "Spielbericht-Scans einreichen – Spieltag #{date_label}",
      # Antworten gehen an die SBK des Spielbetriebs der Liga, derselbe
      # Landesverband, der den Scan verlangt (GameDayScanReminder#scan_required?).
      # Vorher stand hier system@saisonmanager.de: Rückfragen und Korrekturen
      # der Vereine kamen nie bei der SBK an (api#1057).
      default_reply_to: StateAssociation.sbk_email_for(game_day.league&.state_association),
      placeholders: { game_day_date: date_label }
    )
  end
end
