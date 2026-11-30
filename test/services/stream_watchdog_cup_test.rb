require 'test_helper'

# StreamWatchdog im Pokal (#877): Über welchen Schlüssel ein Spiel läuft, entscheidet
# GameStreamKey je Spiel. Ein Ausrichter spielt im Pokal nacheinander mit
# verschiedenen Mannschaften; jede Partie hat dann ihren eigenen Schlüssel, und die
# Übergabe betrifft nur Partien über DENSELBEN Schlüssel.
class StreamWatchdogCupTest < ActiveSupport::TestCase
  class FakeApi
    attr_reader :completed

    def initialize(key)
      @key = key
      @completed = []
    end

    def active_broadcasts = [{ id: 'bc-1', title: 'Pokal', stream_id: 'stream-1' }]
    def streams(_ids) = { 'stream-1' => { status: 'active', key: @key } }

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

  def spiel(home, guest, start_time)
    Game.create!(game_day: @tag, home_team: home, guest_team: guest, start_time:, forfait: 0,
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
end
