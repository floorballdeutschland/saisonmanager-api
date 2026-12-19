require 'test_helper'

# Eskalation des Highlight-Links: Ist die Übertragung 24 Stunden nach dem
# ersten Link noch nicht kalibriert, bekommt der Bundesligarat einen eigenen
# Link, je Übertragung höchstens einmal.
class TabletHighlightLinksEscalationTest < ActiveSupport::TestCase
  setup do
    ActionMailer::Base.deliveries.clear
    create(:setting)
    @start = Time.zone.parse('2026-10-11 17:50:00')
    @versand = Time.zone.parse('2026-10-11 23:00:00')
    @fd = create(:game_operation, :national)
    @game_day = create(:game_day, club: create(:club), league: create(:league, game_operation: @fd))
    @game = create(:game, game_day: @game_day, ended: true, tablet_capture_at: @start,
                          live_stream_link: 'https://www.youtube.com/watch?v=vid-1')
    @broadcast = StreamBroadcast.create!(broadcast_id: 'vid-1', game: @game, actual_start_at: @start,
                                         vod_duration_seconds: 7200)
    TabletHighlightRequest.create!(game: @game, email: 'kamera@verein.de')
    lauf(now: @versand)
    assert_equal ['kamera@verein.de'], empfaenger
    ActionMailer::Base.deliveries.clear
  end

  def lauf(now:, dry_run: false)
    TabletHighlightLinks.new(now: now, dry_run: dry_run).run
  end

  def empfaenger
    ActionMailer::Base.deliveries.flat_map(&:to)
  end

  def mailtext(mail)
    mail.html_part ? mail.html_part.body.to_s : mail.body.to_s
  end

  test 'vor Ablauf von 24 Stunden geht nichts an den Bundesligarat' do
    lauf(now: @versand + 23.hours + 59.minutes)

    assert_empty ActionMailer::Base.deliveries
    assert_nil @broadcast.reload.highlight_escalated_at
  end

  test 'nach 24 Stunden ohne Kalibrierung geht ein eigener Link an den Bundesligarat' do
    jetzt = @versand + 24.hours
    ergebnis = lauf(now: jetzt)

    assert_equal ['bundesligarat@floorball.de'], empfaenger
    assert_equal [@game.id], ergebnis.sent
    anfrage = TabletHighlightRequest.find_by!(game: @game, escalation: true)
    assert_nil anfrage.email, 'Adresse nach dem Versand gelöscht wie bei jeder Anfrage'
    assert_not anfrage.expired?(jetzt)
    assert_equal jetzt.to_i, @broadcast.reload.highlight_escalated_at.to_i

    text = mailtext(ActionMailer::Base.deliveries.first)
    assert_match(/vor mehr als 24 Stunden an den Verein/, text)
    assert_match(/Diese Mail geht an den Bundesligarat/, text)
    assert_no_match(/wurde für diese Adresse der Link zum Bearbeiten angefordert/, text)
  end

  test 'nichts für Spiele eines Landesverbands-Spielbetriebs' do
    @game_day.league.update!(game_operation: create(:game_operation))

    lauf(now: @versand + 24.hours)

    assert_empty ActionMailer::Base.deliveries
    assert_nil @broadcast.reload.highlight_escalated_at
  end

  test 'der Link des Ausrichters bleibt gültig' do
    ausrichter = TabletHighlightRequest.find_by!(game: @game, escalation: false)

    lauf(now: @versand + 25.hours)

    assert_not ausrichter.reload.expired?(@versand + 25.hours)
  end

  test 'höchstens einmal je Übertragung' do
    lauf(now: @versand + 24.hours)
    lauf(now: @versand + 24.hours + 5.minutes)
    TabletHighlightRequest.where(escalation: true).delete_all
    lauf(now: @versand + 3.days)

    assert_equal ['bundesligarat@floorball.de'], empfaenger
  end

  test 'nichts, wenn inzwischen kalibriert ist' do
    @broadcast.update!(offset_seconds: 20, calibrated_at: @versand + 2.hours, calibrated_via: 'link')

    lauf(now: @versand + 24.hours)

    assert_empty ActionMailer::Base.deliveries
    assert_not TabletHighlightRequest.exists?(escalation: true)
  end

  test 'nichts für alte Spiele' do
    lauf(now: @start + TabletHighlightRequest::PENDING_MAX_AGE + 1.day)

    assert_empty ActionMailer::Base.deliveries
    assert_nil @broadcast.reload.highlight_escalated_at
  end

  test 'Frist ab dem ersten Link, eine spätere Anforderung verlängert sie nicht' do
    TabletHighlightRequest.create!(game: @game, email: 'zweiter@verein.de')
    lauf(now: @versand + 20.hours)
    ActionMailer::Base.deliveries.clear

    lauf(now: @versand + 24.hours)

    assert_equal ['bundesligarat@floorball.de'], empfaenger
  end

  test 'Ersatzweg ohne Empfänger: Frist ab der Prüfung, Mail sagt, dass sonst niemand den Link hat' do
    TabletHighlightRequest.delete_all
    @broadcast.update_columns(highlight_fallback_at: @versand)

    lauf(now: @versand + 23.hours)
    assert_empty ActionMailer::Base.deliveries

    lauf(now: @versand + 24.hours)
    assert_equal ['bundesligarat@floorball.de'], empfaenger
    assert_match(/außer euch hat niemand einen Link/, mailtext(ActionMailer::Base.deliveries.first))
  end

  test 'Ersatzweg an ein Tablet-Konto: Frist ab dessen Link' do
    TabletHighlightRequest.delete_all
    erfasser = create(:user, email: 'tablet@verein.de')
    GameShot.create!(game: @game, client_uuid: 'm1', kind: 'mark', period: 1, tapped_at: @start + 1.minute,
                     created_by: erfasser.id)
    lauf(now: @versand)
    assert_equal ['tablet@verein.de'], empfaenger
    ActionMailer::Base.deliveries.clear

    lauf(now: @versand + 24.hours)

    assert_equal ['bundesligarat@floorball.de'], empfaenger
    assert_match(/vor mehr als 24 Stunden an den Verein/, mailtext(ActionMailer::Base.deliveries.first))
  end

  test 'Versandfehler: Eskalation bleibt offen und geht im nächsten Lauf genau einmal raus' do
    ergebnis = TabletHighlightMailer.stub(:calibration_link, ->(*, **) { raise 'SMTP weg' }) do
      lauf(now: @versand + 24.hours)
    end
    assert_match(/Eskalation an den Bundesligarat\), Versuch 1/, ergebnis.probleme.join)
    assert_not_nil @broadcast.reload.highlight_escalated_at
    assert_nil TabletHighlightRequest.find_by!(game: @game, escalation: true).sent_at

    lauf(now: @versand + 24.hours + 5.minutes)

    assert_equal ['bundesligarat@floorball.de'], empfaenger
    assert_equal 1, TabletHighlightRequest.where(game: @game, escalation: true).count
  end

  test 'Fehler beim Anlegen: gemeldet, Vermerk zurückgerollt, nächster Lauf versucht es erneut' do
    ergebnis = TabletHighlightRequest.stub(:create!, ->(*, **) { raise ActiveRecord::RecordInvalid }) do
      lauf(now: @versand + 24.hours)
    end
    assert_match(/Highlight-Link-Eskalation für Spiel #{@game.id}/, ergebnis.probleme.join)
    assert_nil @broadcast.reload.highlight_escalated_at

    lauf(now: @versand + 24.hours + 5.minutes)
    assert_equal ['bundesligarat@floorball.de'], empfaenger
  end

  test 'Aufzeichnung nicht mehr fertig: keine Eskalation' do
    TabletHighlightRequest.delete_all
    TabletHighlightRequest.create!(game: @game, email: 'kamera@verein.de')
    @broadcast.update!(vod_duration_seconds: nil)

    lauf(now: @versand + 3.days)

    assert_empty ActionMailer::Base.deliveries
    assert_nil @broadcast.reload.highlight_escalated_at
  end

  test 'Probelauf legt nichts an und vermerkt nichts' do
    ergebnis = lauf(now: @versand + 24.hours, dry_run: true)

    assert_empty ActionMailer::Base.deliveries
    assert_not TabletHighlightRequest.exists?(escalation: true)
    assert_nil @broadcast.reload.highlight_escalated_at
    assert_match(/ginge an den Bundesligarat/, ergebnis.notes.join)
  end
end
