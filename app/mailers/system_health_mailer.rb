# Frühwarnung zum Betriebszustand des Servers. Verschickt ausschließlich der
# tägliche Job (lib/tasks/system_health.rake) und nur dann, wenn sich der Zustand
# gegenüber der letzten Messung verschlechtert hat.
class SystemHealthMailer < ApplicationMailer
  # Postfach, das die Warnungen sichtet. Über ENV überschreibbar, damit Staging
  # nicht ins Produktiv-Postfach schreibt.
  NOTIFY_EMAIL = ENV.fetch('SYSTEM_HEALTH_NOTIFY_EMAIL', 'it@floorball.de').freeze

  def threshold_warning(disk)
    @disk = disk
    @thresholds = { warning: SystemHealth::WARNING_PERCENT, critical: SystemHealth::CRITICAL_PERCENT }
    @growth = SystemHealth::Inventory.growth(disk[:free_bytes])

    templated_mail(
      to: NOTIFY_EMAIL,
      placeholders: {
        used_percent: disk[:used_percent].to_s,
        free_space: MailerHelper.format_bytes(disk[:free_bytes]),
        status: disk[:status].to_s
      }
    )
  end

  # Frühwarnung zum Ablauf des Client-Secrets für den Mailversand über
  # Microsoft Graph (SystemHealth::SecretCheck).
  def secret_expiry_warning(info)
    @info = info
    @expires_on = Date.iso8601(info[:secret_expires_on])
    @days_left = info[:secret_days_left]

    templated_mail(
      to: NOTIFY_EMAIL,
      placeholders: {
        days_left: @days_left.to_s,
        expires_on: @expires_on.strftime('%d.%m.%Y')
      }
    )
  end

  # Versand über Graph, aber kein gültiges Ablaufdatum in
  # GRAPH_SECRET_EXPIRES_ON: Die Frühwarnung oben kann dann nicht greifen.
  def secret_expiry_missing(_info)
    templated_mail(to: NOTIFY_EMAIL, placeholders: {})
  end
end
