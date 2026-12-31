require 'test_helper'

# Fristen aus SPO/LZO in den Einstellungen (api#1062).
class SettingDeadlinesTest < ActiveSupport::TestCase
  setup do
    @setting = create(:setting, deadlines: {})
    Setting.flush_current_cache
  end

  test 'ohne gespeicherten Wert gelten die Vorgaben' do
    assert_equal '05-01', Setting.deadline(:transfer_period_start)
    assert_equal '01-15', Setting.deadline(:transfer_period_end)
    assert_equal '02-28', Setting.deadline(:gf_role_swap_end)
    assert_equal '07-31', Setting.deadline(:license_valid_until)
    assert_equal 1.hour, Setting.deadline_duration(:license_grace_period_hours)
    assert_equal 4.weeks, Setting.deadline_duration(:transfer_lock_weeks)
    assert_equal 14, Setting.deadline(:gf_role_correction_days)
  end

  test 'gespeicherter Wert gewinnt' do
    @setting.update!(deadlines: { 'gf_role_swap_end' => '03-15', 'transfer_lock_weeks' => 2 })
    Setting.flush_current_cache
    assert_equal '03-15', Setting.deadline(:gf_role_swap_end)
    assert_equal 2.weeks, Setting.deadline_duration(:transfer_lock_weeks)
    assert_equal 2.weeks, TransferRequest.lock_period
  end

  test 'Validierung: kein 29.02., kein ungültiges Datum, keine Dauer ≤ 0, kein unbekannter Schlüssel' do
    [{ 'gf_role_swap_end' => '02-29' }, { 'gf_role_swap_end' => '13-01' }, { 'gf_role_swap_end' => '2-28' },
     { 'transfer_lock_weeks' => 0 }, { 'transfer_lock_weeks' => -1 }, { 'transfer_lock_weeks' => 'vier' },
     { 'unbekannt' => '01-01' }].each do |wert|
      @setting.deadlines = wert
      assert_not @setting.valid?, "#{wert} sollte ungültig sein"
    end
    @setting.deadlines = { 'gf_role_swap_end' => '02-28', 'transfer_lock_weeks' => '3' }
    assert @setting.valid?
  end

  test 'Termin in der Saison: Monate ab August im Startjahr, sonst im Folgejahr' do
    # Saison 18 = 2025/26 (Factory)
    assert_equal Date.new(2026, 2, 28), Setting.deadline_in_season(:gf_role_swap_end, 18)
    assert_equal Date.new(2026, 7, 31), Setting.deadline_in_season(:license_valid_until, 18)
    @setting.update!(deadlines: { 'gf_role_swap_end' => '10-31' })
    Setting.flush_current_cache
    assert_equal Date.new(2025, 10, 31), Setting.deadline_in_season(:gf_role_swap_end, 18)
    assert_nil Setting.deadline_in_season(:gf_role_swap_end, 99)
  end

  test 'Kalendertag in deutscher Zeit' do
    assert_equal Date.new(2027, 3, 1), Setting.berlin_date(Time.utc(2027, 2, 28, 23, 30))
    assert_equal Date.new(2027, 2, 28), Setting.berlin_date(Time.utc(2027, 2, 28, 22, 30))
    assert_equal Date.new(2027, 3, 1), Setting.berlin_date('2027-02-28T23:30:00Z')
    assert_nil Setting.berlin_date('kaputt')
  end

  test 'Transferperiode als Sperrfenster über den Jahreswechsel' do
    assert_not Setting.transfer_period_closed?(Date.new(2027, 1, 15))
    assert Setting.transfer_period_closed?(Date.new(2027, 1, 16))
    assert Setting.transfer_period_closed?(Date.new(2027, 4, 30))
    assert_not Setting.transfer_period_closed?(Date.new(2027, 5, 1))
    assert_not Setting.transfer_period_closed?(Date.new(2026, 12, 24))
  end

  test 'Freigabe-Ende ist der 31.07. der laufenden Saison, Ende des Tages deutscher Zeit' do
    # Saison 18 = 2025/26 (Factory)
    travel_to Time.zone.local(2026, 3, 1, 12) do
      ende = TransferRequest.secondary_club_valid_until
      assert_equal Time.find_zone('Europe/Berlin').local(2026, 7, 31).end_of_day, ende
    end
  end

  test 'Freigabe zwischen 01.08. und Saisonwechsel endet am nächsten 31.07.' do
    travel_to Time.zone.local(2026, 8, 5, 12) do
      ende = TransferRequest.secondary_club_valid_until
      assert_equal Time.find_zone('Europe/Berlin').local(2027, 7, 31).end_of_day, ende
    end
  end

  test 'Änderungen an den Fristen werden versioniert' do
    assert_difference -> { PaperTrail::Version.where(item_type: 'Setting').count }, 1 do
      @setting.update!(deadlines: { 'gf_role_swap_end' => '03-01' })
    end
  end

  test 'Übersicht nennt alle Schlüssel mit Wert und Vorgabe' do
    @setting.update!(deadlines: { 'express_window_days' => 5 })
    Setting.flush_current_cache
    row = Setting.deadlines_overview.find { |r| r[:key] == 'express_window_days' }
    assert_equal 5, row[:value]
    assert_equal 3, row[:default]
    assert row[:customized]
    assert_equal SettingDeadlines::DEADLINE_DEFINITIONS.size, Setting.deadlines_overview.size
  end

  test 'entfallene Schlüssel des Antragsfensters werden beim Speichern verworfen' do
    @setting.update_columns(deadlines: { 'transfer_effective_window_start' => '05-01',
                                         'transfer_effective_window_end' => '07-31', 'gf_role_swap_end' => '03-15' })
    @setting.reload.update!(deadlines: @setting.deadlines.merge('transfer_lock_weeks' => 2))
    assert_equal({ 'gf_role_swap_end' => '03-15', 'transfer_lock_weeks' => 2 }, @setting.reload.deadlines)
    assert_not(Setting.deadlines_overview.any? { |d| d[:key].start_with?('transfer_effective_window') })
  end

  test 'Antragsfenster Transfer zum Saisonbeginn: Beginn der Transferperiode bis Vortag des Vollzugs' do
    @setting.update!(deadlines: { 'transfer_period_start' => '05-01' })
    Setting.flush_current_cache
    assert_not TransferRequest.season_start_window?(Date.new(2027, 4, 30))
    assert TransferRequest.season_start_window?(Date.new(2027, 5, 1))
    assert TransferRequest.season_start_window?(Date.new(2027, 7, 31))
    assert_not TransferRequest.season_start_window?(Date.new(2027, 8, 1))

    @setting.update!(deadlines: { 'transfer_period_start' => '05-15', 'transfer_effective_date' => '03-01' })
    Setting.flush_current_cache
    assert_not TransferRequest.season_start_window?(Date.new(2027, 5, 14))
    assert TransferRequest.season_start_window?(Date.new(2027, 12, 31)), 'über den Jahreswechsel'
    assert TransferRequest.season_start_window?(Date.new(2028, 2, 28))
    assert_not TransferRequest.season_start_window?(Date.new(2028, 3, 1))

    @setting.update!(deadlines: { 'transfer_effective_date' => '05-01' })
    Setting.flush_current_cache
    assert_not TransferRequest.season_start_window?(Date.new(2027, 6, 1)), 'gleicher Tag: kein Fenster'
  end
end
