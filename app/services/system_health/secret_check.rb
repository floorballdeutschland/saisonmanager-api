module SystemHealth
  # Tägliche Frühwarnung zum Ablauf des Client-Secrets für den Mailversand über
  # Microsoft Graph (api#771). Läuft im selben Job wie die Speicherplatz-Prüfung
  # (lib/tasks/system_health.rake), damit auf dem Server kein neuer Cron-Eintrag
  # nötig ist.
  #
  # Läuft das Secret ab, scheitert ab diesem Moment jede Mail. Die Warnung muss
  # also vorher kommen, solange der Versand noch funktioniert: einmal 30 Tage
  # vorher (Stufe „warning“) und einmal 7 Tage vorher (Stufe „critical“).
  #
  # Dasselbe Muster wie DailyCheck: Gewarnt wird nur bei einer Verschlechterung
  # gegenüber der letzten Messung, der Merker ist der mitgeschriebene Tageswert
  # (Resttage unter SECRET_METRIC_KEY). Fällt ein Lauf aus, holt der nächste die
  # Warnung nach. Nach einem Secret-Wechsel steht die Ampel wieder auf „ok“, und
  # der nächste Ablauf wird wieder gemeldet.
  #
  # Sonderfall: Versand über Graph, aber kein gültiges Ablaufdatum in
  # GRAPH_SECRET_EXPIRES_ON. Dann gibt es nichts zu zählen, und ohne Hinweis
  # bliebe die Frühwarnung unbemerkt aus. Gemeldet wird das einmal, Merker ist
  # ein Tageswert unter SECRET_MISSING_METRIC_KEY. Wird danach ein Datum
  # eingetragen und später wieder entfernt, kommt die Meldung erneut.
  module SecretCheck
    class << self
      def run!(notify: true, record: true, date: Date.current, delivery_method: ActionMailer::Base.delivery_method)
        info = SystemHealth.mail_transport(today: date, delivery_method: delivery_method)
        return run_missing!(info, notify: notify, record: record, date: date) if info[:secret_expiry_missing]

        days_left = info[:secret_days_left]
        return { configured: false } if days_left.nil?

        current = info[:status]
        previous = previous_status(upto: date)
        warning_due = notify && DailyCheck.worsened?(previous, current)
        notified = warning_due ? deliver(:secret_expiry_warning, info) : false

        # Wie bei DailyCheck: Ist die Warnmail verloren gegangen, wird der
        # Tageswert nicht geschrieben, der nächste Lauf versucht es erneut.
        DailyMetric.set!(SECRET_METRIC_KEY, days_left, date) if record && (!warning_due || notified)

        {
          configured: true,
          expires_on: info[:secret_expires_on],
          days_left: days_left,
          previous_status: previous,
          status: current,
          warning_due: warning_due,
          notified: notified,
          delivery_failed: warning_due && !notified
        }
      end

      # Ampel der jüngsten Messung bis einschließlich des Tages. Ohne Messung
      # „unknown“: Die erste Messung warnt dann gleich, wenn das Secret schon
      # in den letzten 30 Tagen steht.
      def previous_status(upto: Date.current)
        days = DailyMetric
               .where(metric_key: SECRET_METRIC_KEY)
               .where(date: ..upto)
               .order(date: :desc)
               .limit(1)
               .pick(:count)
        return 'unknown' if days.nil?

        SystemHealth.status_for_secret_days(days)
      end

      private

      def run_missing!(info, notify:, record:, date:)
        warning_due = notify && !missing_already_reported?(date)
        notified = warning_due ? deliver(:secret_expiry_missing, info) : false
        DailyMetric.set!(SECRET_MISSING_METRIC_KEY, 1, date) if record && (!warning_due || notified)

        {
          configured: true,
          missing: true,
          status: info[:status],
          warning_due: warning_due,
          notified: notified,
          delivery_failed: warning_due && !notified
        }
      end

      # Schon gemeldet, wenn der jüngste „fehlt“-Tageswert nicht älter ist als
      # die jüngste Messung mit Datum.
      def missing_already_reported?(date)
        last_missing = DailyMetric.where(metric_key: SECRET_MISSING_METRIC_KEY, date: ..date).maximum(:date)
        return false if last_missing.nil?

        last_measured = DailyMetric.where(metric_key: SECRET_METRIC_KEY, date: ..date).maximum(:date)
        last_measured.nil? || last_missing >= last_measured
      end

      def deliver(action, info)
        SystemHealthMailer.public_send(action, info).deliver_now
        true
      rescue StandardError => e
        Rails.logger.error("SystemHealth-Warnmail zum Graph-Secret fehlgeschlagen: #{e.class}: #{e.message}")
        Sentry.capture_exception(e) if defined?(Sentry)
        false
      end
    end
  end
end
