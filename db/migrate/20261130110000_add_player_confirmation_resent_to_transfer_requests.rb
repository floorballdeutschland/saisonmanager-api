# Wer die Bestätigungsmail an die Person zuletzt erneut gesendet hat, und wann (#916).
# Nachweis bei einer Beschwerde der Person und Grundlage der Drossel: Ohne sie
# könnte ein Vereinsmanager die Person per Klick beliebig oft anschreiben.
class AddPlayerConfirmationResentToTransferRequests < ActiveRecord::Migration[7.2]
  def change
    add_column :transfer_requests, :player_confirmation_resent_at, :datetime
    add_column :transfer_requests, :player_confirmation_resent_by, :integer
  end
end
