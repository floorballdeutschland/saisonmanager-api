require 'test_helper'
require Rails.root.join('db/migrate/20261204100000_digest_player_confirmation_token')

# Bereits verschickte Bestaetigungslinks muessen nach der Umstellung auf den
# Digest weiter funktionieren: Die Migration rechnet den Klartext um und
# entfernt ihn.
class DigestPlayerConfirmationTokenTest < ActiveSupport::TestCase
  teardown { TransferRequest.reset_column_information }

  test 'vorhandene Klartext-Tokens werden zu Digests, leere bleiben leer' do
    sa = create(:state_association)
    former = Club.create!(name: 'Alter Verein', short_name: 'AV', state_association_id: sa.id)
    requesting = Club.create!(name: 'Neuer Verein', short_name: 'NV', state_association_id: sa.id)
    player = create(:player, clubs: [{ 'club_id' => former.id, 'home_club' => true, 'valid_until' => nil }])
    attrs = { player:, former_club: former, requesting_club: requesting, created_by: create(:user, :admin).id,
              season_id: 18, request_type: 'release' }
    offen = TransferRequest.create!(attrs.merge(status: 'pending_player'))
    beendet = TransferRequest.create!(attrs.merge(status: 'withdrawn'))

    ActiveRecord::Migration.suppress_messages { DigestPlayerConfirmationToken.new.down }
    conn = TransferRequest.connection
    conn.execute("UPDATE transfer_requests SET player_confirmation_token = 'altlink-123' WHERE id = #{offen.id}")
    conn.execute("UPDATE transfer_requests SET player_confirmation_token = NULL WHERE id = #{beendet.id}")

    ActiveRecord::Migration.suppress_messages { DigestPlayerConfirmationToken.new.up }
    TransferRequest.reset_column_information

    assert_not_includes TransferRequest.column_names, 'player_confirmation_token'
    assert_equal offen, TransferRequest.find_by_player_confirmation_token('altlink-123')
    assert_nil beendet.reload.player_confirmation_token_digest
  end
end
