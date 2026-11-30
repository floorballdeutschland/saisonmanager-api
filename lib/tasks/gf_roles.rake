# lib/tasks/gf_roles.rake
#
# Abgleich der Erst-/Zweitlizenz-Zuordnung über den Bestand (#891).
#
# Seit #891 gleicht Player#reconcile_gf_roles die Rollen bei jedem Speichern
# eines Profils ab. Altfälle bleiben stehen, bis das Profil zufällig wieder
# gespeichert wird: Rollen an ungültigen, beantragten, Jugend- oder
# Pokal-Lizenzen und Zweitlizenzen ohne Erstlizenz. Dieser Lauf holt das für
# die laufende und künftige Saisons nach. Pflicht nach dem Deployment.
#
# SICHER PER DEFAULT: nur Report. Schreiben erst mit APPLY=1.
#   rake gf_roles:reconcile            # Probelauf, schreibt nichts, verschickt nichts
#   rake gf_roles:reconcile APPLY=1    # schreibt; Umwandlungen benachrichtigen den Verein
#
# Meldungen (mehrere Erstlizenzen usw.) stehen im Report. Eine Mail an die
# Lizenzstelle geht dafür nicht heraus, weil der Zustand nicht mit diesem Lauf
# entsteht. Die Liste aus dem Report also selbst weitergeben.

namespace :gf_roles do
  desc '#891: Erst-/Zweitlizenz-Zuordnung über den Bestand abgleichen (Default Probelauf, APPLY=1 schreibt)'
  task reconcile: :environment do
    apply = ENV['APPLY'].present?
    current = Setting.current_season_id.to_i
    puts apply ? 'APPLY: schreibt' : 'PROBELAUF: schreibt nichts'

    changed = 0
    anomalies = 0
    scope = Player.where(<<~SQL.squish)
      EXISTS (SELECT 1 FROM jsonb_array_elements(players.licenses) AS l
              WHERE l->>'gf_role' IS NOT NULL)
    SQL

    scope.find_each do |player|
      changes = player.reconcile_gf_roles
      found = player.gf_role_anomalies(player.licenses).select { |season, _, _| season.to_i >= current }

      changes.each { |license_id, source| puts "  Spieler #{player.id}: Lizenz #{license_id} → #{source}" }
      found.each { |season, female, kind| puts "  Spieler #{player.id}: MELDUNG #{kind} (Saison #{season}, #{female ? 'Damen' : 'Herren'})" }
      anomalies += found.size
      next if changes.empty?

      changed += 1
      next unless apply

      # Frisch geladen statt `player` weiter zu benutzen: Der Probelauf oben
      # hat dort schon Mails vorgemerkt, die sonst beim Speichern doppelt
      # herausgingen. Gespeichert wird über den Callback, der dieselben
      # Änderungen noch einmal ableitet und nach dem Commit benachrichtigt.
      fresh = Player.find(player.id)
      fresh.licenses_will_change!
      fresh.save!(validate: false)
    end

    puts "#{changed} Profile #{apply ? 'geändert' : 'würden geändert'}, #{anomalies} Meldungen"
  end
end
