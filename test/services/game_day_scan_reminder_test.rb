require 'test_helper'
require_relative '../support/obsolete_series_game'

# Die Erinnerung an fehlende Spielberichtsbogen kommt eine Stunde nach dem
# Abschluss und nur, wenn bis dahin nichts hochgeladen wurde. Vorher ging sie im
# selben Augenblick raus, in dem der letzte Bericht geschlossen wurde -- also
# während der Ausrichter den Bogen noch am Tisch einscannte.
class GameDayScanReminderTest < ActiveSupport::TestCase
  include ObsoleteSeriesGame

  setup do
    # ActiveSupport::TestCase leert den Postausgang nicht selbst, anders als die
    # Integrationstests -- ohne das zaehlen hier die Mails der Vorgaenger mit.
    ActionMailer::Base.deliveries.clear
    create(:setting)
    @sa = create(:state_association, scan_required: true)
    @go = create(:game_operation, state_association_id: @sa.id)
    @league = create(:league, game_operation: @go)
    @club = create(:club, state_association_id: @sa.id, contact_email: 'verein@example.de')
    @game_day = GameDay.create!(league: @league, arena: create(:arena), club: @club,
                                number: 1, date: 1.day.ago.to_date.to_s)
    @game = closed_game(2.hours.ago)
  end

  test 'eine Stunde nach dem Abschluss ohne Scan wird erinnert' do
    assert_equal 1, GameDayScanReminder.notify_due

    mail = ActionMailer::Base.deliveries.last
    assert_equal ['verein@example.de'], mail.to
    assert_includes mail.subject, 'Spielbericht-Scans einreichen'
    assert_not_nil @game_day.reload.scan_reminder_sent_at
  end

  # Die SPO verlangt den Scan binnen 24 Stunden nach Spielbeginn. Frueher stand
  # in der Mail "innerhalb der nächsten Tage" -- das widersprach der Ordnung.
  test 'die Mail nennt die Frist der SPO' do
    GameDayScanReminder.notify_due

    body = ActionMailer::Base.deliveries.last.html_part&.body&.decoded ||
           ActionMailer::Base.deliveries.last.body.decoded
    assert_includes body, 'innerhalb von 24 Stunden nach Spielbeginn'
    assert_not_includes body, 'nächsten Tage'
  end

  # Antworten auf die Erinnerung (Rückfragen, Korrekturen am Spielbericht)
  # landeten in system@ und erreichten die SBK nie (api#1057).
  test 'Antworten gehen an die SBK des Spielbetriebs' do
    @sa.update!(sbk_email: 'sbk@lv.example.de')

    GameDayScanReminder.notify_due

    assert_equal ['sbk@lv.example.de'], ActionMailer::Base.deliveries.last.reply_to
  end

  test 'ohne eigene SBK-Adresse gilt die des Verbunds' do
    verbund = create(:state_association, scan_required: true, sbk_email: 'sbk@verbund.example.de')
    @sa.update!(parent: verbund, sbk_email: nil)

    GameDayScanReminder.notify_due

    assert_equal ['sbk@verbund.example.de'], ActionMailer::Base.deliveries.last.reply_to
  end

  test 'ohne jede SBK-Adresse gehen Antworten an die SBK von Floorball Deutschland' do
    @sa.update!(sbk_email: nil)

    GameDayScanReminder.notify_due

    assert_equal [StateAssociation::SBK_FALLBACK_EMAIL], ActionMailer::Base.deliveries.last.reply_to
  end

  test 'eine gepflegte Mailvorlage behaelt den Vorrang' do
    @sa.update!(sbk_email: 'sbk@lv.example.de')
    EmailTemplate.create!(mailer_class: 'ClubMailer', action_name: 'game_day_scan_reminder', locale: 'de',
                          reply_to_address: 'gepflegt@example.de')

    GameDayScanReminder.notify_due

    assert_equal ['gepflegt@example.de'], ActionMailer::Base.deliveries.last.reply_to
  end

  test 'innerhalb der ersten Stunde wird nicht erinnert' do
    @game.update_columns(match_record_closed_at: 30.minutes.ago)

    assert_equal 0, GameDayScanReminder.notify_due
    assert_nil @game_day.reload.scan_reminder_sent_at
    assert_empty ActionMailer::Base.deliveries
  end

  test 'wer den Bogen hochgeladen hat, bekommt keine Erinnerung' do
    attach_scan(@game)

    assert_equal 0, GameDayScanReminder.notify_due
    assert_empty ActionMailer::Base.deliveries
  end

  test 'fehlt der Scan an einem von zwei Spielen, wird erinnert' do
    zweites = closed_game(2.hours.ago)
    attach_scan(@game)

    assert_equal 1, GameDayScanReminder.notify_due
    assert_not_nil zweites.game_day.reload.scan_reminder_sent_at
  end

  test 'ein noch offener Bericht haelt den Spieltag zurueck' do
    Game.create!(game_day: @game_day, home_team: create(:team, league: @league),
                 guest_team: create(:team, league: @league), game_status: 'open',
                 forfait: 0, overtime: false, legacy: false,
                 events: [], players: { 'home' => [], 'guest' => [] })

    assert_equal 0, GameDayScanReminder.notify_due
  end

  # Ein Spiel einer entschiedenen Serie bekommt nie einen Bericht. Mitgezählt
  # hätte es die Erinnerung für den ganzen Spieltag verhindert (#1010).
  test 'ein entfallendes Serienspiel haelt den Spieltag nicht zurueck' do
    entfaellt = create(:game, game_day: @game_day, start_time: '21:00')
    make_series_obsolete!(entfaellt)

    assert_equal 1, GameDayScanReminder.notify_due
  end

  test 'ein Spieltag nur mit entfallenden Serienspielen erinnert nicht' do
    @game.update_columns(game_status: nil, match_record_closed_at: nil)
    make_series_obsolete!(@game)

    assert_equal 0, GameDayScanReminder.notify_due
  end

  test 'ohne Scan-Pflicht des Verbandes geht keine Erinnerung raus' do
    @sa.update!(scan_required: false)

    assert_equal 0, GameDayScanReminder.notify_due
  end

  test 'ohne Adresse des Ausrichters geht keine Erinnerung raus' do
    @club.update!(contact_email: nil)

    assert_equal 0, GameDayScanReminder.notify_due
    assert_nil @game_day.reload.scan_reminder_sent_at
  end

  test 'erinnert wird nur einmal' do
    assert_equal 1, GameDayScanReminder.notify_due
    assert_equal 0, GameDayScanReminder.notify_due
    assert_equal 1, ActionMailer::Base.deliveries.size
  end

  # Ohne Rückschau schriebe der erste Lauf jeden Verein zu jedem je gespielten
  # Spieltag an: `scan_reminder_sent_at` ist im Bestand ueberall leer.
  test 'alte Spieltage bleiben ausserhalb des Rueckschaufensters' do
    @game.update_columns(match_record_closed_at: (GameDayScanReminder::LOOKBACK + 1.day).ago)

    assert_equal 0, GameDayScanReminder.notify_due
  end

  # Ein Greylisting oder ein kurz nicht erreichbarer Mailserver ist beim
  # naechsten stuendlichen Lauf vorbei. Wuerde der Fehlschlag gestempelt, waere
  # die Erinnerung an einem Zufall verloren.
  test 'ein fehlgeschlagener Versand wird beim naechsten Lauf wiederholt' do
    ClubMailer.stub(:game_day_scan_reminder, ->(*) { raise IOError, 'Mailserver weg' }) do
      assert_equal 0, GameDayScanReminder.notify_due
    end

    @game_day.reload
    assert_nil @game_day.scan_reminder_sent_at
    assert_equal 1, @game_day.scan_reminder_attempts

    assert_equal 1, GameDayScanReminder.notify_due
    assert_not_nil @game_day.reload.scan_reminder_sent_at
  end

  # Eine dauerhaft kaputte Adresse darf den Verein nicht stuendlich in denselben
  # Fehler laufen lassen.
  # Graph (api#771): Die Mail kann angekommen sein, also nicht stündlich erneut.
  test 'unklare Zustellung gilt als verschickt' do
    ClubMailer.stub(:game_day_scan_reminder, ->(*) { raise GraphMail::AmbiguousError, 'unklar' }) do
      assert_equal 0, GameDayScanReminder.notify_due
    end

    assert_not_nil @game_day.reload.scan_reminder_sent_at
    assert_equal 0, @game_day.scan_reminder_attempts.to_i
    assert_equal 0, GameDayScanReminder.notify_due
  end

  test 'nach MAX_ATTEMPTS Fehlversuchen wird aufgegeben' do
    ClubMailer.stub(:game_day_scan_reminder, ->(*) { raise IOError, 'Adresse kaputt' }) do
      GameDayScanReminder::MAX_ATTEMPTS.times { GameDayScanReminder.notify_due }
    end

    @game_day.reload
    assert_equal GameDayScanReminder::MAX_ATTEMPTS, @game_day.scan_reminder_attempts
    assert_not_nil @game_day.scan_reminder_sent_at
    assert_empty ActionMailer::Base.deliveries
  end

  test 'DRY_RUN zaehlt, verschickt aber nichts und markiert nichts' do
    assert_equal 1, GameDayScanReminder.notify_due(dry_run: true)
    assert_empty ActionMailer::Base.deliveries
    assert_nil @game_day.reload.scan_reminder_sent_at
  end

  private

  def closed_game(closed_at)
    Game.create!(
      game_day: @game_day,
      home_team: create(:team, league: @league),
      guest_team: create(:team, league: @league),
      game_status: 'match_record_closed',
      match_record_closed_at: closed_at,
      forfait: 0, overtime: false, legacy: false,
      events: [], players: { 'home' => [], 'guest' => [] }
    )
  end

  def attach_scan(game)
    scan = game.build_game_scan(expires_at: 30.days.from_now)
    scan.scan_file.attach(io: StringIO.new('%PDF-1.4'), filename: 'bogen.pdf', content_type: 'application/pdf')
    scan.save!
  end
end
