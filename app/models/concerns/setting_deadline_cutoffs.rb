# Fristen „Wochentag und Uhrzeit vor dem Spieltag“ (#1062 Teil B, LZO § 4.8):
# Antragsschluss (Vorgabe Mittwoch 23:59 Uhr) und Express-Antrag (Freitag
# 12:00 Uhr). Werte als "W-HH:MM" in SettingDeadlines (kind :weekday_time).
module SettingDeadlineCutoffs
  extend ActiveSupport::Concern

  WEEKDAY_NAMES = %w[Mo Di Mi Do Fr Sa So].freeze

  class_methods do
    # z. B. "Mi 23:59 Uhr"
    def weekday_time_text(key)
      weekday_time_value_text(deadline(key))
    end

    # "3-23:59" → "Mi 23:59 Uhr"
    def weekday_time_value_text(value)
      return 'bis Spielbeginn' if value.to_s == Setting::UNTIL_GAME_START

      weekday, time = value.to_s.split('-')
      "#{WEEKDAY_NAMES[weekday.to_i - 1]} #{time} Uhr"
    end

    # Letzter Zeitpunkt „Wochentag HH:MM“ vor dem Spieltag `date` (deutsche
    # Zeit), z. B. Mittwoch 23:59 Uhr vor einem Spieltag am Samstag. Fällt der
    # Spieltag selbst auf den Wochentag, gilt die Vorwoche.
    def cutoff_before(key, date)
      cutoff_before_value(deadline(key), date)
    end

    # Wie cutoff_before, mit dem Wert ("W-HH:MM") statt des Schlüssels, z. B.
    # aus der Verbandsmaske.
    def cutoff_before_value(value, date)
      return nil if date.blank? || value.blank?

      weekday, time = value.split('-')
      hour, minute = time.split(':').map(&:to_i)
      day = date.to_date - 1
      day -= 1 until day.cwday == weekday.to_i
      berlin_zone.local(day.year, day.month, day.day, hour, minute).end_of_minute
    end
  end
end
