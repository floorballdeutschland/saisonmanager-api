# lib/tasks/attach_release_seasons.rake
#
# Stellt die laufenden Freigaben auf die Regel aus api#1062 um: gültig bis zum
# Saisonwechsel, formal bis 31.07. (SPO § 2).
#
# Bis api#1062 endete eine Freigabe fest am 15.07., 00:00 Uhr (Serverzeit), gesetzt
# von `PlayersController#add_additional_club` und
# `TransferRequest#add_secondary_club_membership!` als `Date.new(jahr, 7, 15).to_time`.
# Neue Freigaben tragen seit api#1062 das formale Ende (31.07., 23:59:59 Ortszeit)
# und zusätzlich ihre Saison (siehe Player::RELEASE_SEASON_KEY).
#
# Der Lauf nimmt sich nur Freigaben vor, die
#   - Zweitvereins-Einträge sind (`home_club: false`),
#   - noch keinen Saisonbezug tragen,
#   - genau auf dem regulären alten Ende der laufenden Saison stehen (15.07. des
#     Endjahrs, 00:00 Uhr) und damit weder vorzeitig beendet noch von Hand
#     anders befristet wurden.
#
# Für sie setzt er `valid_until` und das formale Ende auf das neue Ende der
# laufenden Saison und hängt die laufende Saison an. Alles andere bleibt
# unverändert und wird gezählt, nie geraten.
#
# Dry-Run (Standard):
#   bundle exec rails transfers:attach_release_seasons
# Ausführen:
#   bundle exec rails transfers:attach_release_seasons DRY_RUN=false

# Wie `_release_regulaeres_ende?` in backfill_profile_releases.rake: in der
# Zeitzone gelesen, die der Wert selbst trägt. `Date#to_time` schrieb in der
# Zeitzone des Prozesses, Mitternacht steht also in jedem Fall als 00:00:00 da.
def _release_alte_ende?(roh, endjahr)
  zeitpunkt = Time.parse(roh.to_s)
  zeitpunkt.year == endjahr && zeitpunkt.month == 7 && zeitpunkt.day == 15 &&
    zeitpunkt.hour.zero? && zeitpunkt.min.zero? && zeitpunkt.sec.zero?
rescue ArgumentError, TypeError
  false
end

namespace :transfers do
  desc 'Laufende Freigaben auf "gültig bis zum Saisonwechsel" umstellen (api#1062)'
  task attach_release_seasons: :environment do
    dry_run = ENV.fetch('DRY_RUN', 'true') != 'false'
    saison_id = Setting.current_season_id.to_i
    startjahr = Setting.season_start_year(saison_id)
    abort "Saison #{saison_id}: kein lesbares Startjahr im Namen -- Abbruch" if startjahr.nil?

    endjahr = startjahr + 1
    formal_tag = Setting.deadline_in_season('secondary_club_valid_until', saison_id)
    formales_ende = Setting.berlin_zone.local(formal_tag.year, formal_tag.month, formal_tag.day).end_of_day

    puts "#{dry_run ? 'PROBELAUF' : 'AUSFÜHRUNG'} -- Saison #{saison_id} (#{Setting.season_name(saison_id)})"
    puts "Altes Ende: 15.07.#{endjahr} 00:00 UTC, neues Ende: #{formales_ende.iso8601}"

    umgestellt = 0
    profile = 0
    bereits = 0
    abweichend = 0

    Player.where('players.clubs @> ?', [{ home_club: false }].to_json).find_each do |player|
      treffer = Array(player.clubs).select do |c|
        next false unless c.is_a?(Hash) && ActiveModel::Type::Boolean.new.cast(c['home_club']) == false
        next false if c['valid_until'].blank?

        if c[Player::RELEASE_SEASON_KEY].present?
          bereits += 1
          next false
        end

        next true if _release_alte_ende?(c['valid_until'], endjahr)

        # Andere Saison, vorzeitig beendet oder von Hand befristet: bleibt. Gezählt
        # werden nur die, die noch laufen.
        zeit = begin
          Time.zone.parse(c['valid_until'].to_s)
        rescue ArgumentError, TypeError
          nil
        end
        abweichend += 1 if zeit && zeit > Time.current
        false
      end
      next if treffer.empty?

      treffer.each do |c|
        puts "Profil #{player.id}: Verein #{c['club_id']} #{c['valid_until']} -> #{formales_ende.iso8601}"
        next if dry_run

        c['valid_until'] = formales_ende
        c[Player::RELEASE_FORMAL_END_KEY] = formales_ende
        c[Player::RELEASE_SEASON_KEY] = saison_id
      end
      player.save!(validate: false) unless dry_run

      umgestellt += treffer.size
      profile += 1
    end

    puts "#{dry_run ? 'Würde umstellen' : 'Umgestellt'}: #{umgestellt} Freigaben in #{profile} Profilen"
    puts "Schon mit Saisonbezug: #{bereits}"
    puts "Laufend, aber nicht auf dem regulären Ende (unverändert, bitte prüfen): #{abweichend}"
    puts 'Probelauf -- nichts gespeichert. Ausführen mit DRY_RUN=false' if dry_run
  end
end
