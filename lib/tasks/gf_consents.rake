# Löschfrist für Formulare und Namen der Zustimmung zum Zweitlizenz- und
# Tauschantrag (#1087), Regel in GfConsentPurge. Probelauf ist der Standard.
#
# Cron (Prod, UTC): monatlich, z. B.
#   0 3 2 * * docker exec saisonmanager_rails_api bundle exec rake gf:purge_consent_documents APPLY=1 RAILS_ENV=production >> /var/log/gf_consent_purge.log 2>&1
namespace :gf do
  desc 'Formulare und Namen abgelaufener GF-Zustimmungen löschen (Probelauf; APPLY=1 schreibt)'
  task purge_consent_documents: :environment do
    apply = ENV['APPLY'] == '1'
    purge = GfConsentPurge.new
    due = purge.due
    puts "GF-Zustimmungen löschen#{' (Probelauf)' unless apply} am #{Time.current.iso8601}: #{due.size} fällig, " \
         "davon #{due.count { |c| c.document.attached? }} mit Formular"
    # Nur IDs und Stichtag, keine Namen im Log.
    failed = 0
    due.each do |consent|
      puts "  Antrag #{consent.gf_license_request_id}, Zustimmung #{consent.id}, " \
           "Stichtag #{GfConsentPurge.due_on(consent).iso8601}"
      purge.purge!(consent) if apply
    rescue StandardError => e
      # Ein Fehler (etwa am Dateispeicher) hält die übrigen nicht auf; der
      # nächste Lauf versucht es erneut.
      failed += 1
      puts "  Zustimmung #{consent.id}: FEHLER #{e.class}"
    end
    abort "#{failed} Zustimmungen nicht gelöscht." if failed.positive?
  end
end
