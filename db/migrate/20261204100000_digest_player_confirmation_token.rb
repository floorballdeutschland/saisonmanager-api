# Der Bestaetigungslink der Person (Transfer-/Freigabeantrag) lag als einziges
# Token im Projekt im Klartext in der Datenbank. Wie die uebrigen Tokens steht
# jetzt nur noch sein SHA-256-Digest dort; der Klartext existiert allein beim
# Erzeugen der Mail.
#
# Zweistufig, weil deploy.sh migriert, waehrend der alte rails-api-Container
# noch antwortet. Der alte Code liest und schreibt die Klartextspalte; fehlte
# sie, liefe er bis zum Neustart bei jedem neuen Antrag und jeder
# Statusaenderung in einen 500. Deshalb bleibt die Spalte hier stehen (das
# Modell ignoriert sie) und wird nur geleert. Entfernt wird sie in einem
# spaeteren Release, dessen Migration vorher dieselbe Umrechnung noch einmal
# ausfuehren muss.
#
# Vorhandene Tokens werden umgerechnet, damit bereits verschickte Links gueltig
# bleiben. Postgres kennt sha256() seit Version 11; das Ergebnis ist derselbe
# Hex-Digest wie Digest::SHA256.hexdigest. Nachzuegler, die der alte Code im
# Deploy-Fenster noch anlegt, sammelt TransferRequest.digest_legacy_confirmation_tokens!
# ein (rake transfer_requests:digest_legacy_confirmation_tokens).
class DigestPlayerConfirmationToken < ActiveRecord::Migration[7.2]
  def up
    add_column :transfer_requests, :player_confirmation_token_digest, :string
    add_index :transfer_requests, :player_confirmation_token_digest, unique: true
    execute <<~SQL.squish
      UPDATE transfer_requests
      SET player_confirmation_token_digest = encode(sha256(convert_to(player_confirmation_token, 'UTF8')), 'hex')
      WHERE player_confirmation_token <> '' AND player_confirmation_token_digest IS NULL
    SQL
    execute 'UPDATE transfer_requests SET player_confirmation_token = NULL WHERE player_confirmation_token IS NOT NULL'
  end

  # Der Klartext ist nach `up` verloren. Offene Links muessen nach einem
  # Rueckbau neu verschickt werden.
  def down
    remove_index :transfer_requests, :player_confirmation_token_digest
    remove_column :transfer_requests, :player_confirmation_token_digest
  end
end
