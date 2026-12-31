# Antragsschluss und Express-Schluss vor dem Spieltag (LZO § 4.8, #1062 Teil B).
#
# Woher die Regeln kommen:
# - Ligen des FD-Spielbetriebs: Fristen `license_request_cutoff` (Vorgabe
#   Mittwoch 23:59 Uhr) und `express_request_cutoff` (Freitag 12:00 Uhr).
# - Ligen eines Landesverbands: dessen Werte aus der Verbandsmaske, vererbt im
#   Verbund. Antragsschluss leer = keiner. Express-Schluss leer = bis
#   Spielbeginn, sonst Wochentag-Uhrzeit vor dem Spieltag oder Stunden vor
#   Spielbeginn ("24h").
#
# Der Antragsschluss ist nur ein Hinweis (ein späterer Antrag gilt erst ab dem
# folgenden Spieltag). Ein Expressantrag nach dem Express-Schluss wird
# abgewiesen; als normaler Antrag geht er weiter.
class LicenseRequestCutoffs
  WEEKDAY_TIME = /\A[1-7]-([01]\d|2[0-3]):[0-5]\d\z/
  HOURS = /\A(\d{1,3})h\z/
  EXPRESS_FORMAT = /\A(?:[1-7]-([01]\d|2[0-3]):[0-5]\d|\d{1,3}h)\z/

  Rules = Struct.new(:request, :express, keyword_init: true)

  # Regeln für die Liga oder nil (keine Liga / kein Spielbetrieb).
  def self.rules(league)
    go = league&.game_operation
    return nil unless go

    if go.national?
      express = Setting.deadline('express_request_cutoff')
      # „bis Spielbeginn“ auch im FD-Spielbetrieb (Festlegung 23.12.2026).
      Rules.new(request: Setting.deadline('license_request_cutoff'),
                express: express == Setting::UNTIL_GAME_START ? nil : express)
    else
      sa = go.state_association
      Rules.new(request: sa&.effective_license_request_cutoff, express: sa&.effective_express_request_cutoff)
    end
  end

  # Antragsschluss für den Spieltag `date` oder nil, wenn keiner gilt.
  def self.request_cutoff(rules, date)
    rules&.request && Setting.cutoff_before_value(rules.request, date)
  end

  # Express-Schluss für ein Spiel am Tag `date` mit Anstoß `start`. Fehlt die
  # Uhrzeit, gilt „bis Spielbeginn“ bis zum Ende des Spieltags (sonst wäre am
  # Spieltag selbst schon alles zu spät), die Stundenregel ab Beginn des
  # Spieltags.
  #
  # Nie vor dem Antragsschluss (Festlegung 23.12.2026): Bei einem Spiel am
  # Donnerstag oder Freitag fiele „Freitag 12:00 vor dem Spieltag“ sonst in die
  # Vorwoche, vor den normalen Antragsschluss.
  def self.express_cutoff(rules, date, start)
    value = rules&.express
    day = date && Setting.berlin_zone.local(date.year, date.month, date.day)
    return start || day&.end_of_day if value.blank?

    start ||= day

    hours = value[HOURS, 1]
    cutoff = hours ? start && (start - hours.to_i.hours) : Setting.cutoff_before_value(value, date)
    [cutoff, request_cutoff(rules, date)].compact.max
  end

  # "Mi 23:59 Uhr", "24 Stunden vor Spielbeginn" oder "bis Spielbeginn".
  def self.express_text(rules)
    value = rules&.express
    return 'bis Spielbeginn' if value.blank?

    hours = value[HOURS, 1]
    return "#{hours} Stunden vor Spielbeginn" if hours

    Setting.weekday_time_value_text(value)
  end

  # Nächstes Spiel der Mannschaft, das noch nicht begonnen hat:
  # { date:, start: } (start nil ohne Uhrzeit) oder nil.
  def self.next_game(team, now: Time.current)
    return nil unless team

    today = now.in_time_zone(SettingDeadlines::BERLIN).to_date
    rows = Game.joins(:game_day)
               .where('games.home_team_id = :t OR games.guest_team_id = :t', t: team.id)
               .where('game_days.date >= ?', today.iso8601)
               .pluck('game_days.date', 'games.start_time')
    rows.filter_map { |raw_date, time| game_moment(raw_date, time) }
        .select { |g| g[:start] ? g[:start] > now : g[:date] >= today }
        .min_by { |g| g[:start] || g[:date].in_time_zone(SettingDeadlines::BERLIN) }
  end

  # Frühester Anstoß der Mannschaft am Tag `date` oder nil.
  def self.first_start_on(team, date)
    return nil unless team && date

    Game.joins(:game_day)
        .where('games.home_team_id = :t OR games.guest_team_id = :t', t: team.id)
        .where(game_days: { date: date.iso8601 })
        .pluck('game_days.date', 'games.start_time')
        .filter_map { |raw_date, time| game_moment(raw_date, time)&.dig(:start) }
        .min
  end

  def self.game_moment(raw_date, time)
    date = Date.parse(raw_date.to_s)
    start = (Setting.berlin_zone.parse("#{date.iso8601} #{time}") if time.to_s =~ /\A\d{1,2}:\d{2}/)
    { date:, start: }
  rescue ArgumentError, TypeError
    nil
  end
  private_class_method :game_moment
end
