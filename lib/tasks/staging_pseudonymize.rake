# lib/tasks/staging_pseudonymize.rake
#
# Pseudonymisierung des Prod-Klons auf der STAGING-Datenbank. Läuft im
# Refresh-Skript (saisonmanager-docker: scripts/staging-db-refresh.sh) direkt
# nach dem Restore, vor allem anderen. Was geändert wird, steht in
# lib/staging/pseudonymization.rb und lib/staging/storage_files.rb.
#
#   bundle exec rails staging:pseudonymize          Datenbank
#   bundle exec rails staging:storage_keep_list     Zeilen "KEEP <pfad>" der echten Dateien
#   bundle exec rails staging:storage_placeholders  Platzhalter für alle anderen Dateien
#
# SCHUTZ: Wie staging:prune_limited_users nur gegen die Staging-DB (verbundener
# Host muss 'staging' enthalten). Gegen Prod bricht jeder Task ab, bevor er
# etwas liest oder ändert.

require Rails.root.join('lib/staging/pseudonymization').to_s
require Rails.root.join('lib/staging/storage_files').to_s

namespace :staging do
  staging_guard = lambda do |task_name|
    host = ActiveRecord::Base.connection_db_config.configuration_hash[:host].to_s
    next if host.include?('staging')

    abort "ABBRUCH: staging:#{task_name} läuft nur gegen die Staging-DB " \
          "(verbundener Host muss 'staging' enthalten, ist: #{host.inspect})."
  end

  desc 'Pseudonymisiert Namen, Geburtsdaten, Mailadressen und Freitexte auf der Staging-DB.'
  task pseudonymize: :environment do
    staging_guard.call('pseudonymize')
    log = ->(msg) { puts "[staging:pseudonymize] #{msg}" }
    started = Time.current
    Staging::Pseudonymization.new(log: log).run!
    log.call("fertig in #{(Time.current - started).round} s")
  end

  desc 'Gibt die Dateipfade aus, die echt von Prod kopiert werden (Logos, Banner, Vorlagen).'
  task storage_keep_list: :environment do
    staging_guard.call('storage_keep_list')
    Staging::StorageFiles.new.keep_paths.each { |path| puts "KEEP #{path}" }
  end

  desc 'Schreibt Platzhalter für alle Dateien außer Logos, Bannern und Vorlagen.'
  task storage_placeholders: :environment do
    staging_guard.call('storage_placeholders')
    count = Staging::StorageFiles.new.write_placeholders!
    puts "[staging:storage_placeholders] #{count} Platzhalter geschrieben"
  end
end
