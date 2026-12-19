require 'test_helper'
require 'rake'

# Eindeutige Lizenz-IDs je Profil und eigener Modus beim Zusammenführen (api#1065).
class PlayerLicenseIdsTest < ActiveSupport::TestCase
  setup do
    create(:setting, current_season_id: '18')
    @user = create(:user)
    @team = create(:team)
  end

  def lizenz(team, id: SecureRandom.uuid, **extra)
    { 'id' => id, 'team_id' => team.id, 'season_id' => '18',
      'history' => [{ 'license_status_id' => License::APPROVED, 'created_at' => 2.days.ago.iso8601 }] }.merge(extra)
  end

  test 'doppelte Lizenz-ID im selben Profil ist ungültig' do
    id = SecureRandom.uuid
    player = build(:player, licenses: [lizenz(@team, id:), lizenz(create(:team), id:)])

    assert_not player.valid?
    assert_includes player.errors[:licenses].join, 'doppelte Lizenz-IDs'
  end

  test 'Altschlüssel _id zählt als ID' do
    id = SecureRandom.uuid
    player = build(:player, licenses: [lizenz(@team, id:), lizenz(create(:team)).except('id').merge('_id' => id)])

    assert_not player.valid?
  end

  test 'license_by_id findet auch Einträge mit _id' do
    id = SecureRandom.uuid
    player = create(:player, licenses: [lizenz(@team).except('id').merge('_id' => id)])

    assert_equal @team.id, player.license_by_id(id)['team_id']
    assert_nil player.license_by_id(nil)
  end

  test 'Merge übernimmt Rolle, Rollenverlauf, Gültigkeit und Express der Dublette' do
    eintrag = { 'gf_role' => 'second', 'source' => 'swap', 'created_at' => 1.day.ago.iso8601 }
    master = create(:player, licenses: [lizenz(@team)])
    dublette = GfRoleReconciliation.without_reconciliation do
      create(:player, licenses: [lizenz(@team, 'gf_role' => 'second', 'gf_role_history' => [eintrag],
                                               'valid_until' => '2027-07-31', 'express' => true)])
    end

    dublette.merge_into!(master, @user.id)
    lic = master.reload.licenses.find { |l| l['team_id'] == @team.id }

    assert_equal 'second', lic['gf_role']
    assert_equal ['swap'], lic['gf_role_history'].pluck('source')
    assert_equal '2027-07-31', lic['valid_until']
    assert lic['express']
  end

  test 'Merge verweigert dieselbe Lizenz-ID in verschiedenen Teams' do
    id = SecureRandom.uuid
    master = create(:player, licenses: [lizenz(@team, id:)])
    dublette = create(:player, licenses: [lizenz(create(:team), id:)])

    assert_raises(ArgumentError) { dublette.merge_into!(master, @user.id) }
    assert_nil dublette.reload.merged_into_id
  end

  test 'Merge läuft im Merge-Modus' do
    master = create(:player)
    dublette = create(:player)
    seen = nil
    dublette.define_singleton_method(:_void_memberships_and_licenses!) do |*_args, **_kw|
      seen = LicenseMergeMode.active?
    end

    dublette.merge_into!(master, @user.id)

    assert seen
    assert_not LicenseMergeMode.active?
  end

  test 'rake licenses:normalize_ids stellt _id auf id um, Probelauf schreibt nichts' do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    alt = SecureRandom.uuid
    player = create(:player, licenses: [lizenz(@team).except('id').merge('_id' => alt),
                                        lizenz(create(:team)).merge('_id' => nil)])
    task = Rake::Task['licenses:normalize_ids']

    run = lambda do
      task.reenable
      task.invoke
    end

    assert_output(/PROBELAUF\] Profile geändert: 1/) { run.call }
    assert_equal alt, player.reload.licenses.first['_id']

    ENV['APPLY'] = '1'
    begin
      assert_output(/_id → id übernommen: +1/) { run.call }
    ensure
      ENV.delete('APPLY')
    end
    lics = player.reload.licenses
    assert_equal alt, lics.first['id']
    assert(lics.none? { |l| l.key?('_id') })
  end
end
