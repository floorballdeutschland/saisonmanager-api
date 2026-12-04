# Der Bestaetigungslink der Person (Transfer-/Freigabeantrag) lag als einziges
# Token im Projekt im Klartext in der Datenbank. Wie die uebrigen Tokens steht
# jetzt nur noch sein SHA-256-Digest dort; der Klartext existiert allein beim
# Erzeugen der Mail.
#
# Vorhandene Tokens werden umgerechnet, damit bereits verschickte Links gueltig
# bleiben. Die Umrechnung laeuft in SQL (pgcrypto ist nicht noetig, Postgres
# kennt sha256() seit Version 11) und liefert denselben Hex-Digest wie
# Digest::SHA256.hexdigest.
class DigestPlayerConfirmationToken < ActiveRecord::Migration[7.2]
  def up
    add_column :transfer_requests, :player_confirmation_token_digest, :string
    execute <<~SQL.squish
      UPDATE transfer_requests
      SET player_confirmation_token_digest = encode(sha256(convert_to(player_confirmation_token, 'UTF8')), 'hex')
      WHERE player_confirmation_token IS NOT NULL AND player_confirmation_token <> ''
    SQL
    add_index :transfer_requests, :player_confirmation_token_digest, unique: true
    remove_index :transfer_requests, :player_confirmation_token
    remove_column :transfer_requests, :player_confirmation_token
  end

  # Der Klartext ist nach `up` verloren. Zurueck geht nur die Spalte, die
  # offenen Links muessen dann neu verschickt werden.
  def down
    add_column :transfer_requests, :player_confirmation_token, :string
    add_index :transfer_requests, :player_confirmation_token, unique: true
    remove_index :transfer_requests, :player_confirmation_token_digest
    remove_column :transfer_requests, :player_confirmation_token_digest
  end
end
