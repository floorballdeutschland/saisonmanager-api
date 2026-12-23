# lib/tasks/sg_without_flag.rake
#
# Bestand vor dem Produktivgang zählen (api#891 Abschnitt 4, Review 23.12.2026):
# Mannschaften mit eingetragenen SG-Partnern (`syndicate_clubs`), aber ohne das
# SG-Flag (`syndicate`). Die neue Lesart (Team#all_club_ids) nimmt Partner nur
# mit Flag mit; ohne Flag zählen sie nicht als beteiligte Vereine (Freigabe,
# Zustimmungen, Kontingent). Die Liste ist Grundlage für die Klärung mit den
# Verbänden. Schreibt nichts.
#
# Aufruf: rake teams:sg_without_flag SEASON=18
namespace :teams do
  desc 'Mannschaften mit SG-Partnern ohne SG-Flag auflisten (SEASON=…, nur lesend)'
  task sg_without_flag: :environment do
    season = (ENV['SEASON'].presence || Setting.current_season_id).to_s
    teams = Team.joins(:league).where(leagues: { season_id: season })
                .where(syndicate: [false, nil]).where.not(syndicate_clubs: [])
                .includes(:league, :club).order('leagues.game_operation_id, teams.name')
    clubs = Club.where(id: teams.flat_map(&:syndicate_clubs).uniq).index_by(&:id)
    puts "Saison #{season}: #{teams.size} Mannschaften mit SG-Partnern ohne SG-Flag"
    teams.group_by { |t| t.league&.game_operation_id }.each do |go_id, list|
      puts "Spielbetrieb #{go_id || '-'} (#{list.size}):"
      list.each do |t|
        partners = t.syndicate_clubs.map { |id| clubs[id]&.name || "##{id}" }.join(', ')
        puts "  Team #{t.id} #{t.name} (#{t.league&.name}), Verein #{t.club&.name}, Partner: #{partners}"
      end
    end
  end
end
