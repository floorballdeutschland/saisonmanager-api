require 'test_helper'

class SystemHealthTest < ActiveSupport::TestCase
  setup do
    create(:setting)
    ActionMailer::Base.deliveries.clear
  end

  test 'Ampel richtet sich nach den Schwellen' do
    assert_equal 'ok', SystemHealth.status_for_percent(0)
    assert_equal 'ok', SystemHealth.status_for_percent(SystemHealth::WARNING_PERCENT - 1)
    assert_equal 'warning', SystemHealth.status_for_percent(SystemHealth::WARNING_PERCENT)
    assert_equal 'warning', SystemHealth.status_for_percent(SystemHealth::CRITICAL_PERCENT - 1)
    assert_equal 'critical', SystemHealth.status_for_percent(SystemHealth::CRITICAL_PERCENT)
    assert_equal 'unknown', SystemHealth.status_for_percent(nil)
  end

  test 'Nur eine Verschlechterung gilt als Verschlechterung' do
    assert SystemHealth::DailyCheck.worsened?('ok', 'warning')
    assert SystemHealth::DailyCheck.worsened?('warning', 'critical')
    # Erste Messung überhaupt: unbekannter Vorzustand, Warnung trotzdem sinnvoll.
    assert SystemHealth::DailyCheck.worsened?('unknown', 'critical')

    assert_not SystemHealth::DailyCheck.worsened?('warning', 'warning')
    assert_not SystemHealth::DailyCheck.worsened?('critical', 'warning')
    assert_not SystemHealth::DailyCheck.worsened?('critical', 'ok')
    # Ein fehlgeschlagenes df darf nichts auslösen.
    assert_not SystemHealth::DailyCheck.worsened?('ok', 'unknown')
  end

  test 'Restlaufzeit nur bei vorhandenem Wachstum' do
    assert_nil SystemHealth::Inventory.months_until_full(nil, 1024)
    assert_nil SystemHealth::Inventory.months_until_full(1024, 0)
    assert_nil SystemHealth::Inventory.months_until_full(1024, nil)
    assert_equal 10, SystemHealth::Inventory.months_until_full(10_240, 1024)
  end

  test 'Wachstumstabelle deckt alle Monate ab, auch die ohne Uploads' do
    ActiveStorage::Blob.create_and_upload!(io: StringIO.new('x' * 100), filename: 'a.pdf')

    months = SystemHealth::Inventory.monthly_upload_bytes

    assert_equal SystemHealth::HISTORY_MONTHS, months.size
    assert_equal Date.current.strftime('%Y-%m'), months.last[:month]
    assert_equal 100, months.last[:total_bytes]
    assert_equal 0, months.first[:total_bytes]
  end

  test 'Taeglicher Lauf schreibt den Tageswert und warnt bei neu ueberschrittener Schwelle' do
    stub_disk_percent(SystemHealth::CRITICAL_PERCENT) do
      result = SystemHealth::DailyCheck.run!

      assert_equal 'critical', result[:status]
      assert result[:notified]
      assert_equal 1, ActionMailer::Base.deliveries.size
      assert_equal SystemHealth::CRITICAL_PERCENT,
                   DailyMetric.find_by(metric_key: SystemHealth::DISK_METRIC_KEY, date: Date.current).count
    end
  end

  test 'Gleichbleibende Belegung loest keine zweite Mail aus' do
    DailyMetric.set!(SystemHealth::DISK_METRIC_KEY, SystemHealth::WARNING_PERCENT, Date.current - 1)

    stub_disk_percent(SystemHealth::WARNING_PERCENT) do
      result = SystemHealth::DailyCheck.run!

      assert_equal 'warning', result[:status]
      assert_equal 'warning', result[:previous_status]
      assert_not result[:notified]
      assert_empty ActionMailer::Base.deliveries
    end
  end

  test 'Von warning auf critical warnt erneut' do
    DailyMetric.set!(SystemHealth::DISK_METRIC_KEY, SystemHealth::WARNING_PERCENT, Date.current - 1)

    stub_disk_percent(SystemHealth::CRITICAL_PERCENT) do
      assert SystemHealth::DailyCheck.run![:notified]
      assert_equal 1, ActionMailer::Base.deliveries.size
    end
  end

  test 'Vergleichswert ist die letzte vorliegende Messung, nicht zwingend der Vortag' do
    DailyMetric.set!(SystemHealth::DISK_METRIC_KEY, SystemHealth::CRITICAL_PERCENT, Date.current - 5)

    stub_disk_percent(SystemHealth::CRITICAL_PERCENT) do
      result = SystemHealth::DailyCheck.run!

      # Der Job lief fünf Tage nicht. Die Lücke darf nicht als Verbesserung
      # durchgehen und erneut warnen.
      assert_equal 'critical', result[:previous_status]
      assert_not result[:notified]
    end
  end

  # Der Tageswert ist der Merker dafür, dass gewarnt wurde. Stünde er schon in der
  # Datenbank, während die Mail verloren geht, sähe der nächste Lauf keine
  # Verschlechterung mehr und würde nie nachwarnen.
  test 'Verlorene Warnmail unterdrueckt die Warnung nicht dauerhaft' do
    DailyMetric.set!(SystemHealth::DISK_METRIC_KEY, SystemHealth::WARNING_PERCENT, Date.current - 1)

    stub_disk_percent(SystemHealth::CRITICAL_PERCENT) do
      result = with_failing_delivery { SystemHealth::DailyCheck.run! }

      assert_not result[:notified]
      assert result[:delivery_failed]
      assert_empty ActionMailer::Base.deliveries
      # Kein Tageswert: sonst wäre die Verschlechterung am nächsten Tag verbraucht.
      assert_nil DailyMetric.find_by(metric_key: SystemHealth::DISK_METRIC_KEY, date: Date.current)

      # Nächster Lauf, diesmal mit funktionierendem Versand: Die Warnung wird nachgeholt.
      retry_result = SystemHealth::DailyCheck.run!

      assert retry_result[:notified]
      assert_equal 1, ActionMailer::Base.deliveries.size
    end
  end

  test 'Ein zweiter Lauf am selben Tag schickt dieselbe Mail nicht erneut' do
    DailyMetric.set!(SystemHealth::DISK_METRIC_KEY, SystemHealth::WARNING_PERCENT, Date.current - 1)

    stub_disk_percent(SystemHealth::CRITICAL_PERCENT) do
      assert SystemHealth::DailyCheck.run![:notified]
      assert_not SystemHealth::DailyCheck.run![:notified]
      assert_equal 1, ActionMailer::Base.deliveries.size
    end
  end

  test 'Probelauf schreibt nichts und verschickt nichts' do
    stub_disk_percent(SystemHealth::CRITICAL_PERCENT) do
      result = SystemHealth::DailyCheck.run!(notify: false, record: false)

      assert_not result[:notified]
      assert_empty ActionMailer::Base.deliveries
      assert_nil DailyMetric.find_by(metric_key: SystemHealth::DISK_METRIC_KEY, date: Date.current)
    end
  end

  test 'Ohne lokalen Speicherdienst bleibt der Zustand unbekannt' do
    SystemHealth.stub(:uploads_path, nil) do
      disk = SystemHealth.uploads_disk

      assert_equal 'unknown', disk[:status]
      assert_equal 'no_disk_service', disk[:reason]
    end
  end

  test 'Fehlgeschlagenes df fuehrt nicht zu einer Warnung' do
    SystemHealth.stub(:disk_usage, nil) do
      result = SystemHealth::DailyCheck.run!

      assert_equal 'unknown', result[:status]
      assert_not result[:notified]
      assert_empty ActionMailer::Base.deliveries
    end
  end

  private

  # `df` liefert die echte Belegung der Testmaschine. Für die Schwellenlogik wird
  # nur der Prozentwert ersetzt, die übrige Struktur bleibt echt.
  def stub_disk_percent(percent, &block)
    total = 100 * 1024 * 1024 * 1024
    used = total * percent / 100
    usage = { total_bytes: total, used_bytes: used, free_bytes: total - used, used_percent: percent }

    SystemHealth.stub(:disk_usage, usage, &block)
  end

  # --- Ablauf des Graph-Secrets (api#771) ---------------------------------

  test 'Ampel des Secrets nach Resttagen' do
    assert_equal 'ok', SystemHealth.status_for_secret_days(nil)
    assert_equal 'ok', SystemHealth.status_for_secret_days(31)
    assert_equal 'warning', SystemHealth.status_for_secret_days(30)
    assert_equal 'warning', SystemHealth.status_for_secret_days(8)
    assert_equal 'critical', SystemHealth.status_for_secret_days(7)
    assert_equal 'critical', SystemHealth.status_for_secret_days(0)
    assert_equal 'critical', SystemHealth.status_for_secret_days(-3)
  end

  test 'Ohne Ablaufdatum gibt es beim Secret nichts zu prüfen' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => nil) do
      result = SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1))

      assert_not result[:configured]
      assert_empty ActionMailer::Base.deliveries
      assert_nil DailyMetric.find_by(metric_key: SystemHealth::SECRET_METRIC_KEY)
    end
  end

  test 'Secret: je eine Warnmail bei 30 und bei 7 Tagen, dazwischen keine' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => '2027-03-31') do
      sent = (Date.new(2027, 2, 1)..Date.new(2027, 3, 31)).select do |date|
        SystemHealth::SecretCheck.run!(date: date)[:notified]
      end

      assert_equal [Date.new(2027, 3, 1), Date.new(2027, 3, 24)], sent
      assert_equal 2, ActionMailer::Base.deliveries.size
      mail = ActionMailer::Base.deliveries.last
      assert_equal [SystemHealthMailer::NOTIFY_EMAIL], mail.to
      assert_includes mail.subject, '31.03.2027'
      assert_includes mail.html_part ? mail.html_part.body.decoded : mail.body.decoded, 'GRAPH_SECRET_EXPIRES_ON'
    end
  end

  test 'Secret: die erste Messung warnt sofort, wenn der Ablauf schon nah ist' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => '2027-01-05') do
      result = SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1))

      assert result[:notified]
      assert_equal 'unknown', result[:previous_status]
      assert_equal 4, DailyMetric.find_by(metric_key: SystemHealth::SECRET_METRIC_KEY).count
    end
  end

  test 'Secret: nach einem Wechsel wird der nächste Ablauf wieder gemeldet' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => '2027-01-05') do
      assert SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1))[:notified]
    end
    with_env('GRAPH_SECRET_EXPIRES_ON' => '2028-01-05') do
      assert_not SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 2))[:notified]
      assert SystemHealth::SecretCheck.run!(date: Date.new(2027, 12, 10))[:notified]
    end
  end

  test 'Secret: verlorene Warnmail wird am nächsten Tag nachgeholt' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => '2027-01-20') do
      failing = Object.new
      failing.define_singleton_method(:deliver_now) { raise GraphMail::TransientError, 'Graph nicht erreichbar' }
      result = SystemHealthMailer.stub(:secret_expiry_warning, failing) do
        SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1))
      end

      assert result[:delivery_failed]
      assert_nil DailyMetric.find_by(metric_key: SystemHealth::SECRET_METRIC_KEY)
      assert SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 2))[:notified]
    end
  end

  test 'Secret: Versand über Graph ohne Ablaufdatum ist gelb' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => nil) do
      info = SystemHealth.mail_transport(delivery_method: :graph)

      assert info[:secret_expiry_missing]
      assert_equal 'warning', info[:status]
      assert_not SystemHealth.mail_transport(delivery_method: :smtp)[:secret_expiry_missing]
    end
  end

  test 'Secret: fehlendes Ablaufdatum wird einmal gemeldet, nicht täglich' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => 'kein-datum') do
      results = (Date.new(2027, 1, 1)..Date.new(2027, 1, 5)).map do |date|
        SystemHealth::SecretCheck.run!(date: date, delivery_method: :graph)
      end

      assert(results.all? { |r| r[:missing] })
      assert_equal([true, false, false, false, false], results.map { |r| r[:notified] })
      assert_equal 1, ActionMailer::Base.deliveries.size
      assert_includes ActionMailer::Base.deliveries.last.subject, 'Ablaufdatum des Mail-Secrets fehlt'
    end
  end

  test 'Secret: fehlt das Datum nach einer Messung erneut, wird wieder gemeldet' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => nil) do
      assert SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1), delivery_method: :graph)[:notified]
    end
    with_env('GRAPH_SECRET_EXPIRES_ON' => '2029-01-01') do
      SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 2), delivery_method: :graph)
    end
    with_env('GRAPH_SECRET_EXPIRES_ON' => nil) do
      assert SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 3), delivery_method: :graph)[:notified]
    end
  end

  test 'Secret: verlorene Hinweismail wird am nächsten Tag nachgeholt' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => nil) do
      failing = Object.new
      failing.define_singleton_method(:deliver_now) { raise GraphMail::TransientError, 'Graph nicht erreichbar' }
      result = SystemHealthMailer.stub(:secret_expiry_missing, failing) do
        SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1), delivery_method: :graph)
      end

      assert result[:delivery_failed]
      assert SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 2), delivery_method: :graph)[:notified]
    end
  end

  # DRY_RUN=1 rake system:disk_check: Schriebe die Vorschau den Tageswert, sähe
  # der echte Lauf danach keine Verschlechterung mehr, und die Warnmail käme nie.
  test 'Secret: Vorschau ohne Mail und ohne Tageswert, der echte Lauf warnt danach' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => '2027-01-20') do
      preview = SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1), notify: false, record: false)

      assert_equal 'warning', preview[:status]
      assert_not preview[:notified]
      assert_empty ActionMailer::Base.deliveries
      assert_nil DailyMetric.find_by(metric_key: SystemHealth::SECRET_METRIC_KEY)

      assert SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1))[:notified]
    end
  end

  test 'Secret: Vorschau bei fehlendem Datum ohne Mail und ohne Merker' do
    with_env('GRAPH_SECRET_EXPIRES_ON' => nil) do
      preview = SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1), delivery_method: :graph,
                                               notify: false, record: false)

      assert preview[:missing]
      assert_empty ActionMailer::Base.deliveries
      assert_nil DailyMetric.find_by(metric_key: SystemHealth::SECRET_MISSING_METRIC_KEY)

      assert SystemHealth::SecretCheck.run!(date: Date.new(2027, 1, 1), delivery_method: :graph)[:notified]
    end
  end

  test 'Gesamtzustand ist der schlechtere aus Platte und Secret' do
    assert_equal 'critical', SystemHealth.overall_status({ status: 'ok' }, { status: 'critical' })
    assert_equal 'warning', SystemHealth.overall_status({ status: 'warning' }, { status: 'ok' })
    assert_equal 'unknown', SystemHealth.overall_status({ status: 'unknown' }, { status: 'ok' })
    assert_equal 'warning', SystemHealth.overall_status({ status: 'unknown' }, { status: 'warning' })
  end

  def with_env(values)
    saved = values.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    values.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  # In Produktion ist raise_delivery_errors aktiv, ein SMTP-Aussetzer schlägt bei
  # deliver_now also sofort auf. Genau das wird hier nachgestellt.
  def with_failing_delivery(&block)
    mail = Object.new
    mail.define_singleton_method(:deliver_now) { raise Net::SMTPServerBusy, 'Postfach nicht erreichbar' }

    SystemHealthMailer.stub(:threshold_warning, mail, &block)
  end
end
