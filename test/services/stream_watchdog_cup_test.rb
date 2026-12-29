require 'test_helper'

# StreamWatchdog im Pokal (#877): Über welchen Schlüssel ein Spiel läuft, entscheidet
# GameStreamKey je Spiel. Ein Ausrichter spielt im Pokal nacheinander mit
# verschiedenen Mannschaften; jede Partie hat dann ihren eigenen Schlüssel, und die
# Übergabe betrifft nur Partien über DENSELBEN Schlüssel.
class StreamWatchdogCupTest < ActiveSupport::TestCase
  class FakeApi
    attr_reader :completed

    def initialize(key, status: 'active')
      @key = key
      @status = status
      @completed = []
    end

    def active_broadcasts = [{ id: 'bc-1', title: 'Pokal', stream_id: 'stream-1' }]
    def streams(_ids) = { 'stream-1' => { status: @status, key: @key } }

    def streams_mit_luecken(ids)
      [streams(ids), []]
    end

    def complete!(id)
      @completed << id
      {}
    end

    def publish!(_id) = :veroeffentlicht
    def videos(_ids) = {}
    def update_description!(_id) = :unveraendert
  end

  setup do
    create(:setting)
    go = create(:game_operation)
    @bonn = create(:club)
    fbl = create(:league, :current_season, game_operation: go)
    fbl2 = create(:league, :current_season, game_operation: go, league_class_id: '2fbl')
    pokal = create(:league, :current_season, game_operation: go, league_modus: 'cup', league_class_id: nil)
    @bonn1 = create(:team, league: fbl, club: @bonn, stream_key: 'key-bonn-1')
    @bonn2 = create(:team, league: fbl2, club: @bonn, stream_key: 'key-bonn-2')
    @gast = create(:team, league: fbl2, club: create(:club))
    @tag = GameDay.create!(league: pokal, arena: create(:arena), club: @bonn, number: 1, date: '2026-10-31')
    @now = Time.zone.parse('2026-10-31 16:00:00 +01:00')
  end

  def weiterer_spieltag
    GameDay.create!(league: @tag.league, arena: @tag.arena, club: @bonn, number: 2, date: '2026-10-31')
  end

  def uebertragung(id, spiel)
    StreamBroadcast.create!(broadcast_id: id, stream_id: 'stream-1', title: 'Pokal', game_id: spiel.id)
  end

  def spiel(home, guest, start_time, tag: @tag)
    Game.create!(game_day: tag, home_team: home, guest_team: guest, start_time:, forfait: 0,
                 overtime: false, legacy: false, events: [], players: { 'home' => [], 'guest' => [] })
  end

  test 'ordnet die Übertragung dem Pokalspiel ihres Schlüssels zu' do
    spiel38 = spiel(@bonn1, @gast, '14:00')
    spiel(@gast, @bonn2, '15:00')
    StreamBroadcast.create!(broadcast_id: 'bc-1', stream_id: 'stream-1', title: 'Pokal')

    StreamWatchdog.new(api: FakeApi.new('key-bonn-1'), now: @now).run

    assert_equal spiel38.id, StreamBroadcast.find_by(broadcast_id: 'bc-1').game_id
  end

  test 'GEGENPROBE: die nächste Partie über einen ANDEREN Schlüssel löst keine Übergabe aus' do
    laufend = spiel(@bonn1, @gast, '14:00')
    spiel(@gast, @bonn2, '16:05')
    StreamBroadcast.create!(broadcast_id: 'bc-1', stream_id: 'stream-1', title: 'Pokal', game_id: laufend.id)
    laufend.update!(game_status: 'match_record_closed')

    api = FakeApi.new('key-bonn-1')
    StreamWatchdog.new(api:, now: @now).run

    assert_empty api.completed
  end

  test 'eine automatisch zugeordnete, nie angelegte Partie loest keine Uebergabe aus' do
    laufend = spiel(@bonn1, @gast, '14:00')
    bonn3 = create(:team, league: @bonn2.league, club: @bonn)
    @bonn2.update!(stream_key: nil)
    spiel(bonn3, @gast, '16:05')
    StreamBroadcast.create!(broadcast_id: 'bc-1', stream_id: 'stream-1', title: 'Pokal', game_id: laufend.id)
    laufend.update!(game_status: 'match_record_closed')

    api = FakeApi.new('key-bonn-1')
    StreamWatchdog.new(api:, now: @now).run

    assert_empty api.completed
  end

  test 'die nächste angelegte Partie über DENSELBEN Schlüssel löst die Übergabe aus' do
    laufend = spiel(@bonn1, @gast, '14:00')
    bonn3 = create(:team, league: @bonn2.league, club: @bonn)
    @bonn2.update!(stream_key: nil)
    naechste = spiel(bonn3, @gast, '16:05')
    naechste.update_columns(stream_key_team_id: @bonn1.id)
    StreamBroadcast.create!(broadcast_id: 'bc-1', stream_id: 'stream-1', title: 'Pokal', game_id: laufend.id)
    laufend.update!(game_status: 'match_record_closed')

    api = FakeApi.new('key-bonn-1')
    StreamWatchdog.new(api:, now: @now).run

    assert_equal ['bc-1'], api.completed
  end

  # Zweites Review: Ein Hallengeber ohne eigenes spielendes Team sendet einen
  # Tagesstream über den einzigen Vereinsschlüssel. Die Partien laufen nur
  # automatisch darüber und dürfen den Stream nicht an sich binden.
  test 'ein nur automatisch dem Vereinsschluessel zugeordnetes Spiel bindet keinen Stream' do
    @bonn2.update!(stream_key: nil)
    fremd_heim = create(:team, league: @bonn2.league, club: create(:club))
    bonn3 = create(:team, league: @bonn2.league, club: @bonn)
    spiel(bonn3, fremd_heim, '14:00')
    StreamBroadcast.create!(broadcast_id: 'bc-1', stream_id: 'stream-1', title: 'Tagesstream')

    StreamWatchdog.new(api: FakeApi.new('key-bonn-1'), now: @now).run

    assert_nil StreamBroadcast.find_by(broadcast_id: 'bc-1').game_id
  end

  # Drittes Review: Ein reines Pokalspiel (Quelle 'liga', Bericht geschlossen) und
  # danach ein nur automatisch dem Vereinsschlüssel zugeordnetes Spiel. Die erst
  # nach dessen Anwurf gesehene Übertragung darf nicht an das ältere Spiel rutschen.
  test 'eine Uebertragung rutscht nicht an ein aelteres Spiel mit geschlossenem Bericht' do
    pokal = @tag.league
    bonn_pokal = create(:team, league: pokal, club: @bonn, stream_key: 'key-bonn-pokal')
    pokalgast = create(:team, league: pokal, club: create(:club))
    @bonn1.update!(stream_key: nil)
    @bonn2.update!(stream_key: nil)
    frueh = spiel(bonn_pokal, pokalgast, '13:00')
    frueh.update!(game_status: 'match_record_closed')
    bonn3 = create(:team, league: @bonn2.league, club: @bonn)
    spiel(bonn3, @gast, '15:30')
    StreamBroadcast.create!(broadcast_id: 'bc-1', stream_id: 'stream-1', title: 'Pokal')

    api = FakeApi.new('key-bonn-pokal')
    StreamWatchdog.new(api:, now: @now).run

    assert_nil StreamBroadcast.find_by(broadcast_id: 'bc-1').game_id
    assert_empty api.completed
  end

  # Im Pokal hat jede Partie ihren eigenen Spieltag. Zwei angelegte Übertragungen
  # über denselben Schlüssel sind deshalb kein Rätsel, sondern der Plan
  # (SAISONMANAGER-5C: am 20.12.2026 in Chemnitz und Kiel als mehrdeutig gemeldet).
  test 'uebergibt zwischen zwei Spieltagen, wenn fuer beide Partien eine Uebertragung angelegt ist' do
    laufend = spiel(@bonn1, @gast, '14:00')
    naechste = spiel(@bonn1, @gast, '16:05', tag: weiterer_spieltag)
    uebertragung('bc-1', laufend)
    uebertragung('bc-2', naechste)
    laufend.update!(game_status: 'match_record_closed')

    api = FakeApi.new('key-bonn-1')
    ergebnis = StreamWatchdog.new(api:, now: @now).run

    assert_equal ['bc-1'], api.completed
    assert_empty ergebnis[:problems]
  end

  test 'GEGENPROBE: zwei Spieltage, aber der Bericht ist offen -- die sendende Uebertragung bleibt' do
    laufend = spiel(@bonn1, @gast, '14:00')
    uebertragung('bc-1', laufend)
    uebertragung('bc-2', spiel(@bonn1, @gast, '16:05', tag: weiterer_spieltag))

    api = FakeApi.new('key-bonn-1')
    ergebnis = StreamWatchdog.new(api:, now: @now).run

    assert_empty api.completed
    assert(ergebnis[:problems].any? { |p| p.include?('nicht übergeben') })
  end

  test 'GEGENPROBE: zwei Spieltage, die zweite Partie ohne Uebertragung -- mehrdeutig, mit Titel gemeldet' do
    laufend = spiel(@bonn1, @gast, '14:00')
    zweite = spiel(@bonn1, @gast, '16:05', tag: weiterer_spieltag)
    zweite.update_columns(stream_key_team_id: @bonn1.id)
    uebertragung('bc-1', laufend)
    laufend.update!(game_status: 'match_record_closed')

    api = FakeApi.new('key-bonn-1')
    ergebnis = StreamWatchdog.new(api:, now: @now).run

    assert_empty api.completed
    meldung = ergebnis[:problems].find { |p| p.include?('mehrere Spieltage') }
    assert_includes meldung, 'Pokal'
    assert_includes meldung, zweite.id.to_s
  end

  # Eine Partie, die vor der laufenden angeworfen wurde, ist nicht die nächste.
  test 'eine fruehere Partie gilt nicht als die naechste' do
    frueher = spiel(@bonn1, @gast, '13:00')
    frueher.update!(game_status: 'match_record_closed')
    uebertragung('bc-0', frueher).update!(ended_at: @now - 1.hour, ended_reason: 'Spielbericht geschlossen')
    uebertragung('bc-1', spiel(@bonn1, @gast, '15:30'))

    api = FakeApi.new('key-bonn-1')
    ergebnis = StreamWatchdog.new(api:, now: @now).run

    assert_empty api.completed
    assert_empty ergebnis[:problems]
  end

  test 'eine fruehere Partie verdeckt die naechste nicht' do
    frueher = spiel(@bonn1, @gast, '10:00')
    frueher.update!(game_status: 'match_record_closed')
    uebertragung('bc-0', frueher).update!(ended_at: @now - 4.hours, ended_reason: 'Spielbericht geschlossen')
    laufend = spiel(@bonn1, @gast, '14:00')
    laufend.update!(game_status: 'match_record_closed')
    uebertragung('bc-1', laufend)
    uebertragung('bc-2', spiel(@bonn1, @gast, '16:05'))

    api = FakeApi.new('key-bonn-1')
    StreamWatchdog.new(api:, now: @now).run

    assert_equal ['bc-1'], api.completed
  end

  # Verlängerung plus kurzer Netzausfall: Der Bericht ist offen, die nächste
  # Partie beginnt gleich, und genau in diesem Lauf fehlt das Signal.
  test 'GEGENPROBE: ein kurzer Signalaussetzer bei offenem Bericht loest keine Uebergabe aus' do
    zwei_partien('16:05')

    [nil, @now - 14.minutes].each do |verloren|
      StreamBroadcast.find_by(broadcast_id: 'bc-1').update!(signal_lost_at: verloren)
      api = FakeApi.new('key-bonn-1', status: 'inactive')
      StreamWatchdog.new(api:, now: @now).run

      assert_empty api.completed
    end
  end

  test 'uebergibt bei offenem Bericht, wenn das Signal seit 15 Minuten fehlt' do
    zwei_partien('16:05')
    StreamBroadcast.find_by(broadcast_id: 'bc-1').update!(signal_lost_at: @now - 15.minutes)

    api = FakeApi.new('key-bonn-1', status: 'inactive')
    StreamWatchdog.new(api:, now: @now).run

    assert_equal ['bc-1'], api.completed
  end

  test 'GEGENPROBE: naechste Partie erst in zwei Stunden -- weder Uebergabe noch Meldung' do
    laufend, = zwei_partien('18:05')

    2.times do
      api = FakeApi.new('key-bonn-1')
      ergebnis = StreamWatchdog.new(api:, now: @now).run

      assert_empty api.completed
      assert_empty ergebnis[:problems]
      laufend.update!(game_status: 'match_record_closed')
    end
  end

  test 'eine fruehere Partie ohne Uebertragung auf einem anderen Spieltag sperrt nicht' do
    laufend, = zwei_partien('16:05')
    laufend.update!(game_status: 'match_record_closed')
    frueher = spiel(@bonn1, @gast, '10:00', tag: weiterer_spieltag)
    frueher.update_columns(stream_key_team_id: @bonn1.id)

    api = FakeApi.new('key-bonn-1')
    ergebnis = StreamWatchdog.new(api:, now: @now).run

    assert_equal ['bc-1'], api.completed
    assert_empty ergebnis[:problems]
  end

  # Vorab angelegte Übertragungen stempelt der Wächter selbst als beendet.
  test 'eine schon als beendet gestempelte Uebertragung zaehlt als angelegt' do
    laufend, = zwei_partien('16:05')
    laufend.update!(game_status: 'match_record_closed')
    StreamBroadcast.find_by(broadcast_id: 'bc-2').update!(ended_at: @now - 1.day, ended_reason: 'verschwunden')

    api = FakeApi.new('key-bonn-1')
    StreamWatchdog.new(api:, now: @now).run

    assert_equal ['bc-1'], api.completed
  end

  test 'GEGENPROBE: zwei Partien zur selben Zeit -- keine Uebergabe, aber eine Meldung' do
    laufend, = zwei_partien('15:55', eigene: '15:55')
    laufend.update!(game_status: 'match_record_closed')

    api = FakeApi.new('key-bonn-1')
    ergebnis = StreamWatchdog.new(api:, now: @now).run

    assert_empty api.completed
    assert(ergebnis[:problems].any? { |p| p.include?('gleiche Anwurfzeit') })
  end

  test 'GEGENPROBE: ohne Anwurfzeit einer der Partien keine Uebergabe und kein Absturz' do
    laufend, naechste = zwei_partien('16:05')
    laufend.update!(game_status: 'match_record_closed')

    [laufend, naechste].each do |ohne_zeit|
      zeit = ohne_zeit.start_time
      ohne_zeit.update_columns(start_time: nil)
      api = FakeApi.new('key-bonn-1')
      ergebnis = StreamWatchdog.new(api:, now: @now).run

      assert_empty api.completed
      assert(ergebnis[:notes].any? { |n| n.include?('ohne Anwurfzeit') })
      ohne_zeit.update_columns(start_time: zeit)
    end
  end

  test 'GEGENPROBE: Zuordnung zu einem geloeschten Spiel -- keine Uebergabe und kein Absturz' do
    zwei_partien('16:05')
    StreamBroadcast.find_by(broadcast_id: 'bc-1').update_columns(game_id: 0)

    api = FakeApi.new('key-bonn-1')
    StreamWatchdog.new(api:, now: @now).run

    assert_empty api.completed
  end

  test 'meldet, wenn ueber die Uebertragung einer spaeteren Partie gesendet wird' do
    laufend = spiel(@bonn1, @gast, '15:00')
    uebertragung('bc-1', spiel(@bonn1, @gast, '18:00', tag: weiterer_spieltag))
    uebertragung('bc-2', laufend)

    api = FakeApi.new('key-bonn-1')
    ergebnis = StreamWatchdog.new(api:, now: @now).run

    assert_empty api.completed
    meldung = ergebnis[:problems].find { |p| p.include?('falsche Übertragung') }
    assert_includes meldung, '18:00'
    assert_includes meldung, laufend.id.to_s
  end

  test 'GEGENPROBE: Vorlauf, geschlossener Bericht oder fehlendes Signal melden keine falsche Uebertragung' do
    frueher = spiel(@bonn1, @gast, '13:00')
    spaeter = spiel(@bonn1, @gast, '16:15', tag: weiterer_spieltag)
    uebertragung('bc-1', spaeter)
    uebertragung('bc-2', frueher)
    assert_empty falsche_uebertragung_meldungen, 'Kameracheck eine Viertelstunde vorher'

    spaeter.update!(start_time: '18:00')
    assert_not_empty falsche_uebertragung_meldungen
    assert_empty falsche_uebertragung_meldungen(status: 'inactive')

    frueher.update!(game_status: 'match_record_closed')
    assert_empty falsche_uebertragung_meldungen
  end

  def falsche_uebertragung_meldungen(status: 'active')
    ergebnis = StreamWatchdog.new(api: FakeApi.new('key-bonn-1', status:), now: @now).run
    ergebnis[:problems].select { |p| p.include?('falsche Übertragung') }
  end

  # Laufende Partie und nächste auf einem eigenen Spieltag, beide angelegt.
  def zwei_partien(anwurf, eigene: '14:00')
    laufend = spiel(@bonn1, @gast, eigene)
    naechste = spiel(@bonn1, @gast, anwurf, tag: weiterer_spieltag)
    uebertragung('bc-1', laufend)
    uebertragung('bc-2', naechste)
    [laufend, naechste]
  end
end
