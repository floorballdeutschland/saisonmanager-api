# lib/tasks/system_health.rake
#
# Täglicher Job: misst die Belegung des Datenträgers, auf dem die Uploads liegen,
# schreibt den Wert als Tageswert mit (daily_metrics, Kennzahl
# system_disk_used_percent) und schickt eine Mail, wenn eine Schwelle NEU
# überschritten wurde (80 Prozent Warnung, 90 Prozent kritisch).
#
# Der Vergleich läuft gegen die letzte vorliegende Messung, nicht gegen einen
# eigenen Merker: Bleibt die Belegung auf demselben Stand, kommt keine zweite
# Mail; verschlechtert sie sich von warning auf critical, kommt eine weitere.
# Eine Verbesserung löst nichts aus.
#
# Im selben Lauf: Ablauf des Client-Secrets für den Mailversand über Microsoft
# Graph (SystemHealth::SecretCheck, api#771). Warnmail 30 und 7 Tage vor dem
# Ablauf, Tageswert graph_secret_days_left. Fehlt bei Versand über Graph das
# Ablaufdatum, einmal eine Hinweismail (Tageswert graph_secret_expiry_missing).
#
# Aufruf:              rake system:disk_check
# Für Cron (täglich):  30 5 * * * docker exec saisonmanager_rails_api bundle exec rake system:disk_check RAILS_ENV=production
# Vorschau ohne Wirkung: DRY_RUN=1 rake system:disk_check (kein Mailversand, kein Tageswert)

namespace :system do
  desc 'Prüft Speicherplatz und Ablauf des Mail-Secrets, schreibt die Tageswerte mit und warnt per Mail bei neu überschrittener Schwelle. Optional DRY_RUN=1.'
  task disk_check: :environment do
    dry_run = ENV['DRY_RUN'].present?

    # Ein Probelauf schreibt auch den Tageswert nicht mit: Der Wert ist der
    # Vergleichsmaßstab des nächsten echten Laufs und würde dessen Warnung
    # unterdrücken.
    result = SystemHealth::DailyCheck.run!(notify: !dry_run, record: !dry_run)

    percent = result[:used_percent].nil? ? 'unbekannt' : "#{result[:used_percent]} %"
    puts "Belegung: #{percent} (Zustand: #{result[:status]}, vorher: #{result[:previous_status]})"

    if result[:notified]
      puts "Warnmail an #{SystemHealthMailer::NOTIFY_EMAIL} verschickt."
    elsif result[:delivery_failed]
      # Der Tageswert wurde dann bewusst nicht geschrieben, der nächste Lauf holt
      # den Versand nach.
      puts 'Warnmail FEHLGESCHLAGEN (Details im Log und in Sentry). Der nächste Lauf versucht es erneut.'
    elsif dry_run && SystemHealth::DailyCheck.worsened?(result[:previous_status], result[:status])
      puts "[DRY RUN] Es wäre eine Warnmail an #{SystemHealthMailer::NOTIFY_EMAIL} gegangen."
    else
      puts 'Keine Warnmail (kein neu überschrittener Schwellwert).'
    end

    # Ablauf des Graph-Secrets (api#771). Im selben Lauf, damit auf dem Server
    # kein weiterer Cron-Eintrag nötig ist. Ein Fehler hier darf die
    # Speicherplatz-Prüfung oben nicht ungeschehen machen, deshalb eigener
    # rescue.
    begin
      secret = SystemHealth::SecretCheck.run!(notify: !dry_run, record: !dry_run)
      if !secret[:configured]
        puts 'Mail-Secret: Versand nicht über Graph und kein Ablaufdatum gesetzt, nichts zu prüfen.'
      elsif secret[:missing]
        puts 'Mail-Secret: Versand über Graph, aber GRAPH_SECRET_EXPIRES_ON fehlt oder ist ungültig (Zustand: warning).'
        if secret[:notified]
          puts "Hinweismail an #{SystemHealthMailer::NOTIFY_EMAIL} verschickt."
        elsif secret[:delivery_failed]
          puts 'Hinweismail FEHLGESCHLAGEN (Details im Log und in Sentry). Der nächste Lauf versucht es erneut.'
        elsif dry_run
          puts '[DRY RUN] Hinweismail nur, wenn sie nicht schon verschickt wurde.'
        end
      else
        puts "Mail-Secret: gültig bis #{secret[:expires_on]}, noch #{secret[:days_left]} Tage " \
             "(Zustand: #{secret[:status]}, vorher: #{secret[:previous_status]})"
        if secret[:notified]
          puts "Warnmail zum Mail-Secret an #{SystemHealthMailer::NOTIFY_EMAIL} verschickt."
        elsif secret[:delivery_failed]
          puts 'Warnmail zum Mail-Secret FEHLGESCHLAGEN (Details im Log und in Sentry). Der nächste Lauf versucht es erneut.'
        elsif dry_run && SystemHealth::DailyCheck.worsened?(secret[:previous_status], secret[:status])
          puts "[DRY RUN] Es wäre eine Warnmail zum Mail-Secret an #{SystemHealthMailer::NOTIFY_EMAIL} gegangen."
        end
      end
    rescue StandardError => e
      Rails.logger.error("system:disk_check Mail-Secret: #{e.class}: #{e.message}")
      Sentry.capture_exception(e) if defined?(Sentry)
      puts "Mail-Secret: Prüfung fehlgeschlagen (#{e.class})."
    end
  end
end
