# Baut die Rohzeilen aller Saisons fuer ScorerRanking vor (feedback#81). Ohne
# Vorwaermen rechnet der erste Abruf der Laufbahn-Rangliste oder der
# Spielersuche nach einem Release oder nach Ablauf alle Saisons im Request.
#
# Gedacht fuer den Crontab des Prod-Servers (nicht eingetragen, siehe
# CLAUDE.md "Cronjobs"), z. B. taeglich nachts:
#   docker exec saisonmanager_rails_api bundle exec rake scorer_ranking:warm RAILS_ENV=production
namespace :scorer_ranking do
  desc 'Cache der Scorer-Rangliste fuer alle Saisons vorwaermen'
  task warm: :environment do
    started = Time.current
    ScorerRanking.warm!
    puts "Scorer-Rangliste vorgewaermt in #{(Time.current - started).round(1)} s"
  end
end
