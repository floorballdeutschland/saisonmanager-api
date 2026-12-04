require 'test_helper'
require Rails.root.join('db/migrate/20261204100000_digest_player_confirmation_token')

# Bereits verschickte Bestaetigungslinks muessen nach der Umstellung auf den
# Digest weiter funktionieren. Die Klartextspalte bleibt fuer den alten Code im
# Deploy-Fenster stehen, wird aber geleert.
class DigestPlayerConfirmationTokenTest < ActiveSupport::TestCase
  teardown { TransferRequest.reset_column_information }

  setup do
    sa = create(:state_association)
    former = Club.create!(name: 'Alter Verein', short_name: 'AV', state_association_id: sa.id)
    requesting = Club.create!(name: 'Neuer Verein', short_name: 'NV', state_association_id: sa.id)
    player = create(:player, clubs: [{ 'club_id' => former.id, 'home_club' => true, 'valid_until' => nil }])
    attrs = { player:, former_club: former, requesting_club: requesting, created_by: create(:user, :admin).id,
              season_id: 18, request_type: 'release' }
    @offen = TransferRequest.create!(attrs.merge(status: 'pending_player'))
    @beendet = TransferRequest.create!(attrs.merge(status: 'withdrawn'))
  end

  def plaintext(transfer_request)
    TransferRequest.connection.select_value(
      "SELECT player_confirmation_token FROM transfer_requests WHERE id = #{transfer_request.id}"
    )
  end

  # Was der alte Code schreibt: Klartext, kein Digest.
  def write_legacy_token(transfer_request, token)
    TransferRequest.connection.execute(
      "UPDATE transfer_requests SET player_confirmation_token = #{token ? "'#{token}'" : 'NULL'} " \
      "WHERE id = #{transfer_request.id}"
    )
  end

  test 'die Migration rechnet vorhandene Tokens um und leert die Klartextspalte' do
    ActiveRecord::Migration.suppress_messages { DigestPlayerConfirmationToken.new.down }
    write_legacy_token(@offen, 'altlink-123')
    write_legacy_token(@beendet, nil)

    ActiveRecord::Migration.suppress_messages { DigestPlayerConfirmationToken.new.up }
    TransferRequest.reset_column_information

    assert_equal @offen, TransferRequest.find_by_player_confirmation_token('altlink-123')
    assert_nil plaintext(@offen), 'Klartext bleibt nicht in der Datenbank liegen'
    assert_nil @beendet.reload.player_confirmation_token_digest
    assert TransferRequest.connection.column_exists?(:transfer_requests, :player_confirmation_token),
           'die Spalte bleibt fuer den alten Code im Deploy-Fenster stehen'
  end

  # Zwischen Migration und Neustart legt der alte Container noch Antraege mit
  # Klartext und ohne Digest an.
  test 'der Nachzuegler-Lauf rechnet um, leert und ist wiederholbar' do
    @offen.update_columns(player_confirmation_token_digest: nil)
    write_legacy_token(@offen, 'nachzuegler-456')
    gueltiger_digest = @beendet.reload.player_confirmation_token_digest

    assert_equal 1, TransferRequest.digest_legacy_confirmation_tokens!
    assert_equal 0, TransferRequest.digest_legacy_confirmation_tokens!

    assert_equal @offen, TransferRequest.find_by_player_confirmation_token('nachzuegler-456')
    assert_nil plaintext(@offen)
    assert_equal gueltiger_digest, @beendet.reload.player_confirmation_token_digest,
                 'ein vorhandener Digest wird nicht ueberschrieben'
  end

  test 'neue Antraege schreiben keinen Klartext in die alte Spalte' do
    assert_nil plaintext(@offen)
    assert_not_nil @offen.reload.player_confirmation_token_digest
  end
end
