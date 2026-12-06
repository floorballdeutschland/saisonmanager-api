# Einmal nach dem Deploy von 20261204100000_digest_player_confirmation_token
# laufen lassen (api#976): Die Migration rechnet den Bestand um, waehrend der
# alte Container noch antwortet. Was er bis zum Neustart an Bestaetigungslinks
# im Klartext anlegt, sammelt dieser Task ein. Idempotent, also gefahrlos
# wiederholbar.
#
#   docker exec saisonmanager_rails_api bundle exec rake \
#     transfer_requests:digest_legacy_confirmation_tokens RAILS_ENV=production
namespace :transfer_requests do
  desc 'Bestaetigungslinks aus der alten Klartextspalte in Digests umrechnen und die Spalte leeren'
  task digest_legacy_confirmation_tokens: :environment do
    count = TransferRequest.digest_legacy_confirmation_tokens!
    puts "#{count} Bestaetigungslink(s) umgerechnet, Klartextspalte geleert."
  end
end
