# Fristen und Zeitwerte aus SPO/LZO, gepflegt vom Admin (api#1062).
#
# Gespeichert in `settings.deadlines` (JSONB), nur abweichende Werte. Ohne
# gespeicherten Wert gilt die Vorgabe unten; sie entspricht dem Verhalten vor
# #1062, am Betrieb ändert das Einspielen also nichts.
#
#   Termine (kind :date)      Tag und Monat als "MM-DD", jedes Jahr gleich.
#                             "02-29" ist nicht zulässig: Ende Februar = "02-28".
#   Dauern  (kind :duration)  ganze Zahl > 0 in der festen Einheit des Schlüssels.
#   Wochentag (kind :weekday_time) "W-HH:MM", W = ISO-Wochentag (1 = Montag),
#                             z. B. "3-23:59" für Mittwoch 23:59 Uhr vor dem Spieltag.
#
# Zeit: Die App läuft in UTC (kein config.time_zone). Alle Termine werden in
# deutscher Zeit ausgewertet (`berlin_today`, `berlin_date`), sonst gälte ein
# Antrag am 01.03. um 00:30 Uhr als 28.02.
#
# Das JAHR eines Termins kommt nie aus Date.current, sondern vom Aufrufer, in der
# Regel aus der Saison der betroffenen Lizenz (`deadline_in_season`).
module SettingDeadlines
  extend ActiveSupport::Concern

  # key => Definition. `source` erscheint in Maske und Fehlermeldung.
  # `part` nennt, mit welchem Teil von #1062 bzw. welchem Issue der Wert wirkt;
  # die Maske zeigt alle, auch die, die noch nichts erzwingen.
  DEADLINE_DEFINITIONS = {
    # --- Termine ---------------------------------------------------------
    'transfer_period_start' => { kind: :date, default: '05-01', source: 'SPO § 2',
                                 label: 'Transferperiode: Beginn' },
    'transfer_period_end' => { kind: :date, default: '01-15', source: 'SPO § 2',
                               label: 'Transferperiode: Ende' },
    # Antragsfenster: Beginn der Transferperiode bis Vortag (TransferRequest).
    'transfer_effective_date' => { kind: :date, default: '08-01', source: 'LZO § 7.24.a',
                                   label: 'Transfer zum Saisonbeginn: Vollzug frühestens am ' \
                                          '(Antrag ab Beginn der Transferperiode)' },
    'gf_role_swap_end' => { kind: :date, default: '02-28', source: 'SPO § 2',
                            label: 'Tausch Erst-/Zweitlizenz bis' },
    'second_license_request_end' => { kind: :date, default: '02-28', source: 'LZO § 6.5',
                                      label: 'Zweitlizenz-Antrag bis (#1063)' },
    'license_valid_until' => { kind: :date, default: '07-31', source: 'SPO § 2',
                               label: 'Spielerlizenz gültig bis Saisonwechsel, längstens' },
    'secondary_club_valid_until' => { kind: :date, default: '07-31', source: 'SPO § 2',
                                      label: 'Zweitverein / Freigabe gültig bis Saisonwechsel, längstens' },
    'license_end_fd' => { kind: :date, default: '02-28', source: 'SPO § 2',
                          label: 'Ende der Lizenzierung FD-Spielbetrieb (Antrag bis)' },
    'fd_rounds_license_end' => { kind: :date, default: '02-28', source: 'SPO § 23.16, LZO § 4.13/4.14',
                                 label: 'FD-Runden mit LV-Lizenzen: Antrag bis' },
    'fd_release_end' => { kind: :date, default: '01-15', source: 'LZO § 7',
                          label: 'Freigabe für den FD-Spielbetrieb: Antrag bis' },
    # --- Wochentag und Uhrzeit vor dem Spieltag ---------------------------
    'license_request_cutoff' => { kind: :weekday_time, default: '3-23:59', source: 'LZO § 4.8',
                                  label: 'Antragsschluss vor dem Spieltag (FD-Spielbetrieb; LV in der Verbandsmaske)' },
    'express_request_cutoff' => { kind: :weekday_time, default: '5-12:00', source: 'LZO § 4.8, GBO',
                                  until_game_start: true,
                                  label: 'Express-Antrag bis vor dem Spieltag (FD-Spielbetrieb; LV in der Verbandsmaske)' },
    # --- Dauern ----------------------------------------------------------
    'license_grace_period_hours' => { kind: :duration, unit: :hours, default: 1, source: 'GBO',
                                      label: 'Karenzzeit Lizenzantrag (kostenfrei zurückziehen)' },
    'express_window_days' => { kind: :duration, unit: :days, default: 3, source: 'GBO',
                               label: 'Expressfenster vor dem ersten Spieltag' },
    'gf_role_correction_days' => { kind: :duration, unit: :days, default: 14, source: 'Festlegung SBK (#1061)',
                                   label: 'Korrekturfrist Erst-/Zweitlizenz' },
    'transfer_lock_weeks' => { kind: :duration, unit: :weeks, default: 4, source: 'LZO § 7',
                               label: 'Transfersperrfrist' },
    'transfer_min_desired_days' => { kind: :duration, unit: :days, default: 7, source: 'Festlegung',
                                     label: 'Wunschdatum Transfer mindestens in' },
    'transfer_request_expiry_days' => { kind: :duration, unit: :days, default: 14, source: 'Festlegung',
                                        label: 'Verfall offener Transferanträge' },
    'team_auto_confirm_hours' => { kind: :duration, unit: :hours, default: 48, source: 'Festlegung',
                                   label: 'Automatische Bestätigung des Spieltags durch die Gastmannschaft' },
    'referee_auto_confirm_hours' => { kind: :duration, unit: :hours, default: 48, source: 'Festlegung',
                                      label: 'Automatische Bestätigung des Spieltags durch die Schiris' },
    'referee_incident_report_hours' => { kind: :duration, unit: :hours, default: 24, source: 'SRO',
                                         label: 'Frist für den Vorfallbericht der Schiris' },
    'game_day_scan_hours' => { kind: :duration, unit: :hours, default: 24, source: 'SPO',
                               label: 'Scan der Spieltagsdokumente (nur Hinweis)' }
  }.freeze

  # Entfallen (24.12.2026): beim Speichern verworfen statt als unbekannt abgelehnt.
  REMOVED_DEADLINE_KEYS = %w[transfer_effective_window_start transfer_effective_window_end].freeze

  BERLIN = 'Europe/Berlin'.freeze
  # Wert einer Frist mit `until_game_start`: keine Frist, bis Spielbeginn
  # (leer heißt dagegen Vorgabe).
  UNTIL_GAME_START = 'until_game_start'.freeze

  included do
    before_validation :drop_removed_deadline_keys
    validate :deadlines_valid
  end

  class_methods do
    def deadline_definitions
      DEADLINE_DEFINITIONS
    end

    # Gespeicherter Wert oder Vorgabe. Termine als "MM-DD", Dauern als Integer.
    def deadline(key)
      key = key.to_s
      definition = DEADLINE_DEFINITIONS.fetch(key)
      value = stored_deadlines[key]
      return definition[:default] if value.blank?

      definition[:kind] == :duration ? value.to_i : value.to_s
    end

    # Dauer als ActiveSupport::Duration (z. B. 1.hour, 4.weeks).
    def deadline_duration(key)
      definition = DEADLINE_DEFINITIONS.fetch(key.to_s)
      raise ArgumentError, "#{key} ist kein Zeitraum" unless definition[:kind] == :duration

      deadline(key).public_send(definition[:unit])
    end

    # Termin im angegebenen Kalenderjahr.
    def deadline_date(key, year)
      month, day = deadline(key).split('-').map(&:to_i)
      Date.new(year.to_i, month, day)
    end

    # Termin innerhalb einer Saison (01.08. bis 31.07.): Monate ab August liegen
    # im Startjahr, Januar bis Juli im Folgejahr. Ohne lesbares Saisonjahr nil.
    def deadline_in_season(key, season_id) = month_day_in_season(deadline(key), season_id)

    # Dasselbe für einen Tag "MM-DD" (Fristen der Landesverbände). Der 29.02.
    # fällt außerhalb von Schaltjahren auf den 28.02.
    def month_day_in_season(month_day, season_id)
      return nil unless (start_year = season_start_year(season_id))

      month, day = month_day.split('-').map(&:to_i)
      first = Date.new(month >= 8 ? start_year : start_year + 1, month, 1)
      [first + (day - 1), first.end_of_month].min
    end

    def berlin_zone
      Time.find_zone!(BERLIN)
    end

    def berlin_today
      berlin_zone.today
    end

    # Kalendertag eines Zeitpunkts in deutscher Zeit. Nimmt Time, String
    # (Verlaufseinträge mischen Time.now und iso8601) und Date.
    def berlin_date(value)
      return nil if value.blank?
      return value if value.instance_of?(Date)

      time = value.is_a?(String) ? Time.zone.parse(value) : value
      time&.in_time_zone(BERLIN)&.to_date
    rescue ArgumentError
      nil
    end

    # Liegt ein Kalendertag im Fenster von MM-DD bis MM-DD (über den
    # Jahreswechsel möglich, z. B. 16.01. bis 30.04. oder 01.05. bis 15.01.)?
    def date_in_window?(date, from_key, to_key)
      month_day_in_window?(date.strftime('%m-%d'), deadline(from_key), deadline(to_key))
    end

    def month_day_in_window?(month_day, from, to)
      from <= to ? month_day.between?(from, to) : (month_day >= from || month_day <= to)
    end

    # Sperrfenster für Transferanträge: vom Tag nach dem Ende der Periode bis zum
    # Tag vor ihrem Beginn (Vorgabe 16.01. bis 30.04.). Geprüft nach
    # Kalenderdatum, weil die Periode die Saisongrenze am 01.08. überschreitet.
    def transfer_period_closed?(date = berlin_today)
      !date_in_window?(date, 'transfer_period_start', 'transfer_period_end')
    end

    # Text einer Frist für Meldungen, z. B. "15.01. (SPO § 2)" oder
    # "Mi 23:59 Uhr (LZO § 4.8)".
    def deadline_label(key)
      source = DEADLINE_DEFINITIONS.fetch(key.to_s)[:source]
      return "#{weekday_time_text(key)} (#{source})" if DEADLINE_DEFINITIONS[key.to_s][:kind] == :weekday_time

      month, day = deadline(key).split('-')
      "#{day}.#{month}. (#{source})"
    end

    # Alle Werte für Maske und Frontend.
    def deadlines_overview
      stored = stored_deadlines
      DEADLINE_DEFINITIONS.map do |key, d|
        { key:, kind: d[:kind].to_s, unit: d[:unit]&.to_s, label: d[:label], source: d[:source],
          default: d[:default], value: deadline(key), customized: stored[key].present?,
          until_game_start: d[:until_game_start] || false }
      end
    end

    # Die gespeicherten Abweichungen, immer ein Hash. Ein Setting aus dem Cache,
    # das vor der Migration geladen wurde, kennt die Spalte nicht (bis zu einer
    # Stunde nach dem Deploy): dann gelten die Vorgaben statt eines Fehlers.
    def stored_deadlines
      stored = current&.deadlines
      stored.is_a?(Hash) ? stored : {}
    rescue ActiveModel::MissingAttributeError
      {}
    end
  end

  private

  def drop_removed_deadline_keys
    return unless deadlines.is_a?(Hash) && deadlines.keys.intersect?(REMOVED_DEADLINE_KEYS)

    self.deadlines = deadlines.except(*REMOVED_DEADLINE_KEYS)
  end

  def deadlines_valid
    return unless will_save_change_to_deadlines?
    return errors.add(:deadlines, 'müssen ein Objekt sein') unless deadlines.is_a?(Hash)

    deadlines.each do |key, value|
      definition = DEADLINE_DEFINITIONS[key.to_s]
      next errors.add(:deadlines, "unbekannter Schlüssel #{key}") unless definition
      next if value.blank?

      if definition[:kind] == :date
        errors.add(:deadlines, "#{definition[:label]}: Datum als MM-TT, kein 29.02.") unless valid_month_day?(value)
      elsif definition[:kind] == :weekday_time
        next if definition[:until_game_start] && value.to_s == UNTIL_GAME_START

        unless valid_weekday_time?(value)
          errors.add(:deadlines, "#{definition[:label]}: Wochentag (1–7) und Uhrzeit als W-HH:MM")
        end
      elsif !(value.is_a?(Integer) || value.to_s.match?(/\A\d+\z/)) || value.to_i <= 0
        errors.add(:deadlines, "#{definition[:label]}: ganze Zahl größer 0")
      end
    end
  end

  def valid_weekday_time?(value)
    match = value.to_s.match(/\A([1-7])-(\d{2}):(\d{2})\z/)
    match.present? && match[2].to_i < 24 && match[3].to_i < 60
  end

  def valid_month_day?(value)
    return false unless value.to_s.match?(/\A\d{2}-\d{2}\z/)

    month, day = value.to_s.split('-').map(&:to_i)
    return false if month == 2 && day == 29

    Date.valid_date?(2025, month, day)
  end
end
