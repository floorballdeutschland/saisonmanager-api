# Link zum Kalibrieren und Auswählen der Highlights eines Tablet-Spiels
# (fe#560), verschickt von TabletHighlightLinks, sobald die Aufzeichnung fertig
# ist.
#
# `fallback`: Niemand hat den Link am Tablet angefordert, er geht ersatzweise
# an das Konto, mit dem am Tablet erfasst wurde (direkt angemeldet oder als
# Aussteller des Spielsekretariats-Links). Nur der Text sagt das.
#
# `escalation`: Spiel im FD-Spielbetrieb, 24 Stunden nach dem ersten Link war noch nicht kalibriert, der
# Link geht an den Bundesligarat (TabletHighlightLinks::ESCALATION_EMAIL).
# Auch hier unterscheidet sich nur der Text. `link_sent_before`: Vorher ging
# ein Link an den Verein oder die Tablet-Konten; ohne hat ihn sonst niemand.
#
# Bewusst `mail` statt `templated_mail`, wie TabletFeedbackMailer: Der Link ist
# der ganze Inhalt, eine gepflegte Vorlage ohne ihn liesse die Mail nutzlos
# werden.
class TabletHighlightMailer < ApplicationMailer
  def calibration_link(game, recipient, token, expires_at, fallback: false, escalation: false,
                       link_sent_before: true)
    @game = game
    @fallback = fallback
    @escalation = escalation
    @link_sent_before = link_sent_before
    @url = "#{FrontendUrl.base}/highlights/bearbeiten?token=#{CGI.escape(token)}"
    @expires_at = expires_at

    mail(
      to: recipient,
      subject: "Kalibrierung erforderlich: Spiel #{game.game_number}, #{game.home_team_name} gegen #{game.guest_team_name}"
    )
  end
end
