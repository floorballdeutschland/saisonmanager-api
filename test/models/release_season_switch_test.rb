require 'test_helper'

# Freigaben gelten bis zum Saisonwechsel, formal bis 31.07. (api#1062).
#
# Factory-Saisons: 17 = 2024/25, 18 = 2025/26 (aktuell); hier ergänzt um
# 19 = 2026/27. Formales Ende einer Freigabe der Saison 18 ist der 31.07.2026.
class ReleaseSeasonSwitchTest < ActiveSupport::TestCase
  setup do
    @setting = create(:setting, current_season_id: '18')
    @setting.update!(seasons: @setting.seasons.merge('19' => { 'name' => 'Saison 2026/27' }))
    Setting.flush_current_cache

    @go = create(:game_operation, state_association_id: create(:state_association).id)
    @home = create(:club, game_operation: @go)
    @target = create(:club, game_operation: @go)
    @user = create(:user, :admin)
  end

  def formal_end(year = 2026)
    Setting.berlin_zone.local(year, 7, 31).end_of_day
  end

  def release(season_id: 18, valid_until: formal_end, formal: formal_end)
    { 'club_id' => @target.id, 'home_club' => false, 'created_by' => @user.id,
      'created_at' => '2025-09-01T10:00:00Z', 'valid_until' => valid_until,
      Player::RELEASE_SEASON_KEY => season_id, Player::RELEASE_FORMAL_END_KEY => formal }
  end

  def player_with(*entries)
    create(:player, clubs: [{ 'club_id' => @home.id, 'home_club' => true,
                              'created_at' => '2020-01-01T00:00:00Z' }] + entries)
  end

  def switch_to(season_id)
    systems = @setting.reload.systems.deep_dup
    systems['1']['current_season_id'] = season_id
    @setting.update!(systems:)
    Setting.flush_current_cache
  end

  # --- Geltung ------------------------------------------------------------

  test 'nach dem 31.07. ohne Saisonwechsel gilt die Freigabe weiter' do
    player = player_with(release)
    travel_to Time.zone.local(2026, 8, 3, 12) do
      assert_nil Player.effective_valid_until(player.reload.clubs.last)
      assert Player.membership_running?(player.clubs.last)
      assert_includes @target.players.map(&:id), player.id
      assert_includes player.valid_clubs(Date.current).map { |c| c['club_id'] }, @target.id
    end
  end

  test 'nach dem Saisonwechsel greift das gespeicherte Ende' do
    player = player_with(release)
    switch_to(19)
    travel_to Time.zone.local(2026, 8, 3, 12) do
      assert_not Player.membership_running?(player.reload.clubs.last)
      assert_not_includes @target.players.map(&:id), player.id
    end
  end

  test 'eine vorzeitig beendete Freigabe gilt nicht bis zum Wechsel weiter' do
    player = player_with(release(valid_until: Time.zone.local(2026, 3, 1, 10)))
    travel_to Time.zone.local(2026, 8, 3, 12) do
      assert_not Player.membership_running?(player.reload.clubs.last)
      assert_not_includes @target.players.map(&:id), player.id
    end
  end

  test 'ohne Saisonbezug (Altbestand) bleibt es beim Datum' do
    entry = release.except(Player::RELEASE_SEASON_KEY, Player::RELEASE_FORMAL_END_KEY)
    player = player_with(entry)
    travel_to Time.zone.local(2026, 8, 3, 12) do
      assert_not Player.membership_running?(player.reload.clubs.last)
    end
  end

  test 'Widerruf in der Zeit nach dem 31.07. beendet die weiterlaufende Freigabe' do
    player = player_with(release)
    travel_to Time.zone.local(2026, 8, 3, 12) do
      tr = TransferRequest.new(player:, requesting_club_id: @target.id)
      tr.send(:expire_secondary_club_membership!, @user.id)
      entry = player.reload.clubs.last
      assert_not Player.membership_running?(entry)
      assert_in_delta Time.current.to_i, Time.zone.parse(entry['valid_until'].to_s).to_i, 2
    end
  end

  # --- Lizenzen ----------------------------------------------------------

  test 'Lizenz der laufenden Saison gilt nach dem 31.07. nicht als abgelaufen' do
    lizenz = { 'season_id' => 18, 'valid_until' => '2026-07-31' }
    travel_to Time.zone.local(2026, 8, 3, 12) do
      assert_not License.validity_expired?(lizenz)
      switch_to(19)
      assert License.validity_expired?(lizenz)
      assert_not License.validity_expired?({ 'season_id' => 19, 'valid_until' => '2027-07-31' })
      assert License.validity_expired?({ 'valid_until' => '2026-07-31' })
    end
  end

  # --- Erteilen -----------------------------------------------------------

  test 'neue Freigabe trägt Saison und formales Ende' do
    travel_to Time.zone.local(2026, 3, 1, 12) do
      keys = TransferRequest.secondary_club_validity
      assert_equal 18, keys[Player::RELEASE_SEASON_KEY]
      assert_equal formal_end, keys['valid_until']
      assert_equal formal_end, keys[Player::RELEASE_FORMAL_END_KEY]
    end
  end

  # Festlegung 23.12.2026: Maßgeblich ist der Wechsel, nicht der Kalendertag.
  test 'zwischen 01.08. und Wechsel erteilt: gehört zur laufenden Saison und gilt bis zum Wechsel' do
    travel_to Time.zone.local(2026, 8, 5, 12) do
      keys = TransferRequest.secondary_club_validity
      assert_equal 18, keys[Player::RELEASE_SEASON_KEY]
      assert_equal formal_end, keys['valid_until']
      assert_nil Player.effective_valid_until(keys), 'gilt bis zum Saisonwechsel'
      assert TransferRequest.release_ends_with_season_switch?
    end
  end

  test 'Freigabe aus einem Antrag gehört zur Saison des Antrags' do
    travel_to Time.zone.local(2026, 8, 5, 12) do
      keys = TransferRequest.secondary_club_validity(season_id: 18)
      assert_equal 18, keys[Player::RELEASE_SEASON_KEY]
      assert_equal formal_end, keys['valid_until']
    end
  end

  test 'nach frühem Wechsel beantragt: gehört zur neuen Saison' do
    travel_to Time.zone.local(2026, 7, 20, 12) do
      keys = TransferRequest.secondary_club_validity(season_id: 19)
      assert_equal 19, keys[Player::RELEASE_SEASON_KEY]
      assert_equal formal_end(2027), keys['valid_until']
      assert_not TransferRequest.release_ends_with_season_switch?
    end
  end

  test 'offener Freigabeantrag meldet, dass die Freigabe mit dem Wechsel endet' do
    request = TransferRequest.new(request_type: 'release', status: 'pending_lv', season_id: 18)
    travel_to Time.zone.local(2026, 8, 5, 12) { assert request.ends_with_season_switch? }
    travel_to Time.zone.local(2026, 7, 5, 12) { assert_not request.ends_with_season_switch? }
    request.request_type = 'transfer'
    travel_to Time.zone.local(2026, 8, 5, 12) { assert_not request.ends_with_season_switch? }
  end

  test 'Saison nicht lesbar: nur das Datum' do
    travel_to Time.zone.local(2026, 8, 5, 12) do
      keys = TransferRequest.secondary_club_validity(season_id: 99)
      assert_equal formal_end(2027), keys['valid_until']
      assert_not keys.key?(Player::RELEASE_SEASON_KEY)
    end
  end

  # --- Saisonwechsel ------------------------------------------------------

  test 'Wechsel vor dem 31.07. beendet die Freigaben der alten Saison sofort' do
    player = player_with(release)
    travel_to Time.zone.local(2026, 7, 20, 12) do
      result = ReleaseSeasonSwitch.call(from_season_id: 18, to_season_id: 19, user_id: @user.id)
      assert_equal 1, result.closed
      entry = player.reload.clubs.last
      assert_equal Time.current.to_i, Time.zone.parse(entry['valid_until'].to_s).to_i
      assert_equal @user.id, entry['valid_set_by']
      switch_to(19)
      assert_not Player.membership_running?(entry)
    end
  end

  test 'Wechsel nach dem 31.07. beendet die weiterlaufende Freigabe zum Wechsel' do
    player = player_with(release)
    travel_to Time.zone.local(2026, 8, 3, 12) do
      result = ReleaseSeasonSwitch.call(from_season_id: 18, to_season_id: 19, user_id: @user.id)
      assert_equal 1, result.closed
      assert_equal Time.current.to_i, Time.zone.parse(player.reload.clubs.last['valid_until'].to_s).to_i
    end
  end

  test 'Freigaben der neuen Saison und vorzeitig beendete bleiben unberührt' do
    neu = release(season_id: 19, valid_until: formal_end(2027), formal: formal_end(2027))
    beendet = release(valid_until: Time.zone.local(2026, 3, 1, 10))
    player = player_with(neu, beendet)
    before = player.reload.clubs.deep_dup
    travel_to Time.zone.local(2026, 8, 3, 12) do
      result = ReleaseSeasonSwitch.call(from_season_id: 18, to_season_id: 19, user_id: @user.id)
      assert_equal 0, result.closed
    end
    assert_equal before, player.reload.clubs
  end

  test 'Rückwärtswechsel beendet nichts' do
    player = player_with(release)
    before = player.reload.clubs.deep_dup
    assert_not ReleaseSeasonSwitch.forward?(18, 17)
    result = ReleaseSeasonSwitch.call(from_season_id: 18, to_season_id: 17, user_id: @user.id)
    assert_equal 0, result.closed
    assert_equal before, player.reload.clubs
  end
end
