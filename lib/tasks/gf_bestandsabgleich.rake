# lib/tasks/gf_bestandsabgleich.rake
#
# Bestandsabgleich der Erst-/Zweitlizenz nach dem Deployment (api#891, Abschnitt
# „Datenbereinigung und Prüfläufe“). Der before_save-Abgleich greift nur, wenn
# ein Profil gespeichert wird; Altfälle bleiben sonst stehen.
#
# Je Person mit Lizenzen der Saison:
#   1. Tauscheinträge prüfen (Regel aus gf_rollen_bereinigung.rb vom 11.11.2026):
#      Ein `swap`, vor dem weder die Lizenz noch eine dabei umgebuchte
#      Partnerlizenz eine manuelle Rolle hatte, war eine Erstzuordnung
#      → `source: 'assign'`, `corrected_from: 'swap'`.
#   2. Paare aus dem Bestand: nur aus genau zwei erteilten Ligalizenzen mit
#      Erst- und Zweitlizenz (Ereignis `assign`, Grund `legacy`); die echten
#      Tausche der Saison als Ereignis `swap`, damit der Zähler stimmt.
#   3. Zentraler Abgleich (PlayerGfRoles) ohne Mails: Rollen außerhalb des
#      Ligenwettbewerbs (not_adult/not_league, darunter die Fälle FD-Pokal Damen
#      aus gf_pokal_spieler_umstellung.rb), an nicht erteilten Lizenzen, an
#      Kopien; Umwandlung Zweit → Erst. Paare, die dabei durch not_league oder
#      not_adult enden, zählen nicht als Kombination der Saison.
#   4. Meldungen: zwei erteilte Ligalizenzen ohne Rolle, Erstlizenz neben
#      Ligalizenz ohne Rolle, mehrere Erst- bzw. Zweitlizenzen, mehr als zwei
#      GF-Erwachsenenlizenzen; Kandidaten für Schein-Tausche (#1061): Tausch,
#      bei dem die Partnerlizenz durch Transfer ungültig war.
#
# Personen- und Lizenz-IDs stehen nur in der Ausgabe (nicht in Issues).
#
# Aufruf: rake gf:bestandsabgleich SEASON=18 USER_ID=33            (Probelauf, Rollback)
#         rake gf:bestandsabgleich SEASON=18 USER_ID=33 APPLY=1    (schreibt)
#         AUSLASSEN=ID,ID  Personen nur melden, nicht ändern
namespace :gf do
  desc 'Bestandsabgleich Erst-/Zweitlizenz (SEASON=…, USER_ID=…, APPLY=1 schreibt)'
  task bestandsabgleich: :environment do
    GfBestandsabgleich.new(
      season_id: (ENV['SEASON'].presence || Setting.current_season_id).to_i,
      user_id: ENV['USER_ID'].presence&.to_i,
      apply: ENV['APPLY'] == '1',
      skip_ids: ENV['AUSLASSEN'].to_s.split(',').map(&:to_i).to_set,
      out: $stdout
    ).run
  end
end
