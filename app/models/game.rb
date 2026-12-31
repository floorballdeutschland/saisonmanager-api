class Game < ApplicationRecord
  # Betreuerplätze im Spielbericht (Betreuer 1 bis 5).
  MAX_COACHES = 5

  # Ab dieser Saison stehen die Betreuer im öffentlichen Spielbericht. 18 ist
  # 2026/2027; die Saison-IDs laufen fortlaufend, der Wert bleibt deshalb fest
  # und wandert nicht mit Setting.current_season_id mit.
  #
  # Für die Altsaisons bleibt die Liste bewusst leer: Dort ist der Bestand
  # lückenhaft (der Altdaten-Import kennt nur den zusammengesetzten Namen, viele
  # Berichte haben gar keine Betreuer) und wird nicht nachgezogen. Eine
  # halbvolle Liste sähe aus wie eine Aussage darüber, wer dabei war.
  COACHES_PUBLIC_FROM_SEASON_ID = 18

  # Zeitzone des Spielbetriebs. Anpfiffzeiten sind deutsche Ortszeit, nicht die
  # Zone der Anwendung (UTC), und die ICS-Dateien müssen das auch sagen.
  ICAL_TIMEZONE = 'Europe/Berlin'.freeze

  # Änderungshistorie der Stammdaten (#921): Spieltag, Teams, Spielnummer,
  # Anstoß, Serie, Autobelegung. Der Spielbericht (Aufstellung, Ereignisse,
  # Unterschriften) löst keine Version aus; er wird live und oft geschrieben und
  # hat eigene Nachweise (record_updated_by).
  HISTORY_ATTRIBUTES = %w[
    game_day_id home_team_id guest_team_id game_number start_time
    series_title series_number group_identifier decides_place playoff
    home_team_filling_rule home_team_filling_parameter
    guest_team_filling_rule guest_team_filling_parameter
  ].freeze
  # Nicht in die gespeicherte Fassung: die großen Berichtsspalten, Freitexte
  # mit Personenbezug und der Digest des Widerspruchslinks. Die Historie soll
  # Stammdaten belegen und keine Kopien von Spielberichten anhäufen.
  HISTORY_SKIPPED_ATTRIBUTES = %w[
    events players starting_players home_team_coaches guest_team_coaches awards
    checklist_answers checklist_veto_answers checklist_veto_token_digest protest_parties
    record_comment referee_notes report_review_comment special_event_string notice_string
    referee1_string referee2_string nominated_referee_string time_keeper_string
    record_keeper_string home_timeout_string guest_timeout_string
  ].freeze
  has_paper_trail only: HISTORY_ATTRIBUTES, skip: HISTORY_SKIPPED_ATTRIBUTES

  belongs_to :home_team, class_name: 'Team', optional: true
  belongs_to :guest_team, class_name: 'Team', optional: true
  belongs_to :game_day, inverse_of: :games
  has_one :referee_assignment, dependent: :destroy
  has_one :game_referee_report, dependent: :destroy
  has_one :game_scan, dependent: :destroy
  has_many :game_protests, dependent: :destroy
  has_one :proceeding_proposal, dependent: :destroy
  has_many :referee_feedbacks, dependent: :destroy
  # Ohne dependent: :destroy blieben beim Löschen eines Spiels (Spielplan-
  # Re-Import löscht Spieltage samt Spielen) Einladungen mit gültigem Token und
  # personenbezogener Adresse zurück, deren Aufruf am fehlenden Spiel scheitert.
  has_many :referee_feedback_invitations, dependent: :destroy
  has_many :referee_feedback_dismissals, dependent: :delete_all
  # Tabletmodus (api#816). Der Fremdschlüssel löscht ohnehin mit, das hier
  # deckt den Weg über `destroy` ohne Einzelabfragen ab.
  has_many :game_shots, dependent: :delete_all
  # Links zum Kalibrieren (fe#560): gehen mit dem Spiel, sonst blockiert der
  # Fremdschlüssel das Löschen.
  has_many :tablet_highlight_requests, dependent: :delete_all

  # Spiele eines Schiris. Kanonisch über die stabile Referee-PK in
  # officiating_referee_ids (Fundament #45); referee_ids (Lizenznummer) bleibt als
  # Übergangs-Fallback, bis der Backfill (rake referees:backfill_officiating_ids)
  # alle Alt-Spiele rückbefüllt hat.
  scope :by_referee_id, lambda { |referee_id|
    where('? = ANY(officiating_referee_ids) OR ? = ANY(referee_ids)', referee_id, referee_id)
  }
  scope :by_referee_name, lambda { |referee_name|
                            where('referee1_string LIKE :refname OR referee2_string LIKE :refname', refname: "%#{referee_name}%")
                          }

  scope :by_team_id, ->(team_id) { where('home_team_id = ? OR guest_team_id = ?', team_id, team_id) }

  # Alles, was #ical anfasst: Spieltag (Datum), Halle (Ort), Liga und
  # Spielbetrieb (Titel und Link) sowie beide Mannschaften (Namen).
  #
  # Ohne dieses Preloading kostet ein Kalender je Spiel rund sechs Abfragen –
  # bei einer Mannschaft mit 25 Spielen also über 150. Kalender-Abos rufen
  # regelmäßig von selbst ab und brauchen keinen API-Schlüssel, der Abruf läuft
  # damit unbeaufsichtigt und dauerhaft. Genau dieses Muster stand hinter den
  # rund 70.000 N+1-Meldungen im Spielplan (api#288).
  scope :with_ical_associations, lambda {
    includes(:home_team, :guest_team, game_day: [:arena, { league: :game_operation }])
  }

  scope :match_record_closed, -> { where(game_status: %w[match_record_closed finalized]) }

  scope :match_record_not_closed, -> { where.not(game_status: %w[match_record_closed finalized]) }

  # Ob ein neu angelegtes Spiel dieser Liga gleich für die Personenebene markiert
  # wird (Verbandsoption „Standardmäßig durch Ansetzer*in"). Beide Anlege-Wege –
  # GamesController#create und der Spielplan-Import (LeaguesController#
  # rebuild_schedule!) – fragen hier, damit sie nicht auseinanderlaufen.
  def self.person_level_assignment_default_for?(league)
    league&.person_level_assignment_default? || false
  end

  # Darf ein Spiel dieser Liga überhaupt für die Personenebene markiert werden?
  # Ohne diese Prüfung entsteht über einen direkten API-Aufruf (oder ein noch
  # nicht ausgeliefertes Frontend) ein Spiel, das im reduzierten Modus gesperrt
  # ist, mangels Ansetzer-Rolle aber auch dort niemand bearbeiten kann – nur ein
  # globaler Admin käme wieder heran.
  def self.person_level_assignment_allowed_for?(league)
    league&.referee_assignment_mode == :person
  end

  # „Begonnen oder gespielt" – deckt gestartete/beendete Spiele, angelegte
  # Spielberichte und abgeschlossene Berichte ab. Wird genutzt, um zu
  # entscheiden, ob der Spielplan einer Liga per Re-Import noch komplett
  # ersetzt werden darf (siehe LeaguesController#admin_schedule_import_games).
  scope :played_or_started, lambda {
    where("started OR ended OR game_ended OR record_created_at IS NOT NULL OR game_status IN ('match_record_closed', 'finalized')")
  }

  scope :has_autofill_condition, lambda {
                                   where('(home_team_filling_rule IS NOT NULL AND home_team_filling_parameter IS NOT NULL) OR (guest_team_filling_rule IS NOT NULL AND guest_team_filling_parameter IS NOT NULL)')
                                 }

  scope :not_started, lambda {
                        where('(game_status IS NULL OR game_status = ?) AND legacy = false', 'pregame')
                      }

  before_save :correct_teams!
  # Ein von Hand festgesetztes Forfait-Ergebnis gehoert zur kampflosen Wertung.
  # Faellt die Wertung weg, muss es mit ihr verschwinden -- sonst stuende es
  # unsichtbar in der Zeile und wuerde bei der naechsten Forfait-Wertung
  # ungefragt wieder gelten.
  before_save :clear_forfait_goals_without_forfait
  # Tabelle/Scorer/Spielplan einer Liga werden aus den Spiel-JSONB-Spalten
  # (events/players/game_status …) berechnet und im Controller gecacht. Jede
  # Spieländerung – Ergebniseingabe, Statuswechsel, Autofill, Löschung – muss
  # diese Caches der zugehörigen Liga invalidieren, daher zentral hier statt in
  # jeder Controller-Action.
  after_commit :flush_league_caches

  # Freitext-Spielinformationen des Ansetzers: ausschließlich für die
  # ansetzenden Rollen und – nach dem Veröffentlichen – für das angesetzte
  # Gespann bestimmt, nie für Mannschaften oder die Öffentlichkeit.
  REFEREE_NOTES_ATTRIBUTES = %w[referee_notes referee_notes_updated_at referee_notes_updated_by].freeze

  # Prüfwert des Einspruchslinks an den Ausrichter. Er ist nur ein Hash, aber
  # mit ihm allein ließe sich ein erratener oder anderswo mitgelesener Token
  # gegenprüfen, und niemand außerhalb von GamesController#valid_veto_token?
  # braucht ihn.
  SECRET_ATTRIBUTES = %w[checklist_veto_token_digest].freeze

  # Erledigt-Vermerk der SBK (Admin::GameReportReviewsController): ein
  # Arbeitsvermerk der Spielleitung, nicht Teil des Spielberichts. Der
  # Kommentar kann Einschätzungen zum Ausrichter enthalten und geht nur über
  # die Arbeitsansicht „Spielberichte" an Admin und SBK.
  REPORT_REVIEW_ATTRIBUTES = %w[report_reviewed_at report_reviewed_by_user_id report_review_comment].freeze

  # Wer protestiert, gehört wie der Vermerk zum besonderen Ereignis zum
  # internen Teil des Spielberichts und geht nur über #hidden_elements und die
  # Arbeitsansicht der SBK hinaus, nicht über die öffentliche Spielseite.
  PROTEST_ATTRIBUTES = %w[protest_parties].freeze

  # Protestparteien in der Reihenfolge der Berichtsmaske. „other" (Andere)
  # löst nichts aus, der Vorgang läuft dann außerhalb des Systems.
  PROTEST_PARTIES = %w[host home guest referees other].freeze

  before_validation :normalize_protest_parties
  validate :protest_parties_available

  # Ein festgesetztes Forfait-Ergebnis wird immer als Paar gefuehrt: nur eine
  # Seite gesetzt hiesse, die andere aus der Liga-Vorgabe zu ergaenzen -- ein
  # Mischergebnis, das niemand so beschlossen hat.
  validate :forfait_goals_are_a_complete_pair
  validates :forfait_home_goals, :forfait_guest_goals,
            numericality: { only_integer: true, greater_than_or_equal_to: 0 },
            allow_nil: true

  # „ohne Gruppe" kam aus dem Spielformular als Text "null" an und landete so in
  # der Gruppentabelle als „Gruppe NULL" (#1044). Platzhalter und Leertext
  # heißen alle: keine Gruppe.
  GROUP_PLACEHOLDERS = %w[null undefined].freeze
  before_validation :normalize_group_identifier

  # Platzierungsspiel (#998): Der Sieger erhält diesen Platz, der Verlierer den
  # nächsten (LeagueFinalStanding). Ein Gruppenspiel entscheidet keinen Platz.
  # Das Formular schickt für ein leeres Feld '' oder 0; beides heißt „keiner".
  before_validation :normalize_decides_place
  validates :decides_place, numericality: { only_integer: true, greater_than: 0, less_than: 100 },
                            allow_nil: true
  validate :decides_place_only_without_group

  # Eine Mannschaft spielt nicht gegen sich selbst (#921; Bestand Saison 18:
  # zwei solche Spiele aus einem fehlerhaften Spielplan). Geprüft nur, wenn
  # sich eine der beiden Mannschaften ändert: Ein Altfall bleibt so für
  # Bericht und Live-Erfassung speicherbar, bis jemand die Teams korrigiert.
  validate :home_and_guest_team_differ,
           if: -> { will_save_change_to_home_team_id? || will_save_change_to_guest_team_id? }

  # Sortierschlüssel für den Anstoß in Minuten seit Mitternacht. `start_time`
  # ist eine Textspalte: Als Text käme "9:00" hinter "14:00", und ein leerer
  # Wert stünde vor allen anderen. Ohne lesbare Zeit sortiert das Spiel ans Ende.
  # Ältere Saisons schreiben die Zeit auch mit Punkt ("12.15", gut 4000 Spiele
  # auf Prod, Stand 25.11.2026).
  START_TIME_PATTERN = /\A\s*(\d{1,2})[:.](\d{2})/

  def start_time_sort_key
    match = START_TIME_PATTERN.match(start_time.to_s)
    match ? (match[1].to_i * 60) + match[2].to_i : 24 * 60
  end

  def match_record_closed?
    %w[match_record_closed finalized].include? game_status
  end

  # Unterschriften auf dem Spielberichtsbogen, die im Bericht abgehakt sein
  # müssen, mit der Bezeichnung aus der Berichtsmaske. Die Reihenfolge ist die
  # der Maske, damit die Absage die Haken in derselben Folge nennt.
  REQUIRED_SIGNATURES = {
    'time_keeper_signed' => 'Zeitnehmer/in',
    'record_keeper_signed' => 'Schriftführer/in',
    'home_captain_signed' => 'Heim',
    'guest_captain_signed' => 'Gast',
    'referee1_signed' => 'Schiedsrichter 1',
    'referee2_signed' => 'Schiedsrichter 2'
  }.freeze

  # Mindestlänge der Beschreibung eines besonderen Ereignisses, siehe
  # #special_event_description_missing?. Das Frontend prüft dieselbe Zahl.
  SPECIAL_EVENT_DESCRIPTION_MIN_LENGTH = 50

  # Die fehlenden Unterschriften als Spaltennamen, leer wenn nichts fehlt.
  # Eine Regel für beide Stellen: die Sperre beim Abschließen des Berichts
  # (GamesController#set_game_status) und den Hinweis „Unterschriften fehlen"
  # in der Arbeitsansicht der SBK (Admin::GameDaysController#flags).
  #
  # Schiedsrichter 2 nur, wenn er eingetragen ist: Leitet eine Person das Spiel
  # allein, gibt es die zweite Unterschrift nicht, und der Bericht ließe sich
  # sonst nie abschließen. Ein Forfait-Spiel wurde nicht gespielt, auf seinem
  # Bogen unterschreibt niemand.
  def missing_signatures
    return [] if forfait?

    REQUIRED_SIGNATURES.keys.reject do |field|
      (field == 'referee2_signed' && !referee2_present?) || self[field]
    end
  end

  def missing_signature_labels
    missing_signatures.map { |field| REQUIRED_SIGNATURES[field] }
  end

  # Ausrichter als eigene Partei nur, wenn er nicht das Heimteam stellt. Sonst
  # wäre derselbe Verein zweimal wählbar und bekäme zwei Links.
  def host_separate_from_home?
    host_club_id = game_day&.club_id
    host_club_id.present? && host_club_id != home_team&.club_id
  end

  def available_protest_parties
    PROTEST_PARTIES.reject { |party| party == 'host' && !host_separate_from_home? }
  end

  def protest_party_label(party)
    case party
    when 'host' then "Ausrichter (#{game_day&.club&.name})"
    when 'home'
      host_separate_from_home? ? "Heimteam (#{home_team&.name})" : "Heimteam / Ausrichter (#{home_team&.name})"
    when 'guest' then "Gastteam (#{guest_team&.name})"
    when 'referees' then 'Schiedsrichter*innen'
    when 'other' then 'Andere'
    else party.to_s
    end
  end

  def protest_party_options
    available_protest_parties.map { |party| { key: party, label: protest_party_label(party) } }
  end

  # Haken „Protest" ohne gewählte Partei: Dann geht beim Abschluss keine Mail
  # raus, und niemand weiß, wer protestiert hat.
  def protest_parties_missing?
    protest? && Array(protest_parties).empty?
  end

  # Absage beim Abschluss (GamesController#set_game_status), oder nil. Wie bei
  # den Unterschriften nicht für Admin und SBK.
  def protest_parties_error
    return nil unless protest_parties_missing?

    'Der Spielbericht kann nicht abgeschlossen werden: Es ist ein Protest angehakt, aber keine ' \
      'Protestpartei ausgewählt. Wähle unter „Sonstige Ereignisse“ aus, wer Protest eingelegt hat ' \
      '(bei einer Partei, die nicht aufgeführt ist, „Andere“).'
  end

  # Im Tabletmodus erfasst? Davon hängt ab, ob die öffentliche Spielseite die
  # ausführliche Statistik und die Highlights zeigt, nicht von einer
  # Einstellung (fe#344).
  def tablet_capture?
    tablet_capture_at.present?
  end

  # Wurde fuer dieses Spiel ein Forfait-Ergebnis von Hand festgesetzt?
  def forfait_goals_set?
    forfait? && forfait_home_goals.present? && forfait_guest_goals.present?
  end

  # Die Notiz darf nicht über eine pauschale Serialisierung des Datensatzes
  # nach außen gelangen – etwa über `render json: game` im Spielbericht, den die
  # Spielleitung des Heimvereins bedient. Deshalb fliegt sie hier grundsätzlich
  # aus as_json/to_json; wer sie ausliefern darf, liest sie explizit über
  # #referee_notes (siehe Admin::RefereeAssignmentsController,
  # RefereeGameDayConfirmationsController). Für den Erledigt-Vermerk der SBK
  # gilt dasselbe, ihn liefert nur Admin::GameDaysController#report_overview.
  # Ebenso für SECRET_ATTRIBUTES.
  def serializable_hash(options = nil)
    options = (options || {}).dup
    unless options[:only]
      options[:except] = Array(options[:except]) + REFEREE_NOTES_ATTRIBUTES + REPORT_REVIEW_ATTRIBUTES +
                         SECRET_ATTRIBUTES + PROTEST_ATTRIBUTES
    end
    super(options)
  end

  # Nur wer für dieses Spiel veröffentlicht angesetzt ist, darf die Notiz sehen:
  # die beiden Schiedsrichter und der Schiedsrichtercoach. Vor dem
  # Veröffentlichen ist die Ansetzung noch Entwurf, also auch die Notiz nicht
  # zugestellt.
  def referee_notes_visible_to?(referee)
    return false if referee.nil?

    assignment = referee_assignment
    return false unless assignment&.status == 'published'

    [assignment.referee1_id, assignment.referee2_id, assignment.coach_id].compact.include?(referee.id)
  end

  def league
    game_day.league
  end

  # Landesverband, dessen Einstellungen für dieses Spiel gelten: der LV des
  # Spielbetriebs, dem die Liga gehört.
  #
  # Nicht der LV des Ausrichtervereins. Die Zuständigkeit folgt der Liga, nicht
  # dem Hallenstandort: Eine Landes-SBK verantwortet ausschließlich den
  # Spielbetrieb ihrer eigenen Ligen. Dass ein Bundesligaspiel physisch in der
  # Halle eines Vereins aus einem anderen LV stattfindet, gibt diesem LV keine
  # Entscheidungsbefugnis über Spielbericht, Checkliste oder Berichtsworkflow.
  #
  # Delegiert an League#state_association, damit die Auflösung nur an einer
  # Stelle steht.
  def state_association
    league&.state_association
  end

  def report_form_workflow_enabled?
    state_association&.effective_report_form_email_enabled || false
  end

  # Laesst der Landesverband dieser Liga das Aufstellen mit einem gestellten,
  # aber noch nicht entschiedenen Lizenzantrag zu?
  #
  # Ueber die Liga und nicht ueber den Verein des Teams: Zustaendig fuer den
  # Spielbetrieb einer Liga ist allein deren Verband. Eine Mannschaft, die
  # zusaetzlich im Pokal eines anderen Verbands antritt, richtet sich dort nach
  # dessen Regel -- gleiche Wahl wie bei scan_required und der Expresslizenz.
  def requested_license_playable?
    state_association&.effective_requested_license_playable || false
  end

  # Zaehlt dieser Lizenzstatus fuer dieses Spiel als spielberechtigt?
  #
  # Die eine Stelle, an der die Regel steht: Der Kader-Dialog im Frontend
  # filtert nach derselben Aussage (TeamLineupPlayerPipe), und
  # GamesController#lineup_license_warning liest sie hier nach. Nur der offene
  # Antrag kommt hinzu; „abgelehnt", „zurueckgezogen" und „gesperrt" bleiben
  # ausgeschlossen, auch wenn der Verband den Schalter gesetzt hat.
  def license_status_playable?(status_id)
    return true if status_id.to_i == License::APPROVED

    status_id.to_i == License::REQUESTED && requested_license_playable?
  end

  def home_team_name
    home_team&.name
  end

  def home_team_player_number
    players&.dig('home')&.map { |p| { p['trikot_number'] => p['player_id'] } }&.reduce(&:merge)
  end

  def guest_team_name
    guest_team&.name
  end

  def guest_team_player_number
    players&.dig('guest')&.map { |p| { p['trikot_number'] => p['player_id'] } }&.reduce(&:merge)
  end

  # Friert die zum Schreibzeitpunkt gültigen Straf-Labels (Mapping, Name,
  # Code, Beschreibung) ins Event-JSONB ein. Dadurch bleiben historische
  # Spielberichte ohne Live-Lookup auf Setting.penalties/penalty_codes lesbar,
  # und alte Strafcodes lassen sich gefahrlos deaktivieren oder entfernen.
  FROZEN_PENALTY_KEYS = %w[penalty_mapping penalty_name penalty_code penalty_code_description].freeze

  def self.freeze_penalty_labels(event)
    unless event['penalty_id'].present?
      FROZEN_PENALTY_KEYS.each { |k| event.delete(k) }
      return event
    end

    penalty = Setting.current.penalties[event['penalty_id'].to_s]
    if penalty.present?
      event['penalty_mapping'] = penalty['mapping'] if penalty['mapping'].present?
      event['penalty_name'] = penalty['name'] if penalty['name'].present?
    end

    if event['penalty_code_id'].present?
      code = Setting.current.penalty_codes[event['penalty_code_id'].to_s]
      if code.present?
        event['penalty_code'] = code['code'] if code['code'].present?
        # Alt-Codes tragen die Bezeichnung nur unter 'name': als Beschreibung
        # einfrieren, damit der Grund auch nach dem Entfernen des Katalog-
        # Eintrags im Spielbericht sichtbar bleibt.
        event['penalty_code_description'] = code['description'].presence || code['name']
      end
    end

    event
  end

  # Time-Outs stehen nicht in events, sondern in home_timeout_string bzw.
  # guest_timeout_string. extract_timeout_information baut daraus Pseudo-Events
  # mit den IDs 9001/9002, die in formatted_events auftauchen, ohne je
  # gespeichert zu sein.
  #
  # ACHTUNG: reserviert ist der Bereich damit NICHT. add_event vergibt
  # max_id + 1 ohne Ausnahme und kann dieselbe ID an ein echtes, gespeichertes
  # Event vergeben (so geschehen in Spiel 24597). Die Pseudo-Events tragen
  # event_id, gespeicherte Events tragen id – im ausgelieferten Hash steht
  # beides als event_id nebeneinander.
  TIMEOUT_EVENT_ID_BASE = 9000

  # Erhebt das Event überhaupt Anspruch auf einen Schützen?
  #
  # event_type ist der einzige Schlüssel, den beide Schreibwege (add_event und
  # update_event) unbedingt setzen; goal_type dagegen nur `if present?`, ein
  # regulär eingetragenes Tor hat den Schlüssel also oft gar nicht.
  #
  # home_goals/guest_goals stehen bewusst NICHT in der Liste: sort_events!
  # schreibt den laufenden Spielstand bei jedem Nicht-Legacy-Spiel in jede
  # Zeile, auch in eine leere, und 0.present? ist in Ruby true. Über die
  # Score-Spalten wäre jede Zeile ein Treffer, sobald das Spiel einmal
  # bearbeitet wurde – der Filter hielte genau bis zur nächsten Änderung.
  SCORING_EVENT_KEYS = %w[event_type penalty_id penalty_code_id goal_type].freeze

  def self.scoring_event?(event)
    SCORING_EVENT_KEYS.any? { |key| event[key].present? }
  end

  # Technisches Tor: ein von den Schiedsrichtern zugesprochenes Tor,
  # eingeführt zur Saison 2026/27. Erfasst wird es wie der Strafschuss als
  # reguläres Tor-Ereignis mit Torschütze und Vorlage; auch ein zugesprochenes
  # Tor kann vorbereitet worden sein. Markiert wird es über `goal_type` am
  # Ereignis. Bewusst ohne Saison-Sperre: die Markierung ist opt-in pro
  # Ereignis, wer sie in einer Altsaison setzt, meint sie auch.
  #
  # In Spielstand und Scorerliste zählt es wie jedes andere Tor. Das ergibt
  # sich nicht aus der Ähnlichkeit zum Strafschuss, sondern daraus, dass beide
  # Wertungen die Torart gar nicht ansehen: sie hängen an den Trikotnummern
  # (siehe evaluate_scorer und result).
  #
  # Markiert wird es über `goal_type` -- so wie inzwischen auch der Strafschuss,
  # siehe GOAL_TYPE_PENALTY_SHOT.
  GOAL_TYPE_TECHNICAL = 'technical'.freeze
  TECHNICAL_GOAL_STRING = 'Technisches Tor'.freeze

  def self.technical_goal?(event)
    event['goal_type'].to_s == GOAL_TYPE_TECHNICAL
  end

  # Strafschuss. Ebenfalls eine Torart am Ereignis, aus demselben Grund wie beim
  # technischen Tor.
  #
  # Bis 1.115.0 wurde er stattdessen über den Pseudo-Strafcode 23 markiert. Das
  # ging schief: Die id im Strafcode-Katalog (Setting#penalty_codes) ist keine
  # Konstante, sie wurde beim Wechsel auf die 9xx-Codes neu vergeben. Seither
  # liegt auf der 23 der Code 917 „Bodenspiel" -- und jede Strafe mit diesem
  # Grund erschien in Ereignisliste und Ticker als Strafschuss, also als Tor
  # (540 Ereignisse in 505 Spielen). Alt-Ereignisse aus Saison 17 belegen die
  # Umindizierung: Sie tragen zur selben id den eingefrorenen Code 806 mit der
  # Bezeichnung „Strafschuss".
  #
  # Deshalb entscheidet jetzt `goal_type`. Der Pseudo-Code bleibt nur als
  # Rückfall für Ereignisse ohne Torart stehen (siehe legacy_penalty_shot?) und
  # zählt dort ausschließlich ohne `penalty_id`: Eine Strafe ist eine Strafe,
  # egal welcher Grund an ihr hängt.
  GOAL_TYPE_PENALTY_SHOT = 'penalty_shot'.freeze
  LEGACY_PENALTY_SHOT_CODE_ID = 23

  def self.penalty_shot?(event)
    return true if event['goal_type'].to_s == GOAL_TYPE_PENALTY_SHOT

    legacy_penalty_shot?(event)
  end

  # Ereignisse, die vor der Umstellung geschrieben wurden und die Migration
  # nicht erreicht hat (oder die ein noch nicht ausgerollter Client schickt):
  # Pseudo-Code, keine Torart, keine Strafe.
  #
  # Die Torart geht vor, sonst nähme der Rückfall einem technischen Tor mit
  # anhängendem Pseudo-Code sein Label.
  def self.legacy_penalty_shot?(event)
    return false if event['goal_type'].present?
    return false if event['penalty_id'].present?

    event['penalty_code_id'].present? &&
      event['penalty_code_id'].to_i == LEGACY_PENALTY_SHOT_CODE_ID
  end

  # Ist das Ereignis eine Strafe? Ein Strafschuss ist es nie, auch wenn er den
  # Pseudo-Code noch trägt.
  #
  # `penalty_code_id` muss da sein: Eine Strafe ohne Grund wurde hier schon
  # immer als Tor ausgewiesen, und daran ändert diese Korrektur bewusst nichts
  # -- das ist ein eigener Befund in Altdaten, kein Teil dieses Fehlers.
  #
  # Bewusst `nil?` und nicht `present?`: Ein leerer String ist in Ruby truthy,
  # `''.present?` aber false. `update_event` schreibt `params[:penalty_code_id]`
  # im Straf-Zweig ohne `.presence` ins JSONB, ein Aufruf mit leerem Feld landet
  # also so in den Daten. Mit `present?` würde aus so einer Strafe hier ein Tor
  # -- dieselbe Fehlerklasse, die dieser Fix beseitigt, nur an anderer Stelle.
  def self.penalty_event?(event)
    return false if penalty_shot?(event)

    event['penalty_id'].present? && !event['penalty_code_id'].nil?
  end

  # Der Spielabschnitt des Penalty-Schießens dieser Liga, gelesen aus
  # League#period_titles: genau der Liste, aus der das Formular die Abschnitte
  # zur Auswahl stellt und aus der die gespeicherten Ereignisse ihre Nummer
  # haben. nil, wenn die Liga nicht erreichbar ist; dann entscheidet allein die
  # Uhrzeit, siehe shootout_decision?.
  #
  # Gleichwertig zu League#period_penalty_shots, seit dieses über League#thirds?
  # aus derselben Unterscheidung stammt wie period_titles (#316). Die Liste
  # bleibt hier trotzdem die Quelle: sie ist genau das, was das Formular anbietet.
  def penalty_shootout_period
    game_day&.league&.period_title_by_id('penalty_shots')&.dig(:period)
  end

  # Ist dieses Tor die Entscheidung im Penalty-Schießen (und nicht ein
  # Strafschuss während des Spiels)? Beide werden gleich gespeichert, nämlich
  # als Tor mit `goal_type` „penalty_shot", und unterscheiden sich nur am
  # Abschnitt.
  #
  # Die feste Uhrzeit „70:00" bleibt als zweites Kriterium stehen. Sie war
  # lange das einzige und trifft nur Großfeld: im Kleinfeld endet die reguläre
  # Spielzeit bei 50:00, in der Jugend bei 35:00, dort stand deshalb bisher
  # „Strafschuss" an der Entscheidung. Ersetzen lässt sie sich trotzdem nicht,
  # sonst verlören Altdaten mit abweichend erfasstem Abschnitt ihr Label.
  def shootout_decision?(event, shootout_period)
    return true if event['time'] == '70:00'

    shootout_period.present? && event['period'].to_i == shootout_period
  end

  # Bevorzugt das eingefrorene Label am Event; nur Alt-Ereignisse ohne
  # gespeichertes Label lösen weiterhin live aus Setting auf (dig: nil statt
  # NoMethodError, falls die Strafe dort fehlt – der Aufrufer überspringt dann
  # die Strafenwertung, statt mit nil.to_sym hart abzubrechen).
  def penalty_mapping(event)
    return event['penalty_mapping'].to_sym if event['penalty_mapping'].present?

    Setting.current.penalties.dig(event['penalty_id'].to_s, 'mapping')&.to_sym
  end

  def penalty_mapping_string(event)
    return event['penalty_name'] if event['penalty_name'].present?

    Setting.current.penalties.dig(event['penalty_id'].to_s, 'name')
  end

  # Erkannt wird über das Mapping, nicht über die id: Bis api#789 hing der
  # Berichtsworkflow an `penalty_id == '5'`, und das ist auf Prod die
  # TECHNISCHE Matchstrafe. Die volle Matchstrafe (id 6) löste weder die
  # Erinnerung noch den Upload aus.
  MATCH_PENALTY_MAPPING = 'penalty_ms_full'.freeze
  TECHNICAL_MATCH_PENALTY_MAPPING = 'penalty_ms_tech'.freeze

  def match_penalty?
    penalty_event_mappings.include?(MATCH_PENALTY_MAPPING)
  end

  def technical_match_penalty?
    penalty_event_mappings.include?(TECHNICAL_MATCH_PENALTY_MAPPING)
  end

  # Verlangt das Spiel ein Berichtsformular der Schiris? Unabhängig vom
  # Schalter des Landesverbands; der entscheidet erst über Erinnerung und
  # Versand (#report_form_recipient).
  #
  # Ein besonderes Ereignis verlangt seit 11.11.2026 kein Berichtsformular
  # mehr. Es wird stattdessen im Spielbericht selbst beschrieben, siehe
  # #special_event_description_missing?.
  def report_form_required?
    match_penalty? || technical_match_penalty? || false
  end

  # Gründe, aus denen ein Berichtsformular verlangt ist, in fester Reihenfolge.
  def report_form_reasons
    reasons = []
    reasons << :match_penalty if match_penalty?
    reasons << :technical_match_penalty if technical_match_penalty?
    reasons
  end

  # Ist ein besonderes Ereignis angehakt, muss es im Spielbericht mit
  # mindestens SPECIAL_EVENT_DESCRIPTION_MIN_LENGTH Zeichen beschrieben sein,
  # bevor der Bericht abgeschlossen werden kann. Leerraum am Rand zählt nicht.
  def special_event_description_missing?
    return false unless special_event?

    special_event_description_length < SPECIAL_EVENT_DESCRIPTION_MIN_LENGTH
  end

  # Absage beim Abschluss (GamesController#set_game_status), oder nil. Sie
  # unterscheidet leer und zu kurz und nennt im zweiten Fall die Zahlen:
  # „mindestens 50 Zeichen" allein liest sich bei 47 getippten wie ein Fehler
  # der Maske.
  def special_event_description_error
    return nil unless special_event_description_missing?

    min = SPECIAL_EVENT_DESCRIPTION_MIN_LENGTH
    length = special_event_description_length
    if length.zero?
      'Der Spielbericht kann nicht abgeschlossen werden: Es ist ein besonderes Ereignis angehakt, ' \
        'aber noch nicht beschrieben. Beschreibe es unter „Sonstige Ereignisse“ im Feld ' \
        "„Besonderes Ereignis“. Nötig sind mindestens #{min} Zeichen."
    else
      'Der Spielbericht kann nicht abgeschlossen werden: Die Beschreibung des besonderen Ereignisses ' \
        "ist mit #{length} Zeichen zu kurz, nötig sind mindestens #{min} (es fehlen noch #{min - length}). " \
        'Ergänze unter „Sonstige Ereignisse“ im Feld „Besonderes Ereignis“, was passiert ist.'
    end
  end

  # Zählt wie das Frontend (special-event-description.ts): Unicode-Leerraum
  # am Rand weg, dann Zeichen. `String#strip` ließe ein geschütztes Leerzeichen
  # stehen, das JavaScripts `trim` entfernt.
  def special_event_description_length
    special_event_string.to_s.gsub(/\A[[:space:]]+|[[:space:]]+\z/, '').length
  end

  # Wohin das hochgeladene Berichtsformular geht:
  #
  #   'vsk'          volle Matchstrafe (VSK-Verfahren)
  #   'sbk'          technische Matchstrafe, zur Kenntnis
  #   'vsk_and_sbk'  beides, je eine eigene Mail
  #
  # Im manuellen Modus geht alles an die SBK: Sie leitet ein VSK-Verfahren
  # selbst über den Verfahrensvorschlag ein. nil, wenn kein Bericht verlangt ist
  # oder der Landesverband den digitalen Berichtsworkflow aus hat.
  def report_form_recipient
    return nil unless report_form_workflow_enabled? && report_form_required?
    return 'sbk' if state_association.effective_manual_proceeding_creation

    return 'vsk_and_sbk' if match_penalty? && technical_match_penalty?

    match_penalty? ? 'vsk' : 'sbk'
  end

  # Mappings aller Strafen des Spiels. Wie #penalty_mapping zuerst das
  # eingefrorene Label, sonst der Katalog; der aber nur einmal gelesen, nicht
  # je Ereignis.
  def penalty_event_mappings
    catalog = nil
    Array(events).filter_map do |event|
      next unless event.is_a?(Hash) && event['penalty_id'].present?
      next event['penalty_mapping'].to_s if event['penalty_mapping'].present?

      catalog ||= Setting.current&.penalties || {}
      catalog.dig(event['penalty_id'].to_s, 'mapping')
    end
  end

  # Bevorzugt eingefrorene Label; sonst Live-Auflösung aus Setting. Alt-Codes
  # tragen die Bezeichnung nur unter 'name' – daher als description-Fallback.
  def penalty_reason(event)
    code = Setting.current.penalty_codes[event['penalty_code_id'].to_s] || {}
    description = event['penalty_code_description'].presence || code['description'].presence || code['name']
    { 'code' => event['penalty_code'].presence || code['code'], 'description' => description }
  end

  def error_meta_info
    "league: #{league.name}, go: #{league.game_operation.short_name}"
  end

  def forfait?
    forfait > 0
  end

  def current_period_title
    league.period_title_by_id(ingame_status) if ingame_status.present?
  end

  def referees
    referees = []

    [referee1_string, referee2_string].each do |ref|
      next unless ref.present?

      match = ref.match(/(?<license_number>\d+)\s(?<last_name>.*),\s(?<first_name>.*)/)

      next unless match.present?

      referees << {
        license_id: match[:license_number],
        first_name: match[:first_name],
        last_name: match[:last_name]
      }
    end

    referees
  end

  # Schiedsrichter 1 gilt als eingetragen, sobald referee1_string einen Inhalt
  # hat, der über einen leeren Platzhalter hinausgeht. set_referee speichert das
  # Format "<license_id> <lastname>, <firstname>"; ein leerer Eintrag ist "0 , ".
  # Eine echte Lizenz (>0) oder ein eingetragener Name zählt als gesetzt.
  def referee1_present?
    self.class.referee_slot_present?(referee1_string)
  end

  # Dasselbe für den zweiten Platz. Nicht für eine Pflichtprüfung -- Schiri 2
  # bleibt optional, unterklassige Spiele haben oft nur einen. Gebraucht wird es,
  # um die Absage beim Spielstart zu begründen: Ist NUR Platz 2 belegt, hat
  # jemand das Gespann in das falsche Feld getragen, und der Hinweis „Schiri 1
  # fehlt" liest sich vor einem sichtbar gefüllten Schiri-Feld wie ein Fehler des
  # Systems. Am 30.08.2026 kostete das in Wernigerode 23 abgewiesene
  # Startversuche über 88 Minuten.
  def referee2_present?
    self.class.referee_slot_present?(referee2_string)
  end

  def self.referee_slot_present?(slot_string)
    return false if slot_string.blank?

    slot_string.sub(/\A0\s/, '').gsub(/[\s,]/, '').present?
  end

  # Angesetztes Schiri-Gespann als Referee-Datensätze (max. 2), aufgelöst aus den
  # nominated_referee_ids (Referee-PKs). Reihenfolge wie gespeichert. Für das
  # Schiri-Feedback: zeigt dem Team, wer angesetzt war, und verknüpft die Abgabe
  # mit den konkreten Schiedsrichtern.
  #
  # `by_id` ist ein bereits geladener Nachschlag Referee-PK => Referee. Ohne ihn
  # laedt die Methode selbst; mit ihm kommt eine ganze Spielliste mit einer
  # Abfrage aus (siehe .feedback_referees_for).
  def nominated_referees(by_id: nil)
    ids = Array(nominated_referee_ids).reject(&:zero?).first(2)
    return [] if ids.empty?

    by_id ||= Referee.where(id: ids).index_by(&:id)
    ids.filter_map { |rid| by_id[rid] }
  end

  # Lizenznummern der tatsächlich im Spielbericht eingesetzten Schiedsrichter,
  # in Bericht-Reihenfolge (Slot 1 = referee1_string, Slot 2 = referee2_string).
  # Fällt je Slot auf die Live-Erfassung (referee_ids, enthält Lizenznummern)
  # zurück, falls der jeweilige String leer ist. Positionstreu: referee_ids wird
  # NICHT vorab verdichtet, damit ein leerer Slot 1 nicht den Slot-2-Schiri nach
  # vorne zieht. Leere/ungültige (0) Slots bleiben als nil erhalten.
  def officiating_referee_licenses
    from_strings = [referee1_string, referee2_string].map do |str|
      lic = str.to_s[/\A(\d+)\s/, 1].to_i
      lic.positive? ? lic : nil
    end
    live = Array(referee_ids).map(&:to_i)
    [0, 1].map do |slot|
      lic = from_strings[slot] || live[slot]
      lic&.positive? ? lic : nil
    end
  end

  # Tatsächlich eingesetzte Schiedsrichter als Referee-Datensätze (max. 2).
  # Bevorzugt die kanonische, stabile PK-Spalte officiating_referee_ids; fällt
  # für Bestandsspiele ohne befüllte Spalte auf die Lizenznummer aus dem
  # Spielbericht zurück. Nicht auflösbare Einträge (Gäste/Altdaten ohne
  # Referee-Record) entfallen. Für das Schiri-Feedback: verknüpft die Abgabe mit
  # den Schiris, die das Spiel wirklich gepfiffen haben – nicht mit der (oft
  # leeren) Ansetzung (nominated_referees).
  def officiating_referees(by_id: nil, by_license: nil)
    pks = Array(officiating_referee_ids).map(&:to_i).reject(&:zero?).uniq
    if pks.any?
      lookup = by_id || Referee.where(id: pks).index_by(&:id)
      resolved = pks.filter_map { |pk| lookup[pk] }
      return resolved if resolved.any?
    end

    licenses = officiating_referee_licenses.compact.uniq
    return [] if licenses.empty?

    lookup = by_license || Referee.where(lizenznummer: licenses).index_by(&:lizenznummer)
    licenses.filter_map { |lic| lookup[lic] }
  end

  # Klartext-Namen der eingesetzten Schiedsrichter aus dem Spielbericht
  # ("Vorname Nachname"), unabhängig davon, ob ein Referee-Record existiert –
  # dient als Anzeige-/Fallback-Name (referee_names) auch für Gäste/Altdaten.
  def officiating_referee_names
    referees.map { |r| "#{r[:first_name]} #{r[:last_name]}".strip }.reject(&:empty?)
  end

  # Gespann für das Schiri-Feedback als [referees, names]. Verknüpft wird mit den
  # tatsächlich eingesetzten Schiedsrichtern aus dem Spielbericht; nur wenn der
  # Bericht keine auflösbaren Schiris liefert, dient ersatzweise die Ansetzung.
  # Die Namen stammen konsistent aus DENSELBEN Records (damit referee_names nie
  # andere Personen benennt als referee1_id/referee2_id); erst wenn gar kein
  # Schiri auflösbar ist, dienen die Bericht-Klartextnamen als Fallback.
  def feedback_referees(by_id: nil, by_license: nil)
    referees = officiating_referees(by_id: by_id, by_license: by_license).presence ||
               nominated_referees(by_id: by_id)
    names = referees.map { |r| "#{r.vorname} #{r.nachname}".strip }
    names = officiating_referee_names if names.empty?
    [referees, names]
  end

  # #feedback_referees fuer eine ganze Liste von Spielen: zwei Abfragen statt
  # zwei je Spiel. Die Auswahlregel bleibt in #feedback_referees, hier wird nur
  # der Nachschlag vorgeladen -- sonst liefen zwei Fassungen derselben Regel
  # auseinander. Liefert { game_id => [referees, names] }.
  def self.feedback_referees_for(games)
    games = Array(games)
    pks = games.flat_map do |game|
      Array(game.officiating_referee_ids) + Array(game.nominated_referee_ids)
    end.map(&:to_i).reject(&:zero?).uniq
    licenses = games.flat_map(&:officiating_referee_licenses).compact.uniq

    by_id = pks.any? ? Referee.where(id: pks).index_by(&:id) : {}
    by_license = licenses.any? ? Referee.where(lizenznummer: licenses).index_by(&:lizenznummer) : {}

    games.to_h { |game| [game.id, game.feedback_referees(by_id: by_id, by_license: by_license)] }
  end

  # Seite der Aufstellung ('home'/'guest'), auf der die Mannschaft in diesem
  # Spiel steht. nil, wenn die Mannschaft nicht beteiligt ist.
  def side_for_team(team_id)
    return 'home' if home_team_id == team_id
    return 'guest' if guest_team_id == team_id

    nil
  end

  # Im Spielbericht als Kapitän*in markierte Person der Mannschaft (je Seite
  # genau ein Eintrag, gesetzt über GamesController#set_captain). nil, wenn
  # niemand markiert ist (der Bericht-Abschluss erzwingt das nicht) oder der
  # Eintrag ohne Spielerprofil erfasst wurde (Freitext ohne player_id).
  def captain_player(team_id)
    side = side_for_team(team_id)
    return nil if side.nil?

    entry = Array(players&.dig(side))
            .map { |p| p.respond_to?(:with_indifferent_access) ? p.with_indifferent_access : p }
            .find { |p| p[:captain].present? }
    player_id = entry && entry[:player_id]
    player_id.present? ? Player.find_by(id: player_id) : nil
  end

  def players_with_position
    result = {}
    hidden = PublicPlayerNames.hidden_ids

    if players.present?
      %w[home guest].each do |team|
        next unless players[team].present?

        result[team] = players[team].map do |player|
          player['position'] = player['goalkeeper'].present? && player['goalkeeper'] == true ? 'Tor' : 'Feld' # ['Sturm', 'Center', 'Verteidigung'].sample
          # Nach dem Setzen von `position`: Maskiert wird eine Kopie, die
          # Position steht sonst nur im Original und fehlte in der Ausgabe.
          PublicPlayerNames.mask_lineup_entry(player, hidden)
        end
      end
    end

    result
  end

  def starting_players_with_numbers
    result = {}
    hidden = PublicPlayerNames.hidden_ids

    if players.present?
      %w[home guest].each do |team|
        result[team] = ['goal', 'defender1', 'defender2', 'center', 'forward1', 'forward2'].each_with_object([]) do |position, lineup|
          lineup_player = nil

          if starting_players.present? && starting_players[team].present?
            player_id = starting_players[team][position]
            lineup_player = players[team]&.find { |player| player["player_id"] == player_id } if player_id
          end

          lineup_player = PublicPlayerNames.mask_lineup_entry(lineup_player, hidden) if lineup_player

          lineup << {
            position: position,
            team: team === "home" ? home_team_name : guest_team_name,
            player_id: lineup_player ? lineup_player["player_id"] : '',
            player_firstname: lineup_player ? lineup_player["player_firstname"] : '',
            player_name: lineup_player ? lineup_player["player_name"] : '',
            trikot_number: lineup_player ? lineup_player["trikot_number"] : ''
          }
        end
      end
    end

    result
  end

  # Auszeichnungen mit aufgelösten Spielernamen, immer als
  # `{ "home" => [...], "guest" => [...] }`.
  #
  # Die Form ist bewusst unabhängig davon, ob eine Aufstellung existiert. Vorher
  # hing der ganze Aufbau an `if players.present?` und lieferte sonst ein leeres
  # `{}`. Für die öffentliche Spielseite heißt das `game.awards.home ===
  # undefined`, und die dortige Pipe ruft `.filter` darauf – die Ansicht brach
  # ab und rendert nur zu einem Drittel (Sentry SAISONMANAGER-2M/2N/2P). Betroffen
  # war jedes Spiel ohne Aufstellung, zu Saisonbeginn also fast der gesamte
  # Spielplan.
  #
  # Ohne Aufstellung bleiben die Einträge leer (`player_id: ''`) statt zu
  # fehlen – genau wie bei einem Spiel mit Aufstellung, in dem niemand
  # ausgezeichnet wurde. Der Aufrufer muss damit nur einen Fall behandeln.
  def awards_with_player_names
    # `players` UND `awards` können bei Altdaten je ein Array sein (siehe
    # referencing_player). Ein String-Zugriff darauf wirft
    # `TypeError: no implicit conversion of String into Integer`. Bei `awards`
    # verdeckte das bisher der `present?`-Vortest: Ein leeres Array kam nicht
    # durch, ein gefülltes schon.
    lineups = players.is_a?(Hash) ? players : {}
    awarded = awards.is_a?(Hash) ? awards : {}
    hidden = PublicPlayerNames.hidden_ids

    %w[home guest].each_with_object({}) do |team, result|
      result[team] = %w[mvp].map do |award_key|
        awards_player = nil

        # Auch die Team-Ebene ist im Legacy-Format nicht zwingend ein Hash, und
        # die Aufstellung nicht zwingend eine Liste von Hashes. Die Methode
        # bleibt deshalb auf jeder Ebene total: unbekannte Formen ergeben keinen
        # Treffer, statt zu werfen.
        team_awards = awarded[team]
        if team_awards.is_a?(Hash) && (player_id = team_awards[award_key])
          lineup = lineups[team].is_a?(Array) ? lineups[team] : []
          awards_player = lineup.find { |player| player.is_a?(Hash) && player["player_id"] == player_id }
          awards_player = PublicPlayerNames.mask_lineup_entry(awards_player, hidden) if awards_player
        end

        {
          award: award_key,
          team: team == "home" ? home_team_name : guest_team_name,
          player_id: awards_player ? awards_player["player_id"] : '',
          player_firstname: awards_player ? awards_player["player_firstname"] : '',
          player_name: awards_player ? awards_player["player_name"] : '',
          trikot_number: awards_player ? awards_player["trikot_number"] : ''
        }
      end
    end
  end

  # Ergebnis eines kampflos gewerteten Spiels. Standard ist die Liga-Vorgabe
  # (League#forfait_goals, bei beidseitiger Wertung negativ, damit die Wertung
  # das Torverhaeltnis belastet). Hat die SBK ein Ergebnis festgesetzt, gilt
  # dieses unveraendert -- auch bei beidseitiger Wertung, wo die Vorgabe sonst
  # negative Tore erzeugt.
  def forfait_result
    if forfait_goals_set?
      return { 'home_goals' => forfait_home_goals, 'guest_goals' => forfait_guest_goals }
    end

    case forfait
    when 1 then { 'home_goals' => 0, 'guest_goals' => league.forfait_goals }
    when 2 then { 'home_goals' => league.forfait_goals, 'guest_goals' => 0 }
    when 3 then { 'home_goals' => league.forfait_goals * -1, 'guest_goals' => league.forfait_goals * -1 }
    end
  end

  def result
    return if (legacy && !(events.present? || forfait?)) || (!legacy && !started)

    home_goals_period = [0, 0, 0, 0]
    guest_goals_period = [0, 0, 0, 0]

    last_item = nil

    if !forfait?
      if events.present?

        home_previous_goals = 0
        guest_previous_goals = 0

        events.sort_by { |e| (e['row'] || e[:row]).to_i }.each do |e|
          next if e['home_goals'].nil? || e['guest_goals'].nil?

          home_goals = e['home_goals'].to_i
          guest_goals = e['guest_goals'].to_i

          next unless home_goals.present? && guest_goals.present?

          if last_item.present? && (e['period'].to_i > last_item['period'].to_i)
            home_previous_goals = last_item['home_goals'].to_i
            guest_previous_goals = last_item['guest_goals'].to_i
          end

          home_goals_period[e['period'].to_i - 1] = home_goals - home_previous_goals
          guest_goals_period[e['period'].to_i - 1] = guest_goals - guest_previous_goals

          last_item = e
        end
      else
        last_item = {
          'home_goals' => 0,
          'guest_goals' => 0
        }
      end
    else
      last_item = forfait_result
    end

    last_item && {
      home_goals: last_item['home_goals'],
      guest_goals: last_item['guest_goals'],
      home_goals_period:,
      guest_goals_period:,
      postfix: result_postfix,
      forfait: forfait?,
      overtime: (overtime == true)
    }
  end

  def winning_team_id
    return unless result
    return home_team_id if result[:home_goals] > result[:guest_goals]

    guest_team_id
  end
  alias game_winner winning_team_id

  def losing_team_id
    return unless result
    return home_team_id if result[:home_goals] < result[:guest_goals]

    guest_team_id
  end
  alias game_loser losing_team_id

  def result_postfix
    if forfait > 0
      return {
        short: ' (forfait)',
        long: ' kampflos'
      }
    end

    if overtime == true
      if events.present? && events.last['period'] == league.period_titles.last[:period] # penalty schießen
        return {
          short: 'n. PS',
          long: 'nach Penalty-Schießen'
        }
      else
        return {
          short: 'n.V.',
          long: 'nach Verlängerung'
        }
      end
    end

    {
      short: '',
      long: ''
    }
  end

  # Das Ergebnis als kurze Zeichenkette, mitsamt dem Zusatz aus result_postfix.
  #
  # Der Zusatz hing frueher an `res[:overtime]`. Damit fiel ausgerechnet der
  # Fall weg, den `result_postfix` als ERSTEN prueft: Bei einer kampflos
  # gewerteten Partie ist `overtime` false, der fertige Zusatz „(forfait)" kam
  # also nie nach draussen. Ueberall, wo die Anzeige `result_string` nimmt statt
  # `result` (Live-Ansicht, Ergebnisspalte der Spielberichtsuebersicht), stand
  # ein glattes „0:5" -- ein Ergebnis, das so nicht gespielt wurde.
  #
  # `strip` ist noetig und nicht Kosmetik: Der Forfait-Zusatz traegt ein
  # fuehrendes Leerzeichen, die Verlaengerungs-Zusaetze nicht. Ohne ihn kaeme
  # „0:5  (forfait)" mit zwei Leerzeichen heraus.
  def result_string
    res = result
    return unless res

    zusatz = result_postfix[:short].to_s.strip
    "#{res[:home_goals]}:#{res[:guest_goals]}#{zusatz.present? ? " #{zusatz}" : ''}"
  end

  def state
    if record_created_at.present?
      if started && !ended
        :running
      elsif started && ended
        :ended
      else
        # :not_started
        :record_created
      end
    else
      :no_record
    end
  end

  def home_team_filling_title
    return if home_team_filling_rule.blank?

    if home_team_filling_rule.start_with?('game')
      # Der Parameter ist eine String-Spalte: ohne to_i fand der Vergleich mit
      # der Integer-ID nie ein Spiel, und die Anzeige lautete „Fehler“ (#1000).
      source_game = league.games.find { |game| game.id == home_team_filling_parameter.to_i }

      if source_game.present?
        if source_game.series_title.present?
          winner_or_loser = home_team_filling_rule.include?('winner') ? 'Gewinner' : 'Verlierer'
          result = "#{winner_or_loser} #{source_game.series_title}"

          result += " #{source_game.series_number.strip}" if source_game.series_number.present?

          result
        else
          winner_or_loser = home_team_filling_rule.include?('winner') ? 'Gewinner' : 'Verlierer'
          "#{winner_or_loser} Spiel #{source_game.game_number}"
        end
      else
        'Fehler'
      end
    else
      group = home_team_filling_rule.split('_').last
      "Gruppe #{group.upcase} / Platz #{home_team_filling_parameter}"
    end
  end

  def guest_team_filling_title
    return if guest_team_filling_rule.blank?

    if guest_team_filling_rule.start_with?('game')
      source_game = league.games.find { |game| game.id == guest_team_filling_parameter.to_i }

      if source_game.present?
        if source_game.series_title.present?
          winner_or_loser = guest_team_filling_rule.include?('winner') ? 'Gewinner' : 'Verlierer'
          result = "#{winner_or_loser} #{source_game.series_title}"

          result += " #{source_game.series_number.strip}" if source_game.series_number.present?

          result
        else
          winner_or_loser = guest_team_filling_rule.include?('winner') ? 'Gewinner' : 'Verlierer'
          "#{winner_or_loser} Spiel #{source_game.game_number}"
        end
      else
        'Fehler'
      end
    else
      group = guest_team_filling_rule.split('_').last
      "Gruppe #{group.upcase} / Platz #{guest_team_filling_parameter}"
    end
  end

  # Öffentlicher Hinweis auf die Ansetzung. Bis August 2026 stand die Markierung
  # „wird personenscharf angesetzt" als Sentinel-Text 'Ansetzung durch RSK' im
  # Freitextfeld und war damit im Spielplan sichtbar. Seit die Markierung eine
  # eigene Spalte ist (person_level_assignment), muss der Hinweis daraus
  # abgeleitet werden, sonst stünde für Zuschauer plötzlich nichts mehr da.
  #
  # Nur für die öffentliche Ausgabe (schedule_item, full_hash). Der Spiel-Editor
  # der SBK liest den Freitext über meta_hash und muss den Rohwert sehen: würde
  # er den abgeleiteten Hinweis ins Eingabefeld laden, schriebe das nächste
  # Speichern ihn als echten Freitext zurück.
  # Der Hinweis ist eine Ankündigung und gilt nur, solange das Spiel bevorsteht.
  # Angepfiffene und gespielte Spiele zeigen sonst dauerhaft „Ansetzung durch
  # Ansetzer*in", wo nie ein Gespann eingetragen wurde – mit der Voreinstellung
  # „Standardmäßig durch Ansetzer*in" träfe das jedes Spiel des Verbands. Beim
  # Sentinel im Freitextfeld fiel das nicht auf, weil ihn die SBK je Spiel von
  # Hand setzte.
  def public_nominated_referee_string
    return nominated_referee_string if nominated_referee_string.present?
    return 'Ansetzung durch Ansetzer*in' if person_level_assignment? && !started?

    nominated_referee_string
  end

  def schedule_item
    item = {
      game_id: id,
      game_number: game_number.to_i,
      game_day: game_day.number,
      # Phase des Spieltags (#1034): roh, damit API-Nutzer nicht am Wortlaut
      # hängen, und als fertiger Titel wie in den Reitern. Ohne Phase ist
      # `stage` null und der Titel „N. Spieltag“ bzw. beim Pokal die alte
      # Zuordnung.
      stage: game_day.stage,
      game_day_title: league.game_day_title(game_day.number, stage: game_day.stage.to_s),
      arena: game_day.arena_id,
      arena_name: game_day.arena&.name,
      arena_address: game_day.arena&.address,
      arena_short: game_day.arena&.schedule_item,
      hosting_club: game_day.hosting_club,
      game_day_id:,
      date: game_day.date,
      time: start_time,
      started:,
      ended:,
      home_team_name:,
      home_team_id:,
      home_team_club_id: home_team&.club_id,
      home_team_logo: home_team&.logo_url_fallback,
      home_team_small_logo: home_team&.logo_small_url_fallback,
      guest_team_name:,
      guest_team_id:,
      guest_team_club_id: guest_team&.club_id,
      guest_team_logo: guest_team&.logo_url_fallback,
      guest_team_small_logo: guest_team&.logo_small_url_fallback,
      nominated_referee_string: public_nominated_referee_string,
      referees:,
      notice_type:,
      notice_string:,
      state:,
      current_period_title:,
      group_identifier:,
      series_title:,
      series_number:,
      decides_place:,
      home_team_filling_rule:,
      home_team_filling_title:,
      home_team_filling_parameter:,
      guest_team_filling_rule:,
      guest_team_filling_title:,
      guest_team_filling_parameter:
    }

    if started?
      item[:result_string] = result_string
      item[:result] = result
    end

    item
  end

  # Der Aufstellungseintrag zu einer Trikotnummer, in öffentlicher Anzeigeform
  # (DSGVO, siehe PublicPlayerNames). Für Ausgaben außerhalb der Spielseite,
  # die Namen zu Ereignissen nennen: Sprungmarken in der YouTube-Beschreibung,
  # Highlights, Schussstatistik. Die Pseudo-Nummern 1000 (Eigentor) und 2000
  # (nicht angegeben) haben keinen Eintrag.
  def public_lineup_entry(side, number)
    return nil if number.blank? || [1000, 2000].include?(number.to_i)
    return nil unless players.is_a?(Hash)

    entry = Array(players[side.to_s]).find { |p| p['trikot_number'].to_i == number.to_i }
    entry && PublicPlayerNames.mask_lineup_entry(entry)
  end

  # player_id => { first_name:, last_name: } aus dem Spielbericht-Snapshot
  # (players-JSONB). Damit ist die Scorerliste self-contained für Altsaisons –
  # ein nachträglich umbenannter oder gelöschter Spieler verfälscht sie nicht.
  def lineup_player_names
    hidden = PublicPlayerNames.hidden_ids

    %w[home guest].each_with_object({}) do |side, names|
      (players[side] || []).each do |p|
        next if p['player_id'].blank?

        entry = PublicPlayerNames.mask_lineup_entry(p, hidden)
        names[p['player_id']] = { first_name: entry['player_firstname'], last_name: entry['player_name'] }
      end
    end
  end

  def empty_score(player_id, team, name = {})
    {
      games: 1,
      goals: 0,
      assists: 0,
      penalty_2: 0,
      penalty_2and2: 0,
      penalty_5: 0,
      penalty_10: 0,
      penalty_ms_tech: 0,
      penalty_ms_full: 0,
      penalty_ms1: 0,
      penalty_ms2: 0,
      penalty_ms3: 0,
      player_id:,
      team_id: team.id,
      team_name: team.name,
      first_name: name[:first_name],
      last_name: name[:last_name]
    }
  end

  def evaluate_scorer
    result = {}

    return result if forfait?

    # Einseitige Aufstellung (nur Heim/Gast erfasst) nicht als nil behandeln.
    home_numbers, guest_numbers = home_team_player_number || {}, guest_team_player_number || {} # rubocop:disable Style/ParallelAssignment
    return result if home_numbers.blank? && guest_numbers.blank?

    names = lineup_player_names

    home_player_ids = home_numbers.present? ? [home_numbers.values].flatten.compact.sort : []
    home_player_ids.each do |p|
      result[p] = empty_score(p, home_team, names[p] || {})
    end

    guest_player_ids = guest_numbers.present? ? [guest_numbers.values].flatten.compact.sort : []
    guest_player_ids.each do |p|
      result[p] = empty_score(p, guest_team, names[p] || {})
    end

    (events || []).each do |event|
      if event['penalty_id'].present?
        # penalty?
        player_id = event['home_number'].present? ? home_numbers[event['home_number']] : guest_numbers[event['guest_number']]

        # register penalty for player (nur bekannte Strafkategorie zählen)
        mapping = penalty_mapping(event)
        result[player_id][mapping] += 1 if player_id.present? && mapping && result[player_id].key?(mapping)
      elsif event['home_goals'].present? && event['guest_goals'].present?
        # goal?
        if event['home_number'].present? && event['home_number'].to_i < 1000 # owngoal: 1000
          player_id = home_numbers[event['home_number']]
          result[player_id][:goals] += 1 if player_id.present?

          if event['home_assist'].present?
            player_id = home_numbers[event['home_assist']]
            result[player_id][:assists] += 1 if player_id.present?
          end
        elsif event['guest_number'].present? && event['guest_number'].to_i < 1000 # owngoal: 1000
          player_id = guest_numbers[event['guest_number']]
          result[player_id][:goals] += 1 if player_id.present?

          if event['guest_assist'].present?
            player_id = guest_numbers[event['guest_assist']]
            result[player_id][:assists] += 1 if player_id.present?
          end
        end
      end
    end

    result
  end
  # code to debug [24454,24446,24443,24435,24430].each {|g| puts [g, Game.find(g).evaluate_scorer[4413].to_json].join ' ' }

  def full_hash
    {
      id:,
      game_number:,
      start_time:,
      actual_start_time:,
      date: game_day.date,
      game_day: league.game_day_title_hash(game_day.number, stage: game_day.stage.to_s)
                      .merge(stage: game_day.stage),
      # Die Kennung zusätzlich zum Titel: Der Spielbericht braucht sie, um den
      # Overlay-Zugang für den Spieltag anzufordern. Neu offengelegt wird damit
      # nichts, `schedule_item` nennt sie längst.
      game_day_id:,
      game_status:,
      ingame_status:,
      audience:,
      home_team_name: home_team&.name,
      guest_team_name: guest_team&.name,
      # Dasselbe Kürzel, das Ticker und Overlay schon benutzen
      # (Team#ticker_short_name): Mannschaft, sonst Verein, sonst Name, in
      # jedem Fall auf acht Zeichen gekappt. Anlass war die öffentliche
      # Spielansicht, die es auf schmalen Geräten neben die
      # Zwischenüberschriften der Aufstellung setzt.
      home_team_short_name: home_team&.ticker_short_name,
      guest_team_short_name: guest_team&.ticker_short_name,
      home_team_id:,
      guest_team_id:,
      home_team_logo: home_team&.logo_url_fallback,
      home_team_small_logo: home_team&.logo_small_url_fallback,
      guest_team_logo: guest_team&.logo_url_fallback,
      guest_team_small_logo: guest_team&.logo_small_url_fallback,
      live_stream_link:,
      vod_link:,
      # Tabletmodus (api#816): ob Schüsse erfasst wurden, und ob sie beim
      # Abschluss als vollständig gemeldet wurden (nil: nicht gefragt).
      tablet_capture: tablet_capture?,
      tablet_shots_complete:,
      events: formatted_events,
      players: players_with_position,
      starting_players: starting_players_with_numbers,
      home_coaches: public_coaches(home_team_coaches),
      guest_coaches: public_coaches(guest_team_coaches),
      awards: awards_with_player_names,
      started:,
      ended:,
      result_string:,
      result:,
      league_id: league.id,
      league_name: league.name,
      league_short_name: league.short_name,
      game_operation_id: league.game_operation.id,
      game_operation_name: league.game_operation.name,
      game_operation_short_name: league.game_operation.short_name,
      game_operation_slug: league.game_operation.slug,
      scan_required: state_association&.effective_scan_required || false,
      # Der Kader-Dialog im Spielbericht laesst mit diesem Schalter auch
      # Personen mit gestelltem, noch nicht entschiedenem Lizenzantrag zu.
      # Gehoert an das Spiel und nicht an die Mannschaft: Entschieden wird es
      # vom Verband der Liga, in der gespielt wird.
      requested_license_playable: requested_license_playable?,
      # Obergrenze je Mannschaft fuer den Zaehler der Kadermaske, `nil` bei
      # Ligen ohne Feldgroesse (siehe LeagueCompetition#max_lineup_players).
      max_lineup_players: league.max_lineup_players,
      period_titles: league.period_titles,
      current_period_title:,
      arena: game_day.arena_id,
      arena_name: game_day.arena&.name,
      arena_address: game_day.arena&.address,
      arena_short: game_day.arena&.schedule_item,
      hosting_club: game_day.hosting_club,
      nominated_referees: public_nominated_referee_string,
      deletable: deletable?,
      notice_type:,
      notice_string:,
      # `special_event_string` steht hier bewusst NICHT: Der Vermerk über ein
      # besonderes Ereignis ist ein interner Teil des Spielberichts (er steht
      # deshalb auch in #hidden_elements) und beschreibt regelmäßig das
      # Verhalten benannter Personen. GamesController#show hängt ihn nur für
      # den Kreis aus can_view_special_event? an.
      referees:,
      # Ausdrücklich als Flag, nicht aus `referees` ableitbar: Dort fehlt die
      # Platznummer, und zwar auf zwei verschiedene Weisen, je nachdem ob Platz 1
      # nie angefasst wurde oder gesetzt und wieder geleert:
      #
      #   referee1_string nil    -> EIN Eintrag, der Schiri aus Platz 2 an erster
      #                             Stelle (`next unless ref.present?`)
      #   referee1_string '0 , ' -> ZWEI Eintraege, davor ein Phantom mit Lizenz
      #                             "0" und leeren Namen -- auf den Platzhalter
      #                             passt die Regex in #referees naemlich
      #
      # Der Spielbericht braucht die Platznummer, um den Start genauso zu sperren
      # wie set_flag es tut, statt den Knopf anzubieten und erst am Klick
      # abzuweisen.
      referee1_present: referee1_present?,
      # Serien-Titel und -Nummer wie im Spielplan (schedule_item), dazu Stand
      # und „entfällt“ der Playoff-Serie (#1010). Ohne Serie fehlen die
      # series_*-Angaben ganz, wie dort.
      series_title:,
      series_number:
    }.merge(series_attributes)
  end

  # Die Serienangaben dieses Spiels (GameSeries), leer ohne Serie. Lädt die
  # übrigen Spiele der Serie nach.
  def series_attributes
    return {} if series_title.blank?

    GameSeries.attributes_by_game_id([self]).fetch(id, {})
  end

  # Betreuer für den öffentlichen Spielbericht. Anders als hidden_elements gibt
  # das hier nur die Namen heraus, nicht die Unterschrift (coachN_signed): Die
  # ist ein Zustand des Berichts und geht die Öffentlichkeit nichts an.
  #
  # Leere Plätze fallen raus, die Reihenfolge bleibt die des Berichts.
  #
  # Das Feld heißt `slot` und nicht `number`: Es ist der Betreuerplatz 1 bis 5
  # aus dem Bericht, keine Trikotnummer. Strafen gegen Betreuer tragen im
  # Ereignis dagegen 2000 + Platz, weil dort das Feld `number` mit den
  # Trikotnummern der Spieler geteilt wird.
  def public_coaches(coaches)
    return [] unless coaches_public?

    coach_entries(coaches)
  end

  def coaches_public?
    league.present? && league.season_id.to_i >= COACHES_PUBLIC_FROM_SEASON_ID
  end

  def coach_entries(coaches)
    # Die JSONB-Spalten haben historisch den Default [] (Array); unangetastete
    # Spiele liefern also kein Hash. Gleiche Normalisierung wie beim Schreiben
    # in GamesController#add_coach.
    return [] unless coaches.is_a?(Hash)

    (1..MAX_COACHES).filter_map do |slot|
      first_name = coaches["coach#{slot}_first_name"].to_s.strip
      last_name  = coaches["coach#{slot}_last_name"].to_s.strip
      name       = [last_name, first_name].reject(&:empty?).join(', ')
      # Altdaten aus dem Vorsystem haben nur den zusammengesetzten Namen. Das
      # Zerlegen räumt zugleich die halbleeren Einträge auf, die beim Schreiben
      # entstehen konnten („Meier, " oder ", Anna"), inklusive des Falls, in dem
      # nichts als das Komma übrig bleibt.
      name = coaches["coach#{slot}_string"].to_s.split(',').map(&:strip).reject(&:empty?).join(', ') if name.empty?
      next if name.empty?

      { slot: slot, first_name: first_name, last_name: last_name, name: name }
    end
  end

  def hidden_elements
    {
      time_keeper_signed:,
      record_keeper_signed:,
      referee1_signed:,
      referee2_signed:,

      home_captain_signed:,
      guest_captain_signed:,
      # Die Haken, die vor dem Abschluss noch fehlen. Die Berichtsmaske markiert
      # damit genau die Felder, an denen GamesController#set_game_status den
      # Abschluss ablehnt, statt die Regel (Schiedsrichter 2, Forfait) selbst
      # nachzubauen.
      missing_signatures:,

      protest:,
      protest_parties:,
      protest_party_options:,
      special_event:,
      playoff:,
      overtime:,

      home_team_coaches:,
      guest_team_coaches:,

      home_timeout_string:,
      guest_timeout_string:,
      time_keeper_string:,
      record_keeper_string:,
      record_comment:,
      special_event_string:
    }
  end

  def meta_hash
    {
      id:,
      game_number:,
      start_time:,
      game_day_id:,
      audience:,
      home_team_name: home_team&.name,
      guest_team_name: guest_team&.name,
      home_team_id:,
      guest_team_id:,
      home_team_logo: home_team&.logo_url_fallback,
      home_team_small_logo: home_team&.logo_small_url_fallback,
      guest_team_logo: guest_team&.logo_url_fallback,
      guest_team_small_logo: guest_team&.logo_small_url_fallback,
      live_stream_link:,
      vod_link:,
      started:,
      ended:,
      forfait:,
      # Das von Hand festgesetzte Forfait-Ergebnis und daneben die Liga-Vorgabe,
      # die ohne Festsetzung greift: der Spiel-Editor der SBK zeigt damit an,
      # was ohne Eingabe gewertet wuerde, ohne die Regel nachbauen zu muessen.
      forfait_home_goals:,
      forfait_guest_goals:,
      forfait_default_goals: game_day&.league&.forfait_goals,
      notice_type:,
      notice_string:,
      current_period_title:,
      # Rohwert, nicht public_nominated_referee_string: meta_hash speist den
      # Spiel-Editor der SBK (GameDay#full_hash(true) → admin_game_schedule).
      # Das Flag daneben, damit der Editor die Markierung anzeigen und umschalten
      # kann, ohne sie im Freitext zu suchen.
      nominated_referees: nominated_referee_string,
      person_level_assignment:,
      referees:,
      group_identifier:,
      series_title:,
      series_number:,
      decides_place:,
      home_team_filling_rule:,
      home_team_filling_parameter:,
      guest_team_filling_rule:,
      guest_team_filling_parameter:
    }
  end

  # {
  #   id: Int,
  #   home: {
  #     shortName: String, // Kürzel, das wir verwenden, wenn kein Logo hinterlegt ist
  #     name: String,
  #     logoUrl: String
  #   },
  #   guest: {
  #     shortName: String,
  #     name: String,
  #     logoUrl: String
  #   },
  #   periods: Int, // Anzahl der Spielzeiten / Spiel
  #   events: [
  #     {
  #       period: Int,
  #       eventType: String // Momentan "HOME_GOAL" oder "GUEST_GOAL"
  #     }
  #   ],
  #   isLive: Boolean
  # }
  def ticker_hash
    isLive = started && !ended
    hasEnded = !isLive && ended
    {
      id:,
      home: home_team&.ticker_hash,
      guest: guest_team&.ticker_hash,
      periods: 3,
      events: ticker_events,
      resultString: result_string,
      isLive:,
      hasEnded:,
      startingTime: start_time,
      date: game_day.date,
      # Dieselbe Route wie überall (siehe #url). Der frühere Pfad /spiel/:id
      # existiert im Frontend nicht: die zwei Segmente treffen die öffentliche
      # Verbandsroute (:association/:leagueId), die Seite bleibt leer.
      url: url
    }
  end

  def ticker_events
    (events || []).map do |e|
      # Der Ticker trennt gröber als formatted_events: Hier reicht ein Strafcode,
      # eine `penalty_id` verlangt er nicht. Das bleibt so; korrigiert ist nur,
      # dass der Strafschuss nicht mehr am Strafcode erkannt wird. Eine Torart
      # am Ereignis heißt immer Tor, sonst entscheidet der Strafcode.
      if e['goal_type'].blank? && !e['penalty_code_id'].nil? && !Game.legacy_penalty_shot?(e)
        {
          period: e['period'],
          time: e['time'],
          eventType: e['home_number'].present? ? 'HOME_PENALTY' : 'GUEST_PENALTY'
        }
      else
        {
          period: e['period'],
          time: e['time'],
          eventType: e['home_number'].present? ? 'HOME_GOAL' : 'GUEST_GOAL'
        }
      end
    end
  end

  def timeout_events
    [
      extract_timeout_information(home_timeout_string, 'home'),
      extract_timeout_information(guest_timeout_string, 'guest')
    ].compact
  end

  def extract_timeout_information(timeout_string, team)
    # some examples
    # 16:22 / III
    # 17:21 / III
    # 17:21 / III
    # 19:01 / 2
    # 5:50   II
    # 12:42/I
    # 1:02 | I
    # 13:53/2
    # III 8:50
    # III / 8:45
    # III - 9:58
    match = /(?<time>\d?\d:\d\d)/.match timeout_string

    return unless match.present? && match['time'].present?

    match_period = %r{(?<period>(I|V)+)|/\s?(?<period_number>\d{1})}.match timeout_string

    return unless match_period.present? && (match_period['period'].present? || match_period['period_number'].present?)

    period = if match_period['period'].present?
               case match_period['period']
               when 'I'
                 1
               when 'II'
                 2
               when 'III'
                 3
               when 'IV'
                 4
               when 'V'
                 5
               end
             elsif match_period['period_number'].present?
               match_period['period_number'].to_i
             end

    {
      event_id: TIMEOUT_EVENT_ID_BASE + (team == 'home' ? 1 : 2),
      event_type: 'timeout',
      event_team: team,
      period:,
      time: match['time'],
      sortkey: "#{period}-#{match['time'].rjust(5, '0')}"
    }
  end

  def formatted_events
    # Einmal je Spiel statt je Ereignis: der Abschnitt hängt an der Liga.
    shootout_period = penalty_shootout_period
    result = (events || []).map do |event|
      e = {
        event_id: event['id'],
        event_type: nil,
        event_team: nil,
        period: event['period'],
        home_goals: event['home_goals'],
        guest_goals: event['guest_goals'],
        time: event['time'],
        sortkey: "#{event['period']}-#{event['time'].to_s.rjust(5, '0')}"
      }

      owngoal = false
      nagoal = false

      e[:event_team] = event['event_team']

      if event['home_number'].present?
        e[:event_team] = 'home' if legacy
        e[:number] = event['home_number']
        owngoal = true if event['home_number'] == 1000
        nagoal  = true if event['home_number'] == 2000
        e[:assist] = event['home_assist'] if event['home_assist'].present?

      elsif event['guest_number'].present?
        e[:event_team] = 'guest' if legacy
        e[:number] = event['guest_number']
        owngoal = true if event['guest_number'] == 1000
        nagoal  = true if event['guest_number'] == 2000
        e[:assist] = event['guest_assist'] if event['guest_assist'].present?
      else
        # Altdaten (Import 2010–2019) enthalten ~1.986 Spiele mit Tor-/Straf-Events ohne
        # Spielernummer – bekannt und nicht reparierbar, daher kein Sentry-Rauschen dafür.
        #
        # Ebenso wenig gemeldet werden Events, die überhaupt keinen Anspruch auf
        # einen Schützen erheben (siehe scoring_event?): Ohne event_type und
        # ohne Tor- oder Strafkennzeichen gibt es nichts zu zählen, es fehlt
        # also auch nichts. Solche Leerzeilen liegen in einzelnen Spielen in der
        # Datenbank und erzeugten eine Meldung pro Seitenaufruf
        # (Sentry SAISONMANAGER-B).
        if !legacy && Game.scoring_event?(event)
          Sentry.capture_message("missing scorer, game: #{id}, event: #{event.to_json}, #{error_meta_info}")
        end
        next
      end

      if Game.penalty_event?(event)
        e[:event_type] = :penalty
        e[:penalty_id] = event['penalty_id'].to_i
        e[:penalty_code_id] = event['penalty_code_id'].to_i

        e[:penalty_type] = penalty_mapping(event)
        e[:penalty_type_string] = penalty_mapping_string(event)
        reason = penalty_reason(event)
        e[:penalty_reason] = reason.present? ? reason['code'] : nil
        e[:penalty_reason_string] = reason.present? ? reason['description'] : nil

      else
        e[:event_type] = :goal
        e[:penalty_code_id] = event['penalty_code_id'].to_i if event['penalty_code_id'].present?
        # Eigentor und „nicht angegeben" gehen vor: beide sind keine Torart,
        # sondern stehen anstelle eines Schützen (Pseudo-Nummern 1000/2000). Die
        # Ereignisliste zeigt in diesen Fällen das Label statt eines Namens; ein
        # technisches Tor würde das Label verdrängen und die Zeile bliebe leer,
        # weil zu 1000/2000 kein Spieler auflösbar ist und der Hinweis am
        # aufgelösten Namen hängt.
        #
        # Das Formular bietet die beiden Einträge am technischen Tor zwar nicht
        # an, das ist hier aber nicht die Absicherung, sondern nur die erste
        # Hürde: es liegt in einem eigenen Repository mit eigenem Deploy, und
        # gespeicherte Ereignisse können aus jeder früheren Fassung stammen.
        # Serverseitig hindert nichts daran, beides zugleich zu schreiben.
        # Die Markierung selbst geht trotzdem mit: Ein technisches Tor bekommt
        # auch mit 2000 keinen Tablet-Schuss (GameShotLinker), und das Tablet
        # sieht nur diese Liste.
        e[:technical_goal] = true if Game.technical_goal?(event)
        if Game.technical_goal?(event) && !owngoal && !nagoal
          e[:goal_type] = :technical
          e[:goal_type_string] = TECHNICAL_GOAL_STRING
        elsif !Game.penalty_shot?(event)
          if owngoal
            e[:goal_type] = :owngoal
            e[:goal_type_string] = 'Eigentor'
          elsif nagoal
            e[:goal_type] = :not_assigned
            e[:goal_type_string] = 'nicht angegeben'
          else
            e[:goal_type] = :regular
            e[:goal_type_string] = 'Tor'
          end

        elsif shootout_decision?(event, shootout_period)
          e[:goal_type] = :penalty_shots
          e[:goal_type_string] = 'Entscheidung im Penalty-Schießen'
        else
          e[:goal_type] = :penalty_shot
          e[:goal_type_string] = 'Strafschuss'
        end
      end

      # penalty code without a penalty
      #
      # Der Pseudo-Code bleibt ausgenommen, und zwar am Code selbst und nicht
      # über penalty_shot?: Ein Alt-Ereignis kann ihn neben einer Torart tragen
      # (technisches Tor), gemeldet werden soll aber nur ein echter Strafgrund
      # ohne Strafe.
      if !legacy && event['penalty_id'].blank? && event['penalty_code_id'].present? &&
         event['penalty_code_id'].to_i != LEGACY_PENALTY_SHOT_CODE_ID
        Sentry.capture_message("missing penalty code, game: #{id}, event: #{event.to_json}, #{error_meta_info}")
      end

      e
    end.compact

    (result + timeout_events).sort_by { |e| e[:sortkey] }
  end

  def error_missing_overtime_checkbox?
    return false if overtime? # cant be missing, is set
    return false unless events.present? # no events recorded, cant be missing

    # we have overtime entries, but the checkbox is not set (see line 1)
    return true if events.map { |event| event['period'] }.max > league.period_count_normal_game

    false
  end

  def error_overtime_wrong_period?
    return false unless events.present? # no events recorded

    # cant be higher then penalty shots
    return true if events.map { |event| event['period'] }.max > league.period_penalty_shots

    # if its equal to ps, we check the clock to end with :00, normal ps time should be: 70:00 (GF), 50 (KF), youth (35)
    period_penalty_shots = league.period_penalty_shots
    events.map do |event|
      event['period'] == period_penalty_shots && event['time'].last(3) != ':00'
    end.reduce(&:|)
  end

  def error_result_zero_after_goals?
    return false unless events.present? # no events recorded

    scores = events.map { |event| [event['home_goals'], event['guest_goals']].sum(&:to_i) }

    error = false
    non_zero = false

    scores.each do |s|
      if s > 0
        non_zero = true
      elsif s == 0 && non_zero
        error = true
        break
      end
    end

    error
  end

  def error_result_not_increasing?
    return false unless events.present? # no events recorded

    scores = events.map { |event| [event['home_goals'], event['guest_goals']] }.map(&:sum)

    # if they dont match, we had an error.
    !(scores == scores.clone.sort)
  end

  def error_last_result_zero_after_goals?; end

  def error_checker
    errors = []

    if error_missing_overtime_checkbox?
      errors << { key: 'missing_overtime_checkbox',
                  text: 'Die Checkbox für Verlängerung wurde nicht ausgewählt, aber es wurde ein Tor in der Verlängerung erzielt', level: :serious }
    end
    if error_overtime_wrong_period?
      errors << { key: 'overtime_wrong_period',
                  text: 'nach der regulären Spielzeit wurden Einträge in der falschen Periode erfasst', level: :serious }
    end
    if error_last_result_zero_after_goals?
      errors << { key: 'last_result_zero_after_goals',
                  text: 'Der letzte Eintrag im Spielbericht ist 0:0, obwohl Tore gefallen sind', level: :serious }
    end
    if error_result_not_increasing?
      errors << { key: 'result_not_increasing', text: 'Die Anzahl der Tore steigt nicht an.',
                  level: :serious }
    end
    if error_result_zero_after_goals?
      errors << { key: 'result_zero_after_goals',
                  text: 'Ein Eintrag im Spielbericht ist 0:0, obwohl vorher Tore gefallen sind', level: :minor }
    end

    errors
  end

  # Der Sortierschlüssel wird durchgängig auf Zahlen normalisiert, und das ist
  # nicht Kosmetik: `period` steht im JSONB mal als Zahl, mal als Zeichenkette.
  # Das Spielbericht-Formular schickt JSON, `parseInt` macht daraus eine Zahl;
  # ein Formular-Post und der Altdaten-Import (`'period' => e['periode']`, roh
  # durchgereicht) hinterlassen Zeichenketten. Treffen beide Formen in einem
  # Spiel aufeinander, bricht der Vergleich mit
  # "ArgumentError: comparison of Array with Array failed" ab, und zwar bei
  # JEDEM weiteren Speichern des Spielberichts. Nachgestellt an einem Spiel mit
  # zwei Zeilen ('1' als Zeichenkette, 2 als Zahl).
  #
  # `to_i` räumt zugleich einen Ordnungsfehler weg: Als Zeichenkette sortierte
  # '10' vor '9'. Bei `row` ist es zusätzlich nil-sicher (eine frisch angehängte
  # Zeile hat noch keine).
  def self.event_sort_key(event)
    [event['period'].to_i, event['time'].to_s.rjust(5, '0'), event['id'].to_i, event['row'].to_i]
  end

  # Spielstand nach jedem Tor, wie sort_events! ihn rechnen würde, ohne die
  # Ereignisse anzufassen: { id => [heim, gast] }.
  def goal_score_history
    home_score = 0
    guest_score = 0
    (events || []).sort_by { |e| Game.event_sort_key(e) }.each_with_object({}) do |e, history|
      next unless e['event_type'] == 'goal'

      e['event_team'] == 'home' ? home_score += 1 : guest_score += 1
      history[e['id'].to_i] = [home_score, guest_score]
    end
  end

  def sort_events!
    events.sort_by! { |e| Game.event_sort_key(e) }
    home_score = 0
    guest_score = 0

    events.map!.with_index do |e, i|
      e['row'] = i + 1

      unless legacy
        if e['event_type'] == 'goal'
          if e['event_team'] == 'home'
            home_score += 1
          else
            guest_score += 1
          end
        end

        e['home_goals'] = home_score
        e['guest_goals'] = guest_score
      end

      e
    end
  end

  # Spieltagsdatum als Date, oder nil. `game_days.date` ist eine Textspalte, und
  # der Altbestand enthält unplausible Einträge. Ein Parse-Fehler darf nicht
  # mitten in einem Mailversand hochkommen (siehe #545).
  def game_date
    Date.parse(game_day&.date.to_s)
  rescue Date::Error, TypeError
    nil
  end

  # Anpfiff als Zeitpunkt in Europe/Berlin, oder nil.
  #
  # `games.start_time` und `game_days.date` sind Textspalten, weder im Modell
  # noch in der Datenbank geprueft -- ein unmoeglicher Wert laesst sich also
  # auch heute noch speichern, die beiden bekannten stammen aber aus dem
  # Altbestand. `game_date` parst das Datum ueber Date.parse und bekommt dafuer
  # einen Date::Error; hier prueft niemand vor, und Time.new scheitert mit dem
  # blanken ArgumentError (Date::Error ist dessen Unterklasse, der rescue deckt
  # also beides ab).
  #
  # Ein einziges solches Spiel riss das Kalender-Abo der GANZEN Liga mit, nicht
  # nur seinen eigenen Termin: Sentry SAISONMANAGER-2T meldet `argument out of
  # range` fuer `/calendar/leagues/680.ics`, und genau dort liegt Spiel 16179
  # mit "12:585" -- derselbe Wert erzeugt nachgerechnet dieselbe Meldung. Das
  # zweite betroffene Spiel ist 3864 mit "16:99". Dieselbe Abwaegung wie beim
  # fehlenden Spieltag in #ical weiter unten: ein fehlender Termin ist besser
  # als eine kaputte Antwort.
  #
  # Die Grenze ist enger, als sie aussieht: Nur was Time.new ablehnt, faellt
  # hierunter -- Minute ueber 59, Stunde ueber 24, Monat ueber 12. Die Stunde
  # 24 selbst ist mit Minute 0 zulaessig (Mitternachts-Konvention) und ein
  # 30. Februar wird still auf den 2. Maerz gerollt. Solche Werte ergeben
  # weiterhin einen Termin, nur den falschen; dagegen hilft nur eine
  # Validierung beim Schreiben.
  #
  # Der Riegel sitzt hier und nicht beim Aufrufer, weil start_date an sieben
  # Stellen gelesen wird: Kalender-Abo (#ical), Hallen-Konfliktpruefung ueber
  # #occupancy_window, Schiedsrichter-Ansetzungskalender, Streaming-Uebersicht,
  # StreamWatchdog und die Arbeitsansicht der Spieltage. Die naechste davon
  # vergaesse den rescue sonst wieder.
  #
  # Protokolliert wie der Nachbarfall in #ical, und aus demselben Grund: Ohne
  # Spur faellt der naechste kaputte Wert niemandem mehr auf, weil die 500er
  # als Melder wegfallen. Kein Sentry-Ereignis, denn der Eintrag traegt keine
  # Handlung, die nicht auch ein Blick in die Spalte erledigt -- und start_date
  # laeuft je Spiel und Abruf.
  def start_date
    return nil if game_day&.date.blank? || start_time.blank?

    ActiveSupport::TimeZone[ICAL_TIMEZONE].parse("#{game_day.date} #{start_time}")
  rescue ArgumentError, TypeError => e
    Rails.logger.warn(
      "[game] Spiel #{id}: Anpfiff #{game_day&.date.inspect} #{start_time.inspect} nicht lesbar (#{e.class}), Termin ausgelassen"
    )
    nil
  end

  def end_date
    start_date && start_date + league.effective_game_duration_minutes.minutes
  end

  # Belegungszeitfenster (Start...Ende) für die Hallen-/Konfliktprüfung.
  # nil, wenn der Anpfiff nicht als Zeitpunkt feststeht — ein Spiel ohne
  # bekannte Startzeit kann nicht zuverlässig auf Überschneidung geprüft werden
  # und löst daher keinen Konflikt aus.
  #
  # Geprüft wird das Ergebnis von #start_date, nicht mehr die Rohspalten: Eine
  # gepflegte, aber unlesbare Zeit kam am `blank?`-Wächter vorbei und ergab
  # `nil...nil`. Das ist in Ruby ein gültiger, TRUTHY Range (beginless und
  # endless zugleich), lief also durch die nil-Prüfung in
  # GameScheduleConflicts#arena_conflicts und starb erst im Vergleich —
  # als „comparison of TimeWithZone with nil failed", drei Ebenen von der
  # Ursache entfernt. Siehe SAISONMANAGER-2T.
  def occupancy_window
    return nil if start_date.nil?

    start_date...end_date
  end

  # Vorsatz im Kalendertitel eines Serienspiels, das entfällt (#ical).
  ICAL_SERIES_OBSOLETE_PREFIX = 'Entfällt (Serie entschieden): '.freeze

  # Titel eines Kalendertermins (SUMMARY), genutzt von #ical.
  #
  # Der Spieltag steht vorn, weil ein Abonnent im Kalender sonst nicht sieht,
  # welcher Spieltag ihn erwartet: Die Begegnung allein ordnet den Termin dem
  # Spielplan nicht zu, und viele Kalender-Programme zeigen in der Monats- und
  # Wochenansicht nur die ersten Zeichen der SUMMARY.
  #
  # Die Beschriftung kommt aus League#game_day_title, derselben Quelle wie die
  # oeffentliche Spielseite (Game#full_hash) und der Spielplan. In einer
  # Pokal-Kategorie heisst der Spieltag dort „Achtelfinale" oder „Runde 3"
  # statt „7. Spieltag"; der Kalender verweist auf genau diese Ansicht und soll
  # denselben Namen nennen.
  #
  # `game_days.number` ist nullable und hat keine Presence-Validierung: Die
  # Verwaltung darf einen Spieltag ohne Nummer anlegen, und Altbestaende tragen
  # sie teils nicht. Ohne Nummer faellt das Praefix ersatzlos weg, sonst stuende
  # dort ein nacktes „. Spieltag" — genau das liefert `game_day_title` fuer nil.
  # Die 0 zaehlt wie keine Nummer: Der Spielplan-Import schreibt `row['A'].to_i`,
  # eine nicht numerische Zelle wird damit zur 0. `positive?` und nicht
  # `present?`, denn `0.present?` ist in Ruby wahr.
  def game_title
    begegnung = "#{home_team_name} - #{guest_team_name} (#{league.name}, #{league.game_operation.short_name})"
    return begegnung unless game_day&.number&.positive?

    "#{league.game_day_title(game_day.number, stage: game_day.stage.to_s)}, #{begegnung}"
  end

  # Öffentliche Spielseite; im öffentlichen Bereich sitzt unterhalb des
  # Spielberichts auch der Upload des Berichtsformulars (einen eigenen
  # Schiedsrichter-Tab gibt es dort nicht).
  #
  # Das Verbandssegment muss GameOperation#slug sein, nicht
  # short_name.downcase: der Router vergleicht gegen slug, und der weicht ab,
  # sobald ein Verband ein eigenes `path` gesetzt hat oder der short_name
  # Leerzeichen bzw. Punkte enthält („1. FBL" → „1-fbl"). Das leagueId-Segment
  # darf die nackte ID bleiben, das Frontend wertet nur die führende Zahl aus.
  def url
    "#{FrontendUrl.base}/#{league.game_operation.slug}/#{league.id}/spiel/#{id}"
  end

  # Ein Termin des Kalender-Abos, oder nil, wenn das Spiel keinen auflösbaren
  # Spieltag hat.
  #
  # `game_day` ist zwar Pflicht (`belongs_to` ohne `optional`), aber
  # `GameDay#games` kennt kein `dependent:`. Ein gelöschter Spieltag lässt
  # seine Spiele also mit einer game_day_id auf einen nicht mehr vorhandenen
  # Datensatz zurück, und über diese Altbestände stolperte `game_title` an
  # `league.name` (Game#league delegiert an `game_day.league`). Das riss den
  # ganzen Kalender mit: eine einzige verwaiste Begegnung machte aus dem Abo
  # einer Mannschaft HTTP 500 (Sentry SAISONMANAGER-3Q), auch für die 25
  # gesunden Spiele daneben. Ein Spiel ohne Spieltag hat weder Datum noch Halle
  # noch Liga, es gibt also nichts zu zeigen; es fällt heraus, so wie ein Spiel
  # ohne Anpfiffzeit (siehe IcalRenderable#render_ical).
  #
  # Anpfiff und Spielende tragen die TZID ausdrücklich. Ohne sie schreibt die
  # Bibliothek eine „floating time": `DTSTART:20261108T140000` ohne Zone und
  # ohne Z. Ein Kalender-Programm liest das als Ortszeit des Betrachters, und
  # die beigelegte VTIMEZONE (siehe IcalRenderable) referenziert dann kein
  # einziger Termin, ist also wirkungslos. In Deutschland fiel das nicht auf,
  # bei einem Abonnenten in London landete der Anpfiff eine Stunde daneben.
  #
  # CREATED und LAST-MODIFIED müssen laut RFC 5545 in UTC stehen, also mit
  # abschließendem Z. Die Bibliothek hängt das Z nur an, wenn die TZID
  # 'UTC' lautet; ein bloßer UTC-Zeitstempel wird sonst ebenfalls als
  # floating time geschrieben.
  #
  # `series_obsolete`: Das Spiel entfällt, weil seine Playoff-Serie entschieden
  # ist (GameSeries, #1010). Der Termin bleibt im Abo, aber als abgesagt
  # (STATUS:CANCELLED) und mit Hinweis vorn im Titel, damit er auch in einem
  # Kalender auffällt, der den Status nicht auswertet. Fiele er stattdessen
  # weg, bliebe er in vielen Programmen als verwaister Termin stehen.
  def ical(series_obsolete: false)
    require 'icalendar'

    # Der Riegel deckt bewusst auch `game_operation`: `game_title` liest dort
    # `short_name`, `url` den `slug`, und `leagues.game_operation_id` ist im
    # Schema nullable. Ohne diese dritte Pruefung bliebe dieselbe Fehlerklasse
    # offen -- und zwar zusaetzlich im LIGA-Abo, das der INNER JOIN in
    # LeaguesController sonst schuetzt, weil dort kein Spiel ohne Spieltag
    # auftauchen kann.
    #
    # Der Ausfall darf nicht spurlos verschwinden. Aufgefallen ist der Fall nur,
    # weil der Googlebot die 500 erzeugte; nimmt man die 500 weg, ohne etwas an
    # ihre Stelle zu setzen, faellt das naechste verwaiste Spiel niemandem mehr
    # auf und das Abo bleibt still lueckenhaft.
    if game_day.nil? || game_day.league.nil? || game_day.league.game_operation.nil?
      Rails.logger.warn(
        "[ical] Spiel #{id} ohne aufloesbaren Spieltag, Liga oder Spielbetrieb, Termin ausgelassen"
      )
      return nil
    end

    event = ::Icalendar::Event.new
    if start_date
      event.dtstart = Icalendar::Values::DateTime.new(start_date, 'tzid' => ICAL_TIMEZONE)
      event.dtend = Icalendar::Values::DateTime.new(end_date, 'tzid' => ICAL_TIMEZONE)
    end
    event.summary = series_obsolete ? "#{ICAL_SERIES_OBSOLETE_PREFIX}#{game_title}" : game_title
    event.status = 'CANCELLED' if series_obsolete

    event.description = "Im Saisonmanager findest du das Spiel mit Liveergebnissen unter #{url}"
    event.uid = "sm_game_#{id}" # important for updating/canceling an event
    event.sequence = Time.now.to_i # important for updating/canceling an event
    event.url = url

    event.location = "#{game_day.arena&.name}, #{game_day.arena&.address}" # location on map

    event.ip_class = 'PUBLIC'
    event.attach = Icalendar::Values::Uri.new url
    event.created = Icalendar::Values::DateTime.new(created_at.utc, 'tzid' => 'UTC')
    event.last_modified = Icalendar::Values::DateTime.new(updated_at.utc, 'tzid' => 'UTC')

    event
  end

  def deletable?
    !started?
  end

  def can_edit_lineup?(user)
    ph = user.permission_hash
    return true if ph[:admin].present?

    # SBK auf den Spielbetrieb des Spiels scopen (seit #58): eine LV-SBK darf
    # nicht jedes Spiel bundesweit bearbeiten. Admin bleibt global. Für einen
    # nationalen Spielbetrieb (FD) kollabiert permission_hash den Scope ohnehin
    # auf 0.
    # Rollen additiv: kein früher return false, denn eine nicht passende
    # SBK-Rolle darf den VM-/TM-Zweig nicht verdecken. Sonst entsteht genau das
    # Aussperr-Problem aus #213.
    if ph[:sbk].present?
      go_id = game_day&.league&.game_operation_id
      return true if ph[:sbk].include?(0) || (go_id.present? && ph[:sbk].include?(go_id))
    end

    # Rollen additiv: die VM-Prüfung darf nicht per return abbrechen, sonst
    # verliert ein VM, der zugleich TM einer beteiligten Mannschaft ist, den
    # Zugriff auf genau dieses Spiel.
    if ph[:vm].present?
      # Vereine beider Mannschaften, SG-Partner nur bei gesetztem Kennzeichen
      # (Team#all_club_ids, api#891 Abschnitt 4).
      team_club_ids = [home_team&.all_club_ids, guest_team&.all_club_ids].flatten.compact
      hosting_ids   = [game_day&.club_id].compact
      return true if ph[:vm].intersection(team_club_ids + hosting_ids).present?
    end

    return true if hosting_club_team_manager?(user)

    ph[:tm].present? && (ph[:tm].include?(home_team_id) || ph[:tm].include?(guest_team_id))
  end

  # Teammanager eines Vereins, der diesen Spieltag ausrichtet.
  #
  # Am Tisch sitzt der Ausrichter, und an einem Turnierspieltag im Nachwuchs
  # führt er den Bericht für alle Spiele des Tages -- auch für die, an denen
  # keine eigene Mannschaft beteiligt ist. Für den Vereinsmanager gilt das
  # längst (hosting_ids in can_edit_lineup?), für den Teammanager fehlte es: Er
  # sah angemeldet nur die Spiele seiner eigenen Mannschaft und kam an die
  # übrigen nur über den Sekretariatslink heran, den er sich selbst erst
  # ausstellen musste.
  #
  # Über den Verein und nicht über die Mannschaften dieses Spieltags: Gefragt
  # ist, wer ausrichtet, und das ist eine Eigenschaft des Vereins. Der
  # Sekretariatslink verlangt zusätzlich eine eigene Mannschaft am Spieltag
  # (GameDayLinkAuthorization) -- dort geht es darum, einen Zugang an Dritte
  # auszugeben, hier um den eigenen Zugriff.
  #
  # `User#tm_club_ids` zählt die Vereine der eigenen Mannschaften aus der
  # laufenden Saison, bei einer Spielgemeinschaft alle beteiligten
  # (Team#all_club_ids). Richtet die Spielgemeinschaft unter dem Partnerverein
  # aus, sitzt derselbe Tisch dort.
  #
  # Nur für die laufende Saison. `tm_club_ids` ist zwar auf der Nutzerseite auf
  # die laufende Saison gefiltert, `game_days.club_id` trägt aber keine Saison:
  # Ohne diese Grenze könnte ein heutiger Teammanager den Bericht jahrealter
  # Spieltage seines Vereins anfassen, und `set_string`/`set_flag` sind auch bei
  # abgeschlossenem Bericht offen -- der Vermerk der Schiedsrichter von 2018
  # wäre überschreibbar. Der Ausrichter führt den Tisch des laufenden
  # Spielbetriebs, nicht das Archiv.
  def hosting_club_team_manager?(user)
    host_club_id = game_day&.club_id
    return false if host_club_id.blank?
    return false unless current_season?

    user.tm_club_ids.include?(host_club_id)
  end

  # `leagues.season_id` ist eine Textspalte, verglichen wird deshalb als Text.
  # Ohne Liga am Spieltag (nullable) gibt es keine Saison und damit keinen
  # Zugriff -- fail closed wie beim fehlenden Ausrichter.
  def current_season?
    season = game_day&.league&.season_id
    season.present? && season.to_s == Setting.current_season_id.to_s
  end

  def user_permissions(user)
    perm = []

    go = league.game_operation_id
    game_day_club_id = game_day.club_id

    # we calculate the intersection between this and the users permissions
    #  e.g. [0,1] & [0] => [0]
    #  if we have a non empty array, the permission is present.
    global_or_go = [0, go]

    admin = user.permission_hash[:admin].present? && (global_or_go & user.permission_hash[:admin]).present?
    sbk = user.permission_hash[:sbk].present? && (global_or_go & user.permission_hash[:sbk]).present?
    rsk = user.permission_hash[:rsk].present? && (global_or_go & user.permission_hash[:rsk]).present?

    # edit home team players before game
    if admin || sbk || (user.permission_hash[:vm].to_a & Array(home_team&.all_club_ids)).present? || user.permission_hash[:vm].to_a.include?(home_team_id)
      perm << :pregame_edit_home
    end
    # edit guest team players before game
    if admin || sbk || (user.permission_hash[:vm].to_a & Array(guest_team&.all_club_ids)).present? || user.permission_hash[:vm].to_a.include?(guest_team_id)
      perm << :pregame_edit_guest
    end

    # only allowed to edit nominated_referees
    perm << :edit_referee_nomination if admin || sbk || rsk

    # edit all game info
    tm = user.permission_hash[:tm].to_a
    perm << :edit_game_report if admin || sbk ||
                                 user.permission_hash[:vm].to_a.include?(game_day_club_id) ||
                                 hosting_club_team_manager?(user) ||
                                 tm.include?(home_team_id) || tm.include?(guest_team_id)

    # edit all game info
    perm << :edit_game if admin || sbk

    # check match record after entry by club users
    perm << :check_game if admin || sbk

    perm
  end

  def correct_teams!
    self.home_team_id = nil if home_team_id.blank? || home_team_id.zero?
    self.guest_team_id = nil if guest_team_id.blank? || guest_team_id.zero?
  end

  # Alle Spiele, die den Spieler referenzieren – in `players` (home/guest),
  # `starting_players` oder `awards` (jeweils Normal-Hash- oder Legacy-Array-Format).
  # jsonb_path_exists findet Integer-Werte bei beliebiger Verschachtelung,
  # unabhängig vom Speicherformat.
  def self.referencing_player(player_id)
    in_players = where("players->'home' @> ?", [{ player_id: player_id }].to_json)
                 .or(where("players->'guest' @> ?", [{ player_id: player_id }].to_json))
    path = '$.** ? (@ == $v)'
    # ::integer ist Pflicht, seit die Werte als echte Bind-Parameter statt als
    # eingesetzter Text in die Abfrage gehen (Rails 7.2). jsonb_build_object
    # nimmt "any" entgegen und kann den Typ eines untypisierten Parameters nicht
    # herleiten; Postgres bricht sonst mit "could not determine data type" ab.
    in_sp_awards = where(
      "jsonb_path_exists(starting_players, ?::jsonpath, jsonb_build_object('v', ?::integer)) OR " \
      "jsonb_path_exists(awards, ?::jsonpath, jsonb_build_object('v', ?::integer))",
      path, player_id, path, player_id
    )
    where(id: in_players).or(where(id: in_sp_awards))
  end

  # Kommt der Spieler in diesem Spiel vor – in players, starting_players oder
  # awards (Hash- oder Legacy-Array-Format)?
  def player_in_lineup?(player_id)
    return true if players&.dig('home')&.any? { |p| p['player_id'] == player_id }
    return true if players&.dig('guest')&.any? { |p| p['player_id'] == player_id }

    %w[home guest].each do |side|
      [starting_players&.dig(side), awards&.dig(side)].each do |entry|
        if entry.is_a?(Hash)
          return true if entry.value?(player_id)
        elsif entry.is_a?(Array)
          return true if entry.any? { |e| e.is_a?(Hash) && e['player_id'] == player_id }
        end
      end
    end
    false
  end

  def self.start_end_games
    return
    gds = GameDay.where date: Date.today
    games = gds.map(&:games).map(&:all).flatten
    t = Time.now

    filtered_games = games.select do |g|
      hour, minute = g.start_time.split(':')

      hour.to_i <= t.hour && minute.to_i < t.min
    end

    gds_yesterday = GameDay.where date: Date.yesterday
    games_yesterday = gds_yesterday.map(&:games).map(&:all).flatten

    all_games = [filtered_games, games_yesterday].flatten.compact

    all_games.each do |g|
      if !g.started? && g.players.present? && g.players['home'].present? && g.players['guest'].present?
        g.started = true
        g.save
      end
      if g.started? && !g.ended? && g.time_keeper_signed? && g.record_keeper_signed? && g.referee1_signed? && g.referee2_signed?
        g.ended = true
        g.save
      end
    end
  end

  def self.autofill_teams!(league_id: nil)
    games = Game.not_started.has_autofill_condition
    games = games.where(game_day_id: GameDay.where(league_id:).select(:id)) if league_id
    games.each do |game|
      %w[home_team guest_team].each do |team|
        next unless game["#{team}_filling_rule"].present? && game["#{team}_filling_parameter"].present?

        if game["#{team}_filling_rule"].starts_with? 'game_'
          reference_game = Game.find(game["#{team}_filling_parameter"])

          team_id = reference_game.send(game["#{team}_filling_rule"].to_sym)
          # we can fill, because the game has a set winner/loser
          game["#{team}_id"] = team_id if team_id
        end

        next unless game["#{team}_filling_rule"].starts_with? 'place_'

        group = game["#{team}_filling_rule"].gsub('place_', 'group_')
        game_league_id = game.game_day.league_id
        game_day_ids = GameDay.where(league_id: game_league_id).pluck(:id)

        group_games = Game.where(game_day_id: game_day_ids, group_identifier: group)
        # Erst füllen, wenn die Gruppe existiert UND ALLE Gruppenspiele
        # abgeschlossen sind. Wir zählen die abgeschlossenen Spiele explizit:
        # die frühere Prüfung via `match_record_not_closed` (SQL `NOT IN (...)`)
        # übersah ungespielte Spiele mit `game_status = NULL` und füllte
        # Platzierungsspiele teils schon vor Beginn der Gruppenphase aus der
        # noch leeren Tabelle (#515).
        closed_count = group_games.where(game_status: %w[match_record_closed finalized]).count
        next if group_games.empty? || closed_count < group_games.count

        place = game["#{team}_filling_parameter"].to_i
        table = game.league.grouped_table
        sub_table = table[group]&.fetch(:table, nil)
        next if sub_table.nil? || sub_table[place - 1].nil?

        team_id = sub_table[place - 1][:team_id]

        game["#{team}_id"] = team_id if team_id && (team_id != game["#{team}_id"])
      end
      game.save
    end

    []
  end

  private

  # Ohne kampflose Wertung gibt es kein festgesetztes Forfait-Ergebnis. Der
  # Ruecksprung auf die regulaere Wertung raeumt es deshalb mit ab, statt es
  # als Karteileiche stehen zu lassen.
  def clear_forfait_goals_without_forfait
    return if forfait?

    self.forfait_home_goals = nil
    self.forfait_guest_goals = nil
  end

  # Ohne Protest keine Parteien; Reihenfolge und Dubletten wie in der Maske.
  def normalize_protest_parties
    self.protest_parties = protest? ? PROTEST_PARTIES & Array(protest_parties).map(&:to_s) : []
  end

  # Nur Parteien, die für dieses Spiel wählbar sind. „host" bei einem
  # Ausrichter, der zugleich Heimteam ist, wäre eine Dublette von „home".
  def protest_parties_available
    invalid = Array(protest_parties) - available_protest_parties
    return if invalid.empty? || !protest_parties_changed?

    errors.add(:base, "Diese Protestpartei ist für das Spiel nicht wählbar: #{invalid.join(', ')}")
  end

  def normalize_group_identifier
    return if group_identifier.nil?

    text = group_identifier.to_s.strip
    self.group_identifier = text.empty? || GROUP_PLACEHOLDERS.include?(text.downcase) ? nil : text
  end

  def normalize_decides_place
    self.decides_place = nil if decides_place.blank? || decides_place.to_i.zero?
  end

  def home_and_guest_team_differ
    return if home_team_id.blank? || home_team_id != guest_team_id

    # Als :base mit Spielnummer: Der Spielplan-Import meldet den Fehler über
    # RecordInvalid#message, dort muss erkennbar sein, welches Spiel gemeint ist.
    nummer = game_number.present? ? "Spiel #{game_number}: " : ''
    errors.add(:base, "#{nummer}Heim- und Gastteam sind dieselbe Mannschaft")
  end

  def decides_place_only_without_group
    return if decides_place.blank? || group_identifier.blank?

    errors.add(:decides_place, 'nur bei Spielen ohne Gruppe (Platzierungsspielen)')
  end

  def forfait_goals_are_a_complete_pair
    return if forfait_home_goals.nil? == forfait_guest_goals.nil?

    errors.add(:base, 'Ein Forfait-Ergebnis braucht beide Torzahlen.')
  end

  def flush_league_caches
    flush_player_stats_caches
    # Die ausführliche Statistik liest die Strafen des Spielberichts für die
    # Spielstärke und Situation jedes Schusses (GameShotStrength).
    GameShotStats.flush!(self) if saved_change_to_events?

    league_id = game_day&.league_id
    return if league_id.blank?

    %w[schedule current_schedule table grouped_table final_standing scorer shot_stats].each do |key|
      Rails.cache.delete("leagues/#{league_id}/#{key}")
    end

    # Folgeligen, die Punkte (oder Tore) aus dieser Liga als Vorrunde
    # übernehmen, rechnen ihre Tabelle mit diesem Ergebnis (LeaguePrerounds).
    League.dependent_on_preround(league_id).each do |dependent_id|
      Rails.cache.delete("leagues/#{dependent_id}/table")
    end

    # Spieltag-Schedule gezielt löschen (kein delete_matched: das würde bei
    # jedem Game-Save alle Cache-Keys unter Lock scannen). Wechselt ein Spiel
    # den Spieltag, bleibt der alte Key bis zum TTL-Ablauf (≤5 min) stale –
    # bewusst in Kauf genommen.
    #
    # Alle Deletes hier setzen voraus, dass sich sämtliche Webprozesse
    # denselben Cache teilen. Solange Produktion einprozessig mit einem
    # MemoryStore lief, war das von selbst gegeben. Sobald Puma mehrere Worker
    # startet (WEB_CONCURRENCY, gesetzt im docker-Repo), leistet es der
    # geteilte Redis aus config/environments/production.rb. Ein prozesslokaler
    # Cache würde diese Invalidierung unwirksam machen – dann lieferten die
    # übrigen Worker bis zu fünf Minuten alte Tabellen und Spielstände aus;
    # config/initializers/shared_cache_required.rb lässt diese Kombination
    # deshalb gar nicht erst starten.
    gd_number = game_day&.number
    Rails.cache.delete("leagues/#{league_id}/game_day_schedule/#{gd_number}") if gd_number

    flush_series_game_day_schedules(league_id, gd_number)
  end

  # Ein Ergebnis in einer Playoff-Serie ändert Stand und „entfällt“ auch an den
  # übrigen Spielen der Serie (GameSeries, #1010). Liegen sie auf anderen
  # Spieltagen, sind deren Spieltag-Schedules mit zu löschen, sonst zeigten
  # sie bis zu fünf Minuten den alten Stand. Nur bei Spielen mit
  # Serien-Titel, also ohne Mehraufwand für alle übrigen.
  def flush_series_game_day_schedules(league_id, own_number)
    return if series_title.blank?

    numbers = GameDay.joins(:games)
                     .where(league_id:, games: { series_title: })
                     .distinct.pluck(:number)
    (numbers - [own_number]).compact.each do |number|
      Rails.cache.delete("leagues/#{league_id}/game_day_schedule/#{number}")
    end
  end

  # Spielerstatistik-Cache (PlayersController#stats) für alle Spieler dieser
  # Aufstellung invalidieren. Sonst blieben Korrekturen an Spielberichten —
  # auch an bereits abgeschlossenen Saisons (Langzeit-TTL 1 Woche) — bis zum
  # TTL-Ablauf im öffentlichen Profil unsichtbar. Der Key trägt stets die
  # aktuelle Saison, unabhängig davon, zu welcher Saison das Spiel gehört.
  def flush_player_stats_caches
    season_id = Setting.current_season_id.to_i
    lineup_player_ids.each do |pid|
      Rails.cache.delete("players/#{pid}/stats/closed/#{season_id}")
      Rails.cache.delete("players/#{pid}/stats/current/#{season_id}")
    end
  end

  def lineup_player_ids
    return [] unless players.is_a?(Hash)

    ids = %w[home guest].flat_map { |side| Array(players[side]).map { |p| p['player_id'] } }
    ids.compact.uniq
  end
end
