require 'test_helper'

# Spielgemeinschaften beim Transfer und beim Widerruf einer Freigabe (api#891
# Abschnitt 4): Lizenzen für SG-Teams, an denen der (neue) Stammverein beteiligt
# ist, bleiben gültig. Die SG wird überall über Team#all_club_ids gelesen.
class TransferSyndicateLicensesTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
    @admin  = create(:user, :admin)
    @club_a = create(:club)
    @club_b = create(:club)
    @club_c = create(:club)
    @league = create(:league, :current_season)
  end

  def license(team, season_id: 18, id: SecureRandom.random_number(1_000_000))
    { 'id' => id, 'team_id' => team.id, 'season_id' => season_id, 'league_id' => team.league_id,
      'history' => [{ 'license_status_id' => License::APPROVED, 'created_at' => 1.month.ago.iso8601 }] }
  end

  def status(player, team)
    LicenseEffectiveStatus.base_status_id(player.reload.licenses.find { |l| l['team_id'] == team.id })
  end

  def transfer(player, from:, to:)
    TransferRequest.create!(player:, requesting_club: to, former_club: from, season_id: 18,
                            status: 'pending_lv', request_type: 'transfer', created_by: @admin.id)
                   .execute_transfer!(@admin.id)
  end

  test 'Transfer: Lizenz für SG-Team mit dem neuen Verein als Partner bleibt gültig' do
    sg = create(:team, league: @league, club: @club_c, syndicate: true, syndicate_clubs: [@club_b.id])
    alt = create(:team, league: @league, club: @club_a)
    player = create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true }],
                             licenses: [license(alt), license(sg)])

    transfer(player, from: @club_a, to: @club_b)

    assert_equal License::APPROVED, status(player, sg)
    assert_equal License::TRANSFER, status(player, alt)
  end

  test 'Transfer: Lizenz für SG-Team mit dem neuen Verein als führendem bleibt gültig' do
    sg = create(:team, league: @league, club: @club_b, syndicate: true, syndicate_clubs: [@club_a.id])
    player = create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true }],
                             licenses: [license(sg)])

    transfer(player, from: @club_a, to: @club_b)

    assert_equal License::APPROVED, status(player, sg)
  end

  test 'Transfer: Lizenzen abgeschlossener Saisons bleiben unverändert' do
    alt = create(:team, league: @league, club: @club_a)
    player = create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true }],
                             licenses: [license(alt, season_id: 17)])

    transfer(player, from: @club_a, to: @club_b)

    assert_equal License::APPROVED, status(player, alt)
  end

  test 'Widerruf einer Freigabe: SG-Lizenz mit dem Stammverein als Partner bleibt' do
    sg = create(:team, league: @league, club: @club_b, syndicate: true, syndicate_clubs: [@club_a.id])
    nur_b = create(:team, league: @league, club: @club_b)
    player = create(:player, clubs: [{ 'club_id' => @club_a.id, 'home_club' => true },
                                     { 'club_id' => @club_b.id, 'home_club' => false }],
                             licenses: [license(sg), license(nur_b)])
    tr = TransferRequest.create!(player:, requesting_club: @club_b, former_club: @club_a, season_id: 18,
                                 status: 'approved', request_type: 'release', created_by: @admin.id)

    tr.send(:invalidate_release_licenses!, @admin.id)

    assert_equal License::APPROVED, status(player, sg)
    assert_equal License::WITHDRAWN, status(player, nur_b)
  end

  test 'Validierung: fremder Partner ohne SG-Kennzeichen wird abgewiesen' do
    team = build(:team, league: @league, club: @club_a, syndicate: false, syndicate_clubs: [@club_b.id])
    assert_not team.valid?
    assert team.errors[:syndicate_clubs].any?

    team.syndicate = true
    assert team.valid?
  end

  test 'Team.by_club_id: Partner nur bei gesetztem Kennzeichen' do
    sg = create(:team, league: @league, club: @club_a, syndicate: true, syndicate_clubs: [@club_b.id])
    alt = create(:team, league: @league, club: @club_a)
    alt.update_columns(syndicate: false, syndicate_clubs: [@club_c.id])

    assert_includes Team.by_club_id(@club_b.id), sg
    assert_not_includes Team.by_club_id(@club_c.id), alt
  end
end
