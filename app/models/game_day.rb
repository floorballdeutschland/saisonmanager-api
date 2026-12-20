class GameDay < ApplicationRecord
  # Änderungshistorie (#921): Wer hat Ausrichter, Halle, Datum, Nummer oder
  # Phase geändert? Nur diese Felder lösen eine Version aus; Erinnerungs- und
  # Benachrichtigungsstempel nicht, sonst stünde die Historie voller Läufe der
  # Hintergrundjobs.
  HISTORY_ATTRIBUTES = %w[league_id arena_id club_id number date stage].freeze
  has_paper_trail only: HISTORY_ATTRIBUTES

  has_many :games, inverse_of: :game_day
  has_many :game_day_referee_confirmations, dependent: :destroy
  has_many :game_day_team_confirmations, dependent: :destroy
  # Seit der Link mehrere Spieltage abdecken kann, hängt er nicht mehr an einem
  # einzelnen: gelöscht wird nur die Zuordnung. Ein Link, der dadurch keinen
  # Spieltag mehr abdeckt, erlaubt nichts und läuft ohnehin bald ab.
  has_many :game_day_secretary_link_game_days, dependent: :destroy
  has_many :game_day_secretary_links, through: :game_day_secretary_link_game_days
  # Ohne diese Zeile scheiterte das Löschen eines spielfreien Spieltags mit
  # Overlay-Zugang am Fremdschlüssel (500 statt Löschung, Spieltag 20264).
  has_one :game_day_overlay_link, dependent: :destroy
  has_many :game_day_overlay_read_links, dependent: :destroy
  belongs_to :league
  # arena/club sind bewusst optional: Der Spielplan-Import erlaubt lückenhafte
  # Vorlagen (Halle/Ausrichter noch offen -> nil). DB-Spalten sind nullable und
  # die Serialisierung (full_hash/hosting_club) ist durchgängig nil-sicher.
  belongs_to :arena, optional: true
  belongs_to :club, optional: true

  # `date` ist eine Textspalte, und der ganze Bestand liest sie defensiv, weil
  # sie als unzuverlässig bekannt ist: TO_DATE(NULLIF(...)) in
  # admin/game_days_controller, Date.strptime mit rescue in
  # referee_feedback_window, Date.parse mit rescue in
  # admin/referee_assignments_controller. Geschrieben wurde sie dagegen ungeprüft,
  # `GameDay.create!(date: '11.08.2026')` ging durch. Solange jeder Leser sich
  # selbst schützt, bleibt das beherrschbar; beim öffentlichen Livestream-Abruf
  # ist es das nicht, weil dort eine leere Liste als Aussage gerendert wird
  # ("heute wird nichts übertragen") und ein abweichend formatierter Datensatz
  # nicht von einem ruhigen Tag zu unterscheiden ist.
  #
  # allow_blank wegen der Altbestände: Halle und Ausrichter dürfen offen bleiben
  # (s. oben), das Datum ebenso.
  #
  # `if: date_changed?` ist der Kern und nicht Beiwerk: Eine bestehende Zeile mit
  # abweichendem Format bleibt speicherbar, solange niemand ihr Datum anfasst.
  # Ohne diese Bedingung würde die Validierung an einem solchen Datensatz jedes
  # Speichern blockieren, auch das Setzen von Halle oder Ausrichter, und zwar
  # bevor irgendwer den Bestand gesichtet hat. Wer das Datum ändert, muss es
  # dagegen richtig hinschreiben.
  DATE_FORMAT = /\A\d{4}-\d{2}-\d{2}\z/
  validates :date, format: { with: DATE_FORMAT, message: 'muss im Format JJJJ-MM-TT vorliegen' },
                   allow_blank: true, if: :date_changed?

  # Das Formular schickt für eine leere Auswahl bei Halle und Ausrichter eine 0
  # statt nichts. Als ID ist die 0 wertlos, und weil `optional: true` die
  # Existenz nicht prüft, lief sie ungebremst bis in die Fremdschlüssel und kam
  # als 500 zurück (PG::ForeignKeyViolation, Sentry SAISONMANAGER-3F). Gemeint
  # ist "nicht gesetzt", also wird sie dazu gemacht.
  before_validation :normalize_blank_references

  # Phase des Spieltags (#1007). Gespeichert wird der Schlüssel, der Text
  # entsteht bei der Anzeige (League#game_day_title): keine Schreibvarianten
  # wie „VF“ neben „Viertelfinale“. `round` hängt die Spieltagsnummer an.
  STAGES = %w[round round_of_16 quarterfinal semifinal final].freeze
  STAGE_TITLES = {
    'round_of_16' => 'Achtelfinale',
    'quarterfinal' => 'Viertelfinale',
    'semifinal' => 'Halbfinale',
    'final' => 'Finale'
  }.freeze

  validates :stage, inclusion: { in: STAGES }, allow_blank: true

  def self.stage_title(stage, number)
    return "Runde #{number}" if stage.to_s == 'round'

    STAGE_TITLES[stage.to_s]
  end

  # Die Phase gilt je Spieltagsnummer einer Liga, nicht je Datensatz: Ein
  # Viertelfinale in zwei Hallen sind zwei Spieltage mit derselben Nummer, und
  # die Reiter kennen nur die Nummer. Ein neuer Spieltag ohne eigene Angabe
  # übernimmt deshalb die Phase seiner Nummer; wer sie an einem setzt oder
  # leert, tut es für alle.
  #
  # Wer nur die Nummer wechselt, sortiert den Spieltag in eine bestehende Runde
  # ein und will deren Phase nicht ändern: Hat die neue Nummer eine Phase, gilt
  # sie auch dann, wenn der Spieltag eine andere mitbringt. Nur wer im selben
  # Speichern die Phase ausdrücklich ändert, setzt sie für die neue Nummer.
  before_save :inherit_stage, if: -> { (new_record? || will_save_change_to_number?) && !will_save_change_to_stage? }
  after_save :sync_stage_to_siblings, if: -> { !syncing_stage && (saved_change_to_stage? || saved_change_to_number?) }

  # Der Spielplan nennt die Phase je Spiel (#1034) und ist fünf Minuten
  # gecacht. Ohne Leerung zeigte der Spielplan bis dahin die alte Phase, die
  # ungecachten Reiter (leagues/:id) aber schon die neue. Einmal je Speichern
  # genügt: Die Geschwister (syncing_stage) liegen
  # auf derselben Nummer und damit in denselben Schlüsseln.
  after_commit :flush_schedule_caches,
               if: -> { !syncing_stage && (saved_change_to_stage? || saved_change_to_number?) }

  # Gesetzt, während ein Spieltag die Phase von einem Geschwister übernimmt:
  # Er stößt dann selbst keine Angleichung an.
  attr_accessor :syncing_stage

  # Die Zugangslinks gelten im Fenster um den Spieltag (GameDayLinkWindow).
  # Wird er verschoben, zieht das Fenster mit: Ein vorab ausgedruckter Zettel
  # soll am neuen Termin gelten und nicht am alten verfallen. Nur laufende
  # Links, ein abgelaufener kommt dadurch nicht zurück.
  #
  # `update_all` und `update_column` umgehen den Hook. Die Spieltagsmaske
  # (GameDaysController#update) speichert über `update`, der Spielplan-Import
  # legt nur neu an. Ein Massenumbau per SQL müsste die Links selbst nachziehen.
  after_update :refresh_link_windows, if: :saved_change_to_date?

  # `optional: true` erlaubt nil, prüft aber nicht, ob eine gesetzte ID
  # existiert. Ohne diese Prüfung entscheidet das erst die Datenbank, und dann
  # ist es ein Serverfehler statt einer Rückmeldung am Feld.
  validates :club, presence: { message: 'gibt es nicht' }, if: -> { club_id.present? }
  validates :arena, presence: { message: 'gibt es nicht' }, if: -> { arena_id.present? }

  # 14
  scope :past_games, lambda {
                       where("TO_DATE(date, 'YYYY-MM-DD') > (now()::date - interval '14 days') AND TO_DATE(date, 'YYYY-MM-DD') <= (now()::date + interval '100 days') ")
                     }

  # Alle Spieltage, die am selben Tag in derselben Halle stattfinden, inklusive
  # self. Das Spielsekretariat sitzt pro Halle und Tag am Tisch, nicht pro Liga:
  # spielen dort nacheinander mehrere Ligen, gehören sie in denselben Link.
  #
  # `date` ist eine Text-Spalte, der Vergleich also ein reiner Stringvergleich.
  # Der Spielplan-Import schreibt durchgängig YYYY-MM-DD; ein abweichend
  # formatierter Altdatensatz fände seine Geschwister nicht und bekäme einfach
  # einen Link nur für sich – kein Rechteproblem, nur weniger Komfort.
  def hall_day_siblings
    return GameDay.where(id: id) if arena_id.blank? || date.blank?

    GameDay.where(arena_id: arena_id, date: date)
  end

  # --- Bestätigungsfenster der Gastmannschaften -------------------------------
  #
  # Jede Gastmannschaft bestätigt einen Spieltag eigenständig als ordnungsgemäß
  # durchgeführt oder beanstandet ihn (GameDayTeamConfirmation). Bleibt sie stumm,
  # gilt der Spieltag nach TEAM_AUTO_CONFIRM_HOURS als bestätigt.
  # Vorgabe; maßgeblich ist der Wert aus den Fristen (#1062 Teil B).
  TEAM_AUTO_CONFIRM_HOURS = 48

  def self.team_auto_confirm_duration
    Setting.deadline_duration('team_auto_confirm_hours')
  end

  # Die Frist gilt in deutscher Zeit, nicht in der des Servers (UTC). Ohne
  # Umrechnung endete sie fuer einen Spieltag am 13.09. am 16.09. um 01:59
  # deutscher Zeit, und genau dieser Zeitpunkt stuende in der Mail an die
  # Gastmannschaften.
  TEAM_CONFIRMATION_ZONE = ActiveSupport::TimeZone['Europe/Berlin'].freeze

  # Ende dieses Fensters, oder nil, wenn es sich aus dem Datensatz nicht ergibt.
  #
  # Gezählt wird ab dem SPÄTEREN von zwei Zeitpunkten: dem Ende des Spieltags und
  # der Benachrichtigung der Gastmannschaften. Vorher zählte allein das Ende des
  # Spieltags. Die Mail an die Gastmannschaften geht aber erst raus, wenn der
  # Ausrichter den Spielbericht abschließt -- tut er das zwei Tage später, war das
  # Fenster beim Eintreffen der Mail schon zu und der Spieltag automatisch
  # bestätigt, ohne dass die Gastmannschaft je eine Gelegenheit hatte.
  #
  # Ein spät nachgeholter Abschluss öffnet das Fenster damit erneut. Das ist
  # gewollt: Vor dem Abschluss kann eine Gastmannschaft die Angaben des
  # Ausrichters nicht beurteilen, weil es sie noch nicht gibt.
  #
  # Wirft ArgumentError/TypeError bei unlesbarem `date` (Textspalte, s. oben). Die
  # Aufrufer fangen das und protokollieren es, statt hier still nil zu liefern --
  # ein unlesbares Datum ist ein Datenfehler und keine leere Angabe.
  #
  # `notified_at` ist uebergebbar, damit der Versand die Frist BERECHNEN kann,
  # bevor er sie festschreibt: Wirft das Datum, ist nichts gestempelt und nichts
  # verschickt. Andernfalls haette ein unlesbares Datum die Frist um 48 Stunden
  # verschoben, ohne dass jemand benachrichtigt wurde.
  def team_confirmation_deadline(notified_at = team_confirmation_notified_at)
    starts = []
    starts << Date.parse(date).in_time_zone(TEAM_CONFIRMATION_ZONE).end_of_day if date.present?
    starts << notified_at if notified_at.present?
    return nil if starts.empty?

    starts.max + GameDay.team_auto_confirm_duration
  end

  def hosting_club
    club.name if club.present?
  end

  # Die Mannschaft, die diesen Spieltag ausrichtet.
  #
  # Ausrichter ist der Verein in `club_id`; zusammen mit der Liga dieses
  # Spieltags ist das genau eine Mannschaft. Ein Spielverbund richtet über einen
  # seiner Vereine aus, deshalb `Team.by_club_id` (das zieht `syndicate_clubs`
  # mit) statt eines schlichten Vergleichs auf `teams.club_id`.
  #
  # DIESE METHODE IST DIE EINZIGE STELLE, DIE "wer richtet aus" BEANTWORTET.
  # Der Streamschlüssel hängt daran -- gesendet wird aus der Halle, und wer die
  # Halle stellt, stellt die Technik. Ein zweiter Weg zur selben Frage liefe
  # unweigerlich auseinander, und der Unterschied fiele erst auf, wenn eine
  # Übertragung auf dem falschen Kanal landet. Auch StreamWatchdog fragt hier.
  #
  # nil, wenn der ausrichtende Verein in dieser Liga keine oder mehr als eine
  # Mannschaft hat. Mehrdeutig heißt hier bewusst "unbekannt": Wer daraus einen
  # Streamschlüssel liest, sendet sonst auf einen geratenen Kanal.
  def hosting_team
    # Ohne Ausrichter gibt es keine ausrichtende Mannschaft. Ohne diesen Riegel
    # liefe `Team.by_club_id(nil)` in `where(club_id: nil)` -- und `teams.club_id`
    # ist ebenfalls nullable. Gibt es in der Liga genau eine vereinslose
    # Mannschaft, gälte die als Ausrichter und ihr Streamschlüssel würde
    # herausgegeben. `game_days.club_id` ist wirklich nil-fähig: Die leere
    # Auswahl im Formular kommt als 0 an und wird zu nil normalisiert.
    return nil if club_id.blank?

    kandidaten = Team.by_club_id(club_id).where(league_id: league_id).to_a
    kandidaten.size == 1 ? kandidaten.first : nil
  end

  # Der YouTube-Streamschlüssel, über den dieser Spieltag gesendet wird, oder nil.
  def stream_key
    hosting_team&.stream_key
  end

  # Die Sichtbarkeit, mit der eine Übertragung dieses Spieltags angelegt wird.
  #
  # Am AUSRICHTER und nicht an der Heimmannschaft, aus demselben Grund wie der
  # Streamschlüssel: Gesendet wird aus der Halle, und die Zusage gilt dem Verein,
  # der sie stellt. Ein Ausrichter mit Zusage nimmt damit auch die Partien mit,
  # in denen er nicht Heim ist -- und das ist beabsichtigt, denn parallel sendet
  # er sie alle.
  #
  # Über `club` und nicht über `hosting_team&.club`: Ausrichter ist der Verein in
  # `club_id`, und der steht auch dann fest, wenn die Mannschaft mehrdeutig ist
  # (dann gibt es keinen Schlüssel, aber die Zusage gilt trotzdem).
  def stream_privacy_default
    club&.stream_default_unlisted ? 'unlisted' : 'public'
  end

  def deletable?
    !games.present? # TODO: current_season?!
  end

  # Passt der Ausrichter zu den Mannschaften dieses Spieltags? (#921)
  #
  # Anlass war ein Spieltausch: Die Teams im Spiel wurden getauscht, der
  # Ausrichter im Spieltag nicht. Zugang und Mails gingen danach an den Verein,
  # der gar nicht mehr Gastgeber war.
  #
  # - Ein Spiel am Spieltag: Der Ausrichter stellt die Heimmannschaft.
  # - Mehrere Spiele: Er spielt in mindestens einem mit. Ob er dabei Heimteam
  #   ist, ist je Landesverband verschieden (Bestand Saison 18: 113 Spieltage,
  #   an denen er nur Gast ist).
  # Spielgemeinschaften zählen über jeden beteiligten Verein (Team#all_club_ids).
  #
  # nil heißt "keine Aussage": Meisterschaft (DM, Trophy), kein Ausrichter,
  # noch kein Spiel mit fester Heimmannschaft.
  #
  # Die Spiele werden frisch gelesen, nicht über die Assoziation: Die Prüfung
  # läuft vor und nach einem Speichern, ein zwischengespeicherter Stand gäbe
  # beide Male dieselbe Antwort.
  def host_matches_teams?
    return nil if club_id.blank? || league.nil? || league.league_type == 'champ'

    relevant = Game.where(game_day_id: id).where('home_team_id > 0').to_a
    return nil if relevant.empty?

    team_ids = if relevant.size == 1
                 [relevant.first.home_team_id]
               else
                 relevant.flat_map { |game| [game.home_team_id, game.guest_team_id] }.compact.uniq
               end
    Team.where(id: team_ids).any? { |team| team.all_club_ids.compact.map(&:to_i).include?(club_id.to_i) }
  end

  # Text für den Hinweis, wenn der Ausrichter nicht (mehr) passt. Bewusst nur
  # ein Hinweis: Ein externer Ausrichter kommt vor (zentrale Spieltage), das
  # Speichern bleibt deshalb immer erlaubt.
  def host_mismatch_warning
    name = club&.name || 'Der Ausrichter'
    einzel = Game.where(game_day_id: id).where('home_team_id > 0').count == 1
    wo = "Spieltag #{number}"
    if einzel
      "Ausrichter #{name} stellt an #{wo} nicht die Heimmannschaft. " \
        'Bitte prüfen, ob der Ausrichter im Spieltag angepasst werden muss.'
    else
      "Ausrichter #{name} spielt an #{wo} in keinem Spiel mit. " \
        'Bitte prüfen, ob der Ausrichter im Spieltag angepasst werden muss.'
    end
  end

  # Hinweis nach einer Änderung an den Spielen: nur, wenn der Ausrichter vorher
  # passte und jetzt nicht mehr. So meldet sich der Spieltausch, aber nicht jeder
  # Spieltag mit gewolltem externem Ausrichter bei jedem Speichern.
  def host_warning_after_change(matched_before)
    return nil unless matched_before == true && host_matches_teams? == false

    host_mismatch_warning
  end

  # Die Spiele des Spieltags ohne die einer schon entschiedenen Playoff-Serie
  # (#1010, GameSeries). Ein solches Spiel steht weiter im Spielplan, findet
  # aber nicht statt: Es bekommt keinen Bericht, keine Ansetzung und keinen
  # Scan. Wo ein Spieltag „vollständig“ sein muss, zählt es deshalb nicht mit.
  def games_taking_place
    list = games.to_a
    obsolete = GameSeries.obsolete_game_ids(list)
    list.reject { |game| obsolete.include?(game.id) }
  end

  def full_hash(with_games = false)
    h = {
      id:,
      arena_id:,
      arena: arena&.full_hash,
      club_id:,
      club: club&.full_hash,
      date:,
      league_id:,
      deletable: deletable?,
      number:,
      stage:
    }

    # home_team/guest_team (+ club für die Logo-Fallbacks) eager laden, sonst
    # zieht meta_hash pro Spiel je eine Team-/Club-Query nach.
    if with_games
      h[:games] = games.includes(home_team: :club, guest_team: :club)
                       .order(Arel.sql("NULLIF(game_number, '')::integer NULLS LAST"))
                       .map(&:meta_hash)
    end

    h
  end

  private

  def refresh_link_windows
    GameDayOverlayLink.active.where(game_day_id: id).find_each(&:refresh_window!)
    GameDayOverlayReadLink.active.where(game_day_id: id).find_each(&:refresh_window!)
    game_day_secretary_links.merge(GameDaySecretaryLink.active).find_each(&:refresh_window!)
  end

  def normalize_blank_references
    self.club_id = nil if club_id.to_i.zero?
    self.arena_id = nil if arena_id.to_i.zero?
    self.stage = nil if stage.blank?
  end

  def siblings
    GameDay.where(league_id:, number:).where.not(id:)
  end

  # Die Spielplan-Schlüssel aus Game#flush_league_caches. Bei einer Umnummerierung
  # auch der Spieltag-Schedule der alten Nummer, aus dem das Spiel wegzieht.
  def flush_schedule_caches
    return if league_id.blank?

    %w[schedule current_schedule].each { |key| Rails.cache.delete("leagues/#{league_id}/#{key}") }
    numbers = [number, saved_change_to_number&.first].compact.uniq
    numbers.each { |n| Rails.cache.delete("leagues/#{league_id}/game_day_schedule/#{n}") }
  end

  def inherit_stage
    return if number.blank? || league_id.blank?

    target = siblings.where.not(stage: nil).order(:id).pick(:stage)
    self.stage = target if target
  end

  # Je Spieltag gespeichert statt per update_all, damit die Änderung in der
  # Historie steht (#921), mit dem Bearbeiter, der sie ausgelöst hat.
  # syncing_stage verhindert, dass jeder Geschwister-Spieltag die Angleichung
  # erneut anstößt. Ohne Validierung: Ein Geschwister mit Altlasten (etwa einer
  # Halle, die es nicht mehr gibt) soll das Speichern dieses Spieltags nicht
  # verhindern, geändert wird an ihm nur die Phase.
  def sync_stage_to_siblings
    return if number.blank?

    siblings.where('stage IS DISTINCT FROM ?', stage).find_each do |sibling|
      sibling.syncing_stage = true
      sibling.stage = stage
      sibling.save!(validate: false)
    end
  end
end
