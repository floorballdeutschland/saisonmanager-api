require 'test_helper'

# #919: Beim Zusammenfuehren konnte der Verein mit der Freigabe zum Heimatverein werden.
# Ablauf: A ist Heimatverein, B legt eine Dublette an und bekommt eine Lizenz, A erteilt
# die Freigabe an B. Die Lizenz bei B ist die juengste Erteilung, der Lizenzbeleg zeigte
# deshalb auf B, und A wurde geschlossen. Eine Freigabe geht aber immer an einen fremden
# Verein: B kann nicht der Heimatverein sein.
class PlayerMergeReleaseTest < ActiveSupport::TestCase
  include ActiveRecord::Assertions::QueryAssertions
  setup do
    create(:setting, current_season_id: '18')
    @user = create(:user)
    go = create(:game_operation)
    @a = create(:club, game_operation: go)
    @b = create(:club, game_operation: go)
    league = create(:league, :current_season, game_operation: go)
    @team_a = create(:team, league:, club: @a)
    @team_b = create(:team, league:, club: @b)
  end

  def freigabe_eintrag(club, valid_until: 1.year.from_now.to_date.iso8601)
    { 'club_id' => club.id, 'home_club' => false, 'valid_until' => valid_until,
      'created_at' => 1.week.ago.iso8601 }
  end

  # Master = echtes Profil mit Heimatverein A und Lizenz bei A. Die Dublette hat
  # Heimatverein B und die juengere Lizenz bei B.
  def profile(master_extra_clubs: [])
    master = create(:player,
                    clubs: [{ 'club_id' => @a.id, 'home_club' => true,
                              'created_at' => 3.years.ago.iso8601 }] + master_extra_clubs,
                    with_licenses: [{ team: @team_a, created_at: 1.month.ago.iso8601 }])
    dublette = create(:player,
                      clubs: [{ 'club_id' => @b.id, 'home_club' => true,
                                'created_at' => 2.weeks.ago.iso8601 }],
                      with_licenses: [{ team: @team_b, created_at: 2.weeks.ago.iso8601 }])
    [master, dublette]
  end

  def freigabe_antrag(player, club: @b, created_at: 1.week.ago, status: 'approved', **extra)
    TransferRequest.create!(player_id: player.id, requesting_club_id: club.id, former_club_id: @a.id,
                            status:, request_type: 'release', season_id: 18, created_by: @user.id,
                            created_at:, **extra)
  end

  # Wie in PlayerMergeHomeClubTest: ohne Ende. open_home_club_entries zaehlt einen heute
  # geschlossenen Eintrag bis Mitternacht weiter als offen.
  def offene_heimat(player)
    Array(player.reload.clubs).select do |c|
      ActiveModel::Type::Boolean.new.cast(c['home_club']) && c['valid_until'].blank?
    end
  end

  test 'laufende Freigabe am Master: A bleibt Heimatverein, B ist nur Freigabe' do
    master, dublette = profile(master_extra_clubs: [freigabe_eintrag(@b)])

    dublette.merge_into!(master, @user.id)

    heimat = offene_heimat(master)
    assert_equal([@a.id], heimat.map { |c| c['club_id'] })
    assert_equal Player::DECIDED_BY_RELEASE, heimat.first[Player::HOME_CLUB_DECIDED_BY]
    freigabe = master.clubs.find { |c| c['club_id'] == @b.id && c['home_club'] == false }
    assert Player.send(:_ende_in_der_zukunft?, freigabe['valid_until']), 'die Freigabe laeuft weiter'
  end

  test 'Freigabe nur als genehmigter Antrag an der Dublette: A bleibt Heimatverein' do
    master, dublette = profile
    freigabe_antrag(dublette)

    dublette.merge_into!(master, @user.id)

    assert_equal([@a.id], offene_heimat(master).map { |c| c['club_id'] })
  end

  test 'abgelaufene Freigabe wirkt nicht: der Lizenzbeleg entscheidet wie bisher' do
    master, dublette = profile(master_extra_clubs: [freigabe_eintrag(@b, valid_until: 1.month.ago.to_date.iso8601)])

    dublette.merge_into!(master, @user.id)

    heimat = offene_heimat(master)
    assert_equal([@b.id], heimat.map { |c| c['club_id'] })
    assert_equal Player::DECIDED_BY_LICENSE, heimat.first[Player::HOME_CLUB_DECIDED_BY]
  end

  test 'Freigaben an beide Kandidaten: Rueckfall auf das bisherige Verhalten' do
    master, dublette = profile(master_extra_clubs: [freigabe_eintrag(@b), freigabe_eintrag(@a)])

    dublette.merge_into!(master, @user.id)

    heimat = offene_heimat(master)
    assert_equal([@b.id], heimat.map { |c| c['club_id'] })
    assert_equal Player::DECIDED_BY_LICENSE, heimat.first[Player::HOME_CLUB_DECIDED_BY]
  end

  # Bestandspruefung vom 16.11.2026: Nach einer Freigabe folgte ein regulaerer Transfer zum
  # aufnehmenden Verein. Der Freigabe-Antrag steht dann weiter auf `approved`, B ist aber
  # inzwischen zu Recht Heimatverein.
  test 'ein genehmigter Freigabe-Antrag mit spaeterem Transfer zu demselben Verein zaehlt nicht' do
    master, dublette = profile
    freigabe_antrag(master, created_at: 3.weeks.ago)
    TransferRequest.create!(player_id: master.id, requesting_club_id: @b.id, former_club_id: @a.id,
                            status: 'approved', request_type: 'transfer', season_id: 18,
                            created_by: @user.id, created_at: 2.weeks.ago)

    dublette.merge_into!(master, @user.id)

    assert_equal([@b.id], offene_heimat(master).map { |c| c['club_id'] })
  end

  test 'ein nicht genehmigter oder alter Freigabe-Antrag zaehlt nicht' do
    master, dublette = profile
    freigabe_antrag(dublette, status: 'rejected_by_lv', rejection_reason: 'nein')
    TransferRequest.create!(player_id: master.id, requesting_club_id: @b.id, former_club_id: @a.id,
                            status: 'approved', request_type: 'release', season_id: 17, created_by: @user.id)

    dublette.merge_into!(master, @user.id)

    assert_equal([@b.id], offene_heimat(master).map { |c| c['club_id'] })
  end

  # Aus dem Review: Ein geplanter Transfer wird vor der Freigabe beantragt und erst danach
  # vollzogen. Massgeblich ist der Vollzug, nicht das Anlagedatum.
  test 'ein vor der Freigabe beantragter, danach vollzogener Transfer ueberholt die Freigabe' do
    master, dublette = profile
    freigabe_antrag(master, created_at: 3.weeks.ago, lv_approved_at: 3.weeks.ago)
    transfer = TransferRequest.create!(player_id: master.id, requesting_club_id: @b.id, former_club_id: @a.id,
                                       status: 'approved', request_type: 'transfer', season_id: 18,
                                       created_by: @user.id, created_at: 5.weeks.ago, lv_approved_at: 5.weeks.ago)
    transfer.update_columns(updated_at: 1.week.ago)

    dublette.merge_into!(master, @user.id)

    assert_equal([@b.id], offene_heimat(master).map { |c| c['club_id'] })
  end

  test 'ein vor der Freigabe vollzogener Transfer ueberholt sie nicht' do
    master, dublette = profile
    freigabe_antrag(dublette, created_at: 2.weeks.ago, lv_approved_at: 2.weeks.ago)
    transfer = TransferRequest.create!(player_id: master.id, requesting_club_id: @b.id, former_club_id: @a.id,
                                       status: 'approved', request_type: 'transfer', season_id: 18,
                                       created_by: @user.id, created_at: 6.weeks.ago, lv_approved_at: 6.weeks.ago)
    transfer.update_columns(updated_at: 5.weeks.ago)

    dublette.merge_into!(master, @user.id)

    assert_equal([@a.id], offene_heimat(master).map { |c| c['club_id'] })
  end

  test 'ein genehmigter Antrag wirkt nicht, wenn sein Freigabe-Eintrag abgelaufen ist' do
    master, dublette = profile(master_extra_clubs: [freigabe_eintrag(@b, valid_until: 1.week.ago.to_date.iso8601)])
    freigabe_antrag(master)

    dublette.merge_into!(master, @user.id)

    assert_equal([@b.id], offene_heimat(master).map { |c| c['club_id'] })
  end

  test 'ohne zwei offene Heimatvereine fragt der Merge keine Freigabe-Antraege ab' do
    master = create(:player, clubs: [{ 'club_id' => @a.id, 'home_club' => true }])
    dublette = create(:player, clubs: [{ 'club_id' => @a.id, 'home_club' => true }])

    assert_no_queries_match(/FROM "transfer_requests" WHERE "transfer_requests"."player_id" IN/) do
      dublette.merge_into!(master, @user.id)
    end
  end
end
