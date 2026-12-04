# Reiner Lesezugang zu den Overlay-Daten eines Spieltags, eines je Verein
# (feedback#82). Fuer Vereine, die ihre Spiele mit einem eigenen Overlay
# uebertragen, vor allem auswaerts: Das Steuer-Token (GameDayOverlayLink)
# erzeugt nur der Ausrichter, und weitergeben kann er es nicht, ohne die
# Steuerung seiner Einblendungen mit herauszugeben.
#
# Was dieses Token darf, regelt PublicOverlayController: dieselben lesenden
# Endpunkte wie das Steuer-Token, beschraenkt auf die Spiele des Spieltags,
# aber ohne den Steuerzustand des Ausrichters (weder lesen noch schreiben).
#
# Eines je Verein und Spieltag, nicht eines je Spieltag: An einem
# Turnierspieltag spielen mehrere Gaeste, und ein Verein soll das Token eines
# ANDEREN Vereins nicht durch Neuerzeugen entwerten koennen. Innerhalb eines
# Vereins teilen sich alle Zustaendigen das eine Token (siehe
# GameDayOverlayReadLinksController#club).
class GameDayOverlayReadLink < ApplicationRecord
  include GameDayLinkWindow

  belongs_to :game_day
  belongs_to :club
  belongs_to :created_by, class_name: 'User'

  def self.minimum_validity
    GameDayOverlayLink::LIFETIME
  end

  # Dasselbe Fenster wie das Steuer-Token: OBS-Szenen werden oft schon in der
  # Woche vor dem Spieltag eingerichtet.
  def self.lead_time
    GameDayOverlayLink::LEAD_TIME
  end

  # Ein erneutes Erzeugen zieht das alte Token dieses Vereins zurueck, damit
  # sich ein versehentlich weitergegebener Link entwerten laesst.
  def self.generate!(game_day:, club:, created_by:)
    raw_token = SecureRandom.urlsafe_base64(32)
    valid_from, expires_at = window_for([game_day], issued_at: Time.current)

    link = transaction do
      where(game_day:, club:).destroy_all

      create!(
        game_day:, club:, created_by:,
        token_digest: Digest::SHA256.hexdigest(raw_token),
        valid_from:, expires_at:
      )
    end

    [link, raw_token]
  end

  def window_game_days
    [game_day]
  end
end
