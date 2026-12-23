class League < ApplicationRecord
  include UserTrackable
  include LeagueDirectEncounterTable
  include LeagueTablePoints
  include LeagueBanner
  include LeagueLogo
  include LeagueRefereeAssignment
  include LeagueCompetition
  include LeaguePrerounds
  include LeagueContinuation
  include LeagueGfCompetition
  include LeagueAgeClass

  # Änderungen an Wettbewerbsfeldern sind nachvollziehbar (api#891): Sie
  # entscheiden, ob Lizenzen eine Erst-/Zweitlizenz-Rolle tragen.
  has_paper_trail only: %w[name age_group field_size female league_modus league_class_id continuation_type
                           league_ids_preround league_id_preround game_operation_id season_id gf_6_8_league_ids
                           deadline before_deadline female_overage_years age_limit_override
                           age_limit_override_reason]
  include LeagueLicenseSuspensions
  include LeagueFinalStanding

  has_many :game_days
  has_many :qualifications, class_name: 'LeagueQualification',
                            foreign_key: :source_league_id, dependent: :destroy
  belongs_to :game_operation
  # Gruppe in der Navigation (api#1012); reine Darstellung, siehe LeagueGroup.
  belongs_to :league_group, optional: true

  # Bezeichnung innerhalb der Gruppe, z. B. "Staffel Nord/West" (fe#724). Leer
  # gespeichert als nil: Dann leitet das Frontend sie aus dem Namen ab.
  normalizes :group_label, with: ->(label) { label.to_s.squish.presence }
  validates :group_label, length: { maximum: LeagueGroup::NAME_MAX_LENGTH }, allow_nil: true

  # Kanonische Ligaklassen-Codes des Liga-Formulars (Reihenfolge = Rang, siehe
  # CLASS_RANKS). Der Datenbestand kennt seit der Normalisierungs-Migration
  # (#297) nur noch diese Codes bzw. leer (''/NULL).
  CODES = %w[1fbl 2fbl rl vl ll].freeze

  validates :name, presence: true
  validates :season_id, presence: true
  validates :league_class_id, inclusion: { in: CODES }, allow_blank: true
  # Mindestalter in Jahren (siehe minimum_age_met?). Obergrenze mit Luft nach
  # oben; 0 wäre keine Regel, sondern ein leeres Feld, und gehört als NULL
  # gespeichert, damit "keine Untergrenze" nur eine Schreibweise hat.
  validates :minimum_age, numericality: { only_integer: true, greater_than: 0, less_than: 100 },
                          allow_nil: true
  # Overage-Regel für Spielerinnen in Jahren (siehe age_eligible?). Wie beim
  # Mindestalter ist 0 keine Regel, sondern ein leeres Feld.
  validates :female_overage_years, numericality: { only_integer: true, greater_than: 0, less_than: 10 },
                                   allow_nil: true
  validate :female_overage_needs_born_from_deadline
  validate :league_group_in_same_game_operation

  default_scope { order(:season_id, :game_operation_id).order('order_key::int') }
  scope :current_season, -> { where(season_id: Setting.current_season_id) }

  # Lädt alles vor, was League#full_hash pro Liga liest. Für Listen-Endpunkte
  # (GameOperations#index_leagues, similar_leagues in Leagues#show) Pflicht,
  # sonst ~8 Queries pro Liga (Sentry-N+1: game_operation, game_days ×2,
  # qualifications + target_league, Banner-Attachments, state_association).
  # Achtung: pluck und .order umgehen Preloading – game_day_numbers und
  # full_hash prüfen deshalb auf loaded?.
  scope :with_full_hash_includes, lambda {
    includes(:game_days, :league_group,
             { qualifications: :target_league },
             { banner_attachment: :blob },
             { logo_attachment: :blob },
             game_operation: { banner_attachment: :blob,
                               state_association: { banner_attachment: :blob,
                                                    logo_attachment: :blob } })
  }

  # Die kleine Schwester für Listen, die full_hash je Liga aufrufen, ohne
  # Spieltage und Qualifikationen zu brauchen. Entscheidend sind die beiden
  # Ketten hinter resolved_banner und resolved_logo: Ohne sie fragt jede Liga
  # einzeln nach Spielbetrieb, Landesverband und deren Anhängen, und aus einer
  # Ligenliste werden schnell ein paar hundert Abfragen.
  scope :with_resolved_media_includes, lambda {
    includes(:league_group,
             { banner_attachment: :blob },
             { logo_attachment: :blob },
             game_operation: { banner_attachment: :blob,
                               state_association: { banner_attachment: :blob,
                                                    logo_attachment: :blob } })
  }

  # Kanonische Ligaklassen-Codes mit Rang für die Haupt-/Zusatzlizenz-
  # Bestimmung (license_type; kleinerer Rang = höhere Liga). Seit der Normalisierungs-Migration (#297)
  # enthält der Datenbestand (leagues.league_class_id und die Kopien in
  # players.licenses) nur noch diese Codes bzw. leer (''/NULL) für Wettbewerbe
  # ohne Ligaklasse (DM, Pokal, Trophy). Vorwärts sichern das die Inclusion-
  # Validierung unten (Ligen) und das Kopieren von league_class_id bei der
  # Lizenzanlage (players_controller).
  CLASS_RANKS = { '1fbl' => 1, '2fbl' => 2, 'rl' => 3, 'vl' => 4, 'll' => 5 }.freeze
  # Sentinel-Rang für unbekannte/leere Klassen: sortiert ans Ende
  # (= niedrigste Liga). Bewusst ein großer Integer statt Float::INFINITY, damit
  # der Wert JSON-serialisierbar bleibt (er landet via 'sorting' im Response).
  UNKNOWN_CLASS_RANK = 999_999

  def self.class_rank(league_class_id)
    CLASS_RANKS.fetch(league_class_id.to_s.strip, UNKNOWN_CLASS_RANK)
  end

  # Namensmuster + Wert-Mapping zur Normalisierung von league_class_id auf die
  # kanonischen Codes (portiert aus Migration #297). Nötig, weil Altbestände /
  # Legacy-Importe un-normalisierte Werte (z. B. "10") tragen können, die per
  # update_columns/Raw-SQL an der Inclusion-Validierung vorbei geschrieben
  # wurden. Ohne Normalisierung bricht z. B. das Liga-Kopieren mit
  # "League class is not included in the list" ab (#114).
  CLASS_NAME_PATTERNS = [
    [/(?<![a-zäöü])deutsche meisterschaft/i, ''],
    [/1\.\s*(floorball[\s-]*)?(bundesliga|fbl)/i, '1fbl'],
    [/2\.\s*(floorball[\s-]*)?(bundesliga|fbl)/i, '2fbl'],
    [/regionalliga/i, 'rl'],
    [/verbandsliga/i, 'vl'],
    [/landesliga/i, 'll']
  ].freeze

  CLASS_VALUE_MAP = {
    '1' => '1fbl', '10' => '1fbl',
    '20' => '2fbl',
    '30' => 'rl', '240' => 'rl', '250' => 'rl', '270' => 'rl', '280' => 'rl',
    '290' => 'rl', '300' => 'rl', '310' => 'rl', '320' => 'rl', '340' => 'rl',
    '40' => 'vl', '330' => 'vl',
    '50' => 'll'
  }.freeze

  # Bildet einen beliebigen league_class_id-Wert auf einen der CODES oder ''
  # ab. Bereits kanonische Werte und Leerwerte bleiben unverändert; sonst
  # gewinnt das Namensmuster (z. B. "1. FBL Damen" => 1fbl) vor dem
  # Wert-Mapping, unbekannte Werte werden zu '' (keine Ligaklasse).
  def self.normalize_class_id(value, name = nil)
    v = value.to_s.strip
    return v if v.blank? || CODES.include?(v)

    CLASS_NAME_PATTERNS.each { |pattern, code| return code if name.to_s.match?(pattern) }
    CLASS_VALUE_MAP.fetch(v, '')
  end

  # Großfeld-Erwachsenenbereich: nur hier gibt es die Erst-/Zweitlizenz-
  # Zuordnung. Jugendligen tragen ein age_group wie "U17 Junioren" –
  # Erwachsenen-Ligen haben age_group leer oder z. B. "Herren"/"Damen"/"Ü30".
  def gf_adult?
    field_size == 'GF' && !age_group.to_s.match?(/\AU\d/)
  end

  # Mannschaft samt Verein und beiden Logo-Anhängen. schedule_item liest pro
  # Spiel logo_url_fallback und logo_small_url_fallback beider Mannschaften;
  # beide fragen `logo.attached?` und fallen bei fehlendem Team-Logo auf das
  # Vereinslogo zurück. Ohne die Attachment-Preloads holt ActiveStorage jeden
  # Anhang einzeln nach – gemessen im Juli 2026 der häufigste N+1 überhaupt,
  # rund 71.000 Ereignisse auf #schedule und #current_schedule.
  #
  # Auch für die Tabelle, die dieselben beiden Methoden je Team liest
  # (evaluate_table_results/empty_table_item).
  TEAM_WITH_LOGO_PRELOAD = [
    { logo_attachment: :blob },
    { club: { logo_attachment: :blob } }
  ].freeze

  def games(game_day_number = nil)
    gd = game_day_number.present? ? game_days.where(number: game_day_number) : game_days
    # :club zusätzlich, weil schedule_item game_day.hosting_club (= club.name)
    # liest – sonst eine Club-Query pro Spieltag.
    gd.includes(:arena, :club,
                games: [{ home_team: TEAM_WITH_LOGO_PRELOAD },
                        { guest_team: TEAM_WITH_LOGO_PRELOAD }])
      .map(&:games).flatten.sort_by { |i| i.game_number.to_i }
  end

  def teams
    Team.where(league_id: id).or(Team.where('? = ANY (cup_leagues)', id))
  end

  def similar_leagues
    League.where(season_id:, league_system_id:,
                 league_class_id:).where.not(id:)
  end

  def forfait_goals
    return 5 if legacy_league && [1, 4, 102].include?(league_category_id.to_i) # GF, Pokal GF, GF DM
    return 8 if legacy_league

    return 5 if field_size == 'GF'

    8
  end

  # Spielt diese Liga über drei Drittel (Großfeld) statt über zwei Hälften?
  # Gemeinsame Quelle von period_titles und period_count_normal_game, damit die
  # beiden nicht auseinanderlaufen.
  #
  # Altligen entscheiden über `league_category_id`, weil der Legacy-Import
  # `periods` nie schreibt. Neue Ligen pflegen `periods`, dort bleibt
  # `league_category_id` leer; fehlt `periods`, gilt Hälften.
  #
  # Ausnahme sind kopierte Altligen (Leagues#admin_copy): die tragen
  # legacy_league=false, bringen die alte Kategorie aber mit und haben oft kein
  # `periods`. Sie zählen deshalb Hälften, so wie es das Formular über
  # period_titles ohnehin schon anbietet.
  def thirds?
    return [1, 4, 102].include?(league_category_id.to_i) if legacy_league # GF, Pokal GF, GF DM

    periods == 3
  end

  def period_count_normal_game
    thirds? ? 3 : 2
  end

  def period_overtime
    period_count_normal_game + 1
  end

  def period_penalty_shots
    period_overtime + 1
  end

  # Die Abschnitte eines Spiels in Reihenfolge. Spielabschnitte tragen ganze
  # Nummern, Pausen die halbe Nummer nach dem Abschnitt davor (Pause nach
  # Abschnitt 2 also 2.5). Nur so passt die Nummerierung zur Reihenfolge in der
  # Liste, aus der das Formular den nächsten Abschnitt bestimmt.
  def period_titles
    if thirds?
      [
        { period: 1, short_title: '1', title: '1. Drittel', status_id: 'period1', can_end_game: false, optional: false,
          running: true },
        { period: 1.5, short_title: 'P1', title: '1. Drittelpause', status_id: 'pause1', can_end_game: false,
          optional: false, running: false },
        { period: 2, short_title: '2', title: '2. Drittel', status_id: 'period2', can_end_game: false, optional: false,
          running: true },
        { period: 2.5, short_title: 'P2', title: '2. Drittelpause', status_id: 'pause2', can_end_game: false,
          optional: false, running: false },
        { period: 3, short_title: '3', title: '3. Drittel', status_id: 'period3', can_end_game: true, optional: false,
          running: true },
        { period: 3.5, short_title: 'PV', title: 'Pause vor Verlängerung', status_id: 'pause_et', can_end_game: false,
          optional: true, running: false },
        { period: 4, short_title: 'V', title: 'Verlängerung', status_id: 'extratime', can_end_game: true,
          optional: true, running: true },
        { period: 4.5, short_title: 'PP', title: 'Pause vor Penalty-Schießen', status_id: 'pause_ps',
          can_end_game: false, optional: true, running: false },
        { period: 5, short_title: 'P', title: 'Penalty-Schießen', status_id: 'penalty_shots', can_end_game: true,
          optional: true, running: true }
      ]
    else
      [
        { period: 1, short_title: '1', title: '1. Hälfte', status_id: 'period1', can_end_game: false, optional: false,
          running: true },
        { period: 1.5, short_title: 'HZ', title: 'Halbzeitpause', status_id: 'pause1', can_end_game: false,
          optional: false, running: false },
        { period: 2, short_title: '2', title: '2. Hälfte', status_id: 'period2', can_end_game: true, optional: false,
          running: true },
        { period: 2.5, short_title: 'PV', title: 'Pause vor Verlängerung', status_id: 'pause_et', can_end_game: false,
          optional: true, running: false },
        { period: 3, short_title: 'V', title: 'Verlängerung', status_id: 'extratime', can_end_game: true,
          optional: true, running: true },
        { period: 3.5, short_title: 'PP', title: 'Pause vor Penalty-Schießen', status_id: 'pause_ps',
          can_end_game: false, optional: true, running: false },
        { period: 4, short_title: 'P', title: 'Penalty-Schießen', status_id: 'penalty_shots', can_end_game: true,
          optional: true, running: true }
      ]
    end
  end

  def period_title_by_id(status_id)
    period_titles.select { |pt| pt[:status_id] == status_id }.first
  end

  # Perioden-basierter Fallback für die angenommene Spieldauer, wenn weder an der
  # Liga noch global etwas gepflegt ist (entspricht dem bisherigen iCal-Verhalten:
  # Großfeld 2 h, sonst 1 h).
  FALLBACK_GAME_DURATION_MINUTES = 60
  LARGE_FIELD_GAME_DURATION_MINUTES = 120

  # Angenommene Spieldauer (inkl. Puffer) in Minuten für die Hallenbelegungs-/
  # Konfliktprüfung. Reihenfolge: Liga-Override → globaler Default → Fallback.
  def effective_game_duration_minutes
    return game_duration_minutes if game_duration_minutes.present?

    global_default = Setting.default_game_duration_minutes
    return global_default if global_default.present?

    periods.to_i > 2 ? LARGE_FIELD_GAME_DURATION_MINUTES : FALLBACK_GAME_DURATION_MINUTES
  end

  # Erfüllt das Geburtsdatum die Altersvoraussetzung (Stichtag) der Liga?
  # before_deadline: true = "geboren bis" (<= Stichtag), false = "geboren ab" (>= Stichtag).
  # Ohne Stichtag oder bei fehlendem/unlesbarem Geburtsdatum keine Sperre.
  #
  # Mit female_overage_years dürfen Spielerinnen um so viele Jahre älter sein,
  # als der Stichtag "geboren ab" sonst erlaubt (Overage-Regel, z. B. Bayern:
  # Mädchen spielen ein Jahr über ihrer Altersklasse). Eine Höchstzahl je
  # Mannschaft prüft die API bewusst nicht: Reine Mädchenteams dürfen ganz aus
  # Overage-Spielerinnen bestehen, gemischte nur aus wenigen, und das
  # unterscheidet kein Feld. Die Lizenzlisten markieren die Fälle stattdessen
  # (female_overage?), gezählt wird vom Verband.
  def age_eligible?(birthdate, gender = nil)
    dob = parsed_birthdate(birthdate)
    return true if deadline.blank? || dob.nil?
    return dob <= deadline if before_deadline

    dob >= deadline || female_overage?(dob, gender)
  end

  # Ist die Person nur über die Overage-Regel spielberechtigt, also zu alt für
  # den Stichtag, aber innerhalb der Toleranz für Spielerinnen?
  def female_overage?(birthdate, gender)
    dob = parsed_birthdate(birthdate)
    return false if dob.nil? || female_overage_deadline.nil? || before_deadline
    return false unless female_gender?(gender)

    dob < deadline && dob >= female_overage_deadline
  end

  # Die Altersvoraussetzung für die Ablehnungsmeldung eines Lizenzantrags. Mit
  # Overage-Regel gehört die Grenze für Spielerinnen dazu, sonst sucht der
  # Verein den Fehler beim Stichtag, der für sie nicht gilt.
  def age_requirement_text
    text = "#{before_deadline ? 'geboren bis' : 'geboren ab'} #{deadline.strftime('%d.%m.%Y')}"
    return text unless female_overage_deadline && !before_deadline

    "#{text}, Spielerinnen: geboren ab #{female_overage_deadline.strftime('%d.%m.%Y')}"
  end

  # Frühestes Geburtsdatum, das die Overage-Regel noch zulässt.
  def female_overage_deadline
    return nil if deadline.blank? || female_overage_years.blank?

    deadline.advance(years: -female_overage_years.to_i)
  end

  # Erfüllt das Geburtsdatum das Mindestalter der Liga?
  #
  # Zweite Altersregel neben dem Stichtag, und bewusst unabhängig von ihm: Der
  # Stichtag ist ein festes Datum und beantwortet damit die Frage "alt genug am
  # Stichtag", nicht "alt genug heute". Wer im Saisonverlauf 15 wird, bleibt
  # unter einem Stichtag die ganze Saison gesperrt -- auch Monate nach dem
  # Geburtstag. Das Mindestalter dagegen wird tagesgenau am Tag der
  # Lizenzbeantragung gerechnet und greift ab dem Geburtstag; es altert nicht
  # und muss deshalb zum Saisonwechsel nicht nachgezogen werden (anders als der
  # Stichtag, den League-Kopie um ein Jahr verschiebt).
  #
  # Beide Regeln gelten nebeneinander und müssen beide erfüllt sein: Eine
  # Jugendliga kann so ihre Obergrenze ("geboren ab") behalten und zusätzlich
  # ein Mindestalter tragen. Wer den Stichtag durch das Mindestalter ersetzen
  # will, muss ihn also leeren.
  #
  # Ohne Mindestalter oder bei fehlendem/unlesbarem Geburtsdatum keine Sperre --
  # dieselbe Linie wie beim Stichtag: Ein unbekanntes Geburtsdatum ist ein
  # Datenproblem und darf den Lizenzantrag nicht blockieren.
  #
  # Der Stichtag ist der deutsche Kalendertag, nicht der des Servers: Die
  # Anwendung laeuft in UTC (config.time_zone ist nicht gesetzt, der Host steht
  # auf Etc/UTC), und zwischen 00:00 und 02:00 deutscher Zeit stuende
  # Date.current noch auf dem Vortag. Ein Antrag in der Nacht des Geburtstags
  # waere damit an genau diesem Tag abgewiesen worden. Gleiche Ableitung wie in
  # Team#info_editable_during_season? (Time.find_zone('Europe/Berlin').today).
  #
  # Zum 29.02.: Wer an einem Schalttag geboren ist, erreicht das Alter hier erst
  # am 01.03. eines Nicht-Schaltjahres (2026-02-28 minus 15 Jahre ergibt
  # 2011-02-28, und der 29.02. liegt danach). DocumentType#age_at rechnet an
  # dieser einen Stelle andersherum und haelt dieselbe Person am 28.02. bereits
  # fuer alt genug. Bewusst nicht mit angeglichen: Das waere eine
  # Verhaltensaenderung an den Pflichtdokumenten und gehoert nicht in diesen PR.
  def minimum_age_met?(birthdate, reference_date = Time.find_zone('Europe/Berlin').today)
    dob = parsed_birthdate(birthdate)
    return true if minimum_age.blank? || dob.nil?

    dob <= reference_date.to_date.advance(years: -minimum_age.to_i)
  end

  # „Lizenzen kostenfrei“ (#1005) ist eine Abrechnungsfrage des Verbandes. Das
  # Feld sehen und setzen nur bundesweite Admins, damit es keine Anfragen
  # „könnt ihr unsere Liga kostenfrei stellen“ nach sich zieht; die Vereine
  # sehen in der Abrechnung, was kostenfrei war. Deshalb fehlt es in full_hash
  # (öffentlich) und in der JSON-Ausgabe des Datensatzes (`render json:
  # league` nach dem Speichern und Kopieren); nur admin_user_leagues reicht es
  # an diese Admins durch.
  ADMIN_ONLY_ATTRIBUTES = %w[license_fee_exempt].freeze

  def self.license_fee_exempt_editor?(user)
    user.present? && Array(user.permission_hash[:admin]).include?(0)
  end

  # Wer die Liga-Kennung (division_key, api#891) pflegen darf: Admin und die
  # SBK des Spielbetriebs der Liga (FD wie LV), eine globale SBK für alle.
  # Ohne Spielbetrieb (Recht für die Maske): jede SBK.
  def self.division_key_editor?(user, game_operation_id = nil)
    return false if user.blank?

    ph = user.permission_hash
    return true if ph[:admin].present?

    sbk = Array(ph[:sbk]).flatten.map(&:to_i)
    return false if sbk.empty?
    return true if sbk.include?(0) || game_operation_id.nil?

    sbk.include?(game_operation_id.to_i)
  end

  # Mannschaften kostenfreier Ligen der Saison mit dem Namen der Liga, für die
  # Gebührenrechnung. Nur direkt zugeordnete (league_id): Eine
  # Vereinsmannschaft, die über cup_leagues bei einem kostenfreien Turnier
  # mitspielt, bleibt mit ihrer Lizenz kostenpflichtig.
  def self.license_fee_exempt_team_leagues(season_id)
    Team.joins(:league)
        .where(leagues: { season_id: season_id.to_s, license_fee_exempt: true })
        .pluck('teams.id', 'leagues.name')
        .to_h
  end

  def serializable_hash(options = nil)
    options = (options || {}).dup
    options[:except] = Array(options[:except]).map(&:to_s) + ADMIN_ONLY_ATTRIBUTES
    super(options)
  end

  def full_hash(include_similar_leagues = false)
    result = {
      id:,
      game_operation_id:,
      game_operation_name: game_operation.name,
      game_operation_short_name: game_operation.short_name,
      game_operation_slug: game_operation.slug,
      league_category_id:,
      league_class_id:,
      # Eingefrorene Anzeige-Namen (beim Anlegen aus Setting übernommen), damit
      # eine spätere Umbenennung in Setting alte Ligen nicht rückwirkend ändert.
      league_class_name:,
      league_category_name:,
      league_system_id:,
      league_type:, # legacy!
      name:,
      female:,
      age_group:,
      enable_scorer:,
      short_name:,
      season_id:,
      order_key:,
      game_day_numbers:,
      game_day_titles:,

      deadline:,
      before_deadline:,
      minimum_age:,
      female_overage_years:,
      # Altersklasse (#1064): berechnete Grenzen, Ausnahme, Abweichung.
      **age_class_hash,
      parental_consent_required:,
      referee_feedback_enabled:,
      # Name der YouTube-Playlist der Übertragungen dieser Liga. Kein Geheimnis --
      # die Playlists des Verbandskanals sind öffentlich; der Streamschlüssel, der
      # es ist, hängt dagegen an der Mannschaft und steht in keinem Hash.
      stream_playlist:,

      legacy_league:,
      field_size:,
      # Feldgroesse samt Erbe der Hauptrunde (LeagueCompetition): Zwischen- und
      # Endrunden bleiben oft ohne eigene `field_size`. Das Frontend zeichnet
      # damit das Spielfeld im Tabletmodus und im Schussbild (fe#592). Kostet nur
      # bei leerer `field_size` mit Hauptrunde eine Abfrage.
      effective_field_size:,
      league_modus:,
      competition_group:,
      has_preround:,

      league_id_direct_encounters:,
      league_id_preround:,
      league_ids_preround: preround_league_ids,
      preround_point_modus:,
      preround_transfer_scope:,
      # Art der Fortführung (api#1065); nil = keine Fortführung.
      continuation_type:,
      # Liga-Kennung (api#891): Staffeln derselben Liga; leer = eigene Liga.
      division_key:,
      # Relegation / Meisterschaft nach § 6.8 (api#891 Abschnitt 9): die
      # betroffenen Ligen; leer = keine Einschränkung.
      gf_6_8_league_ids: Array(gf_6_8_league_ids),
      # league_id_preseason: league_id_preseason,
      # preround_scorer_modus: preround_scorer_modus,
      table_modus:,
      direct_comparison:,
      periods:,
      period_length:,
      overtime_length:,
      game_duration_minutes:,
      final_standing_tiebreak:,
      required_documents: required_documents || [],
      # Gruppe in der Navigation (api#1012, fe#724); nil = ungruppiert.
      league_group_id:,
      league_group_name: league_group&.name,
      group_label:,
      qualifications: sorted_qualifications.map do |q|
        {
          id: q.id,
          rank_from: q.rank_from,
          rank_to: q.rank_to,
          qualification_type: q.qualification_type,
          label: q.label,
          target_league_id: q.target_league_id,
          target_league_name: q.target_league&.name
        }
      end
    }
    result.merge!(resolved_banner)
    result.merge!(resolved_logo)
    result[:similar_leagues] = similar_leagues.with_full_hash_includes.map(&:full_hash) if include_similar_leagues

    result
  end

  # rank_from ist NOT NULL; vorgeladene Qualifikationen in Ruby sortieren,
  # statt mit .order das Preloading zu umgehen (eine Extra-Query pro Liga).
  def sorted_qualifications
    qualifications.loaded? ? qualifications.sort_by(&:rank_from) : qualifications.order(:rank_from)
  end

  def hash_with_teams
    hash = full_hash

    hash[:teams] = teams.map(&:full_hash)

    hash
  end

  def league_category
    'league_category'
  end

  def league_class
    'league_class'
  end

  def league_system
    'league_system'
  end

  def league_type
    if legacy_league
      return 'league' if [1, 2, 5].include? league_category_id.to_i
      return 'cup' if [3, 4].include? league_category_id.to_i
      return 'champ' if league_category_id.to_i >= 100
    else
      league_modus
    end
  end

  # loaded?-Check: pluck würde vorgeladene game_days ignorieren und pro Liga
  # neu queryen (full_hash ruft das via game_day_numbers UND game_day_titles
  # doppelt auf).
  def game_day_numbers
    numbers = game_days.loaded? ? game_days.map(&:number) : game_days.pluck(:number)
    numbers.uniq.sort
  end

  # Landesverband, dessen Einstellungen für diese Liga gelten: der LV des
  # Spielbetriebs, dem die Liga gehört. Nicht der LV eines beteiligten Vereins.
  # Die Zuständigkeit folgt der Liga, nicht der Vereinszugehörigkeit.
  def state_association
    game_operation&.state_association
  end

  # Darf in dieser Liga eine Expresslizenz beantragt werden? Erlaubnis und
  # Zeitfenster gehören zusammen und stammen beide aus der Liga: der Schalter vom
  # LV ihres Spielbetriebs, das Fenster von ihrem ersten Spieltag. Vorher kam der
  # Schalter vom LV des Vereins, sodass bei einer Mannschaft in mehreren Ligen die
  # Erlaubnis des einen Verbands mit dem Fenster einer fremden Liga kombinierbar war.
  #
  # Dritte Bedingung: Es muss eine SBK-Adresse erreichbar sein. Die Expresslizenz
  # ist im Kern eine sofortige Benachrichtigung der zuständigen SBK und kostet den
  # Verein nach Gebührenordnung extra. Ohne Adresse bricht
  # PlayerMailer#express_license_requested still ab (`return if sbk_email.blank?`),
  # die Lizenz wurde aber trotzdem als Express-Antrag gespeichert: Der Verein
  # bezahlte die Eilbearbeitung, und niemand erfuhr von dem Antrag. Lieber gar
  # nicht anbieten als eine Leistung verkaufen, die nachweislich nicht erbracht
  # werden kann.
  #
  # effective_sbk_email, nicht sbk_email: Ein untergeordneter Landesverband erbt
  # das Postfach seines Verbunds, hat also selbst keines gepflegt und ist trotzdem
  # erreichbar.
  def express_license_possible?(today: Date.current)
    state_association&.effective_express_license_enabled.present? &&
      state_association&.effective_sbk_email.present? &&
      express_license_window_open?(today:)
  end

  # Erster Spieltag dieser Liga; Referenzpunkt für das Expresslizenz-Fenster.
  #
  # game_days.date ist eine Textspalte: `to_date` wirft bei einem unplausiblen
  # Eintrag Date::Error, und `try` fängt das nicht ab (es schützt nur vor nil).
  # Ein einzelnes krummes Datum hätte damit die Expresslizenz-Prüfung zum
  # Serverfehler gemacht. Gleiche Behandlung wie in current_schedule: solche
  # Einträge zählen einfach nicht mit.
  def first_game_day_date
    game_days.pluck(:date).filter_map do |d|
      d.try(:to_date)
    rescue Date::Error
      nil
    end.min
  end

  # Vorgabe 3 Tage, gepflegt in den Fristen (api#1062).
  def express_license_window_open?(today: Date.current, days: Setting.deadline('express_window_days'))
    d = first_game_day_date
    return false unless d

    (d - today).to_i <= days
  end

  def schedule
    schedule_items(games, complete: true)
  end

  def game_day_schedule(game_day_number)
    schedule_items(games(game_day_number))
  end

  # Spielplan-Zeilen samt Serienangaben (#1010). `complete` sagt zu, dass alle
  # Spiele der Liga dabei sind; sonst lädt GameSeries die übrigen Spiele der
  # Serien nach, die auf anderen Spieltagen liegen können.
  def schedule_items(list, complete: false)
    series = GameSeries.attributes_by_game_id(list, complete:)
    list.map { |game| game.schedule_item.merge(series.fetch(game.id, {})) }
        .sort_by { |game| schedule_sort_key(game) }
  end

  def current_schedule
    today = Time.zone.today
    game_day_distance = {}
    game_day_numbers.each do |gdn|
      dates = game_days.where(number: gdn).pluck(:date).filter_map do |d|
        d.try(:to_date)
      rescue Date::Error
        nil
      end
      next if dates.empty?

      date_diffs = dates.map { |d| (d - today).to_i.abs }
      game_day_distance[date_diffs.sum(0.0) / date_diffs.size] = gdn
    end

    game_day_number = begin
      game_day_distance[game_day_distance.keys.min]
    rescue StandardError
      game_days.pluck(:number).max
    end
    # Explizit dieselbe Ordnung wie schedule/game_day_schedule, statt die von
    # League#games (nach Spielnummer) zu übernehmen: Diese Antwort und die des
    # Weiter-Zurück-Endpunkts stehen nebeneinander in derselben Ansicht.
    schedule_items(games(game_day_number))
  end

  def meta_item
    attributes.select { |key, _value| %w[name short_name order_key].include?(key) }
  end

  def scorer
    results = evaluate_scorer
    last_entry = nil
    sorted_results = results.values.sort_by do |player_result|
      [-(player_result[:goals] + player_result[:assists]), -player_result[:goals], -player_result[:games]]
    end
    sorted_results.reject! do |player_result|
      (player_result.slice(:goals, :assists, :penalty_2, :penalty_2and2, :penalty_5, :penalty_10, :penalty_ms_tech, :penalty_ms_full, :penalty_ms1, :penalty_ms2, :penalty_ms3).values.sum - player_result[:games] - player_result[:player_id]).zero? # no goals or penalties.
    end

    player_ids = sorted_results.map { |sr| sr[:player_id] }
    # Namen stammen aus dem Spielbericht-Snapshot (players-JSONB) und sind damit
    # self-contained für Altsaisons. Fehlt der Spieler-Datensatz, bleibt der
    # Scorer trotzdem erhalten (kein stiller Wegfall). Nur wenn der Snapshot
    # keinen Namen trägt (sehr alte Importe), greift der Name aus dem
    # Player-Datensatz als Fallback.
    #
    # Spielerfotos liefert die Scorerliste bewusst nicht: Der Endpunkt ist per
    # X-Api-Key erreichbar, ein Porträt gehört nicht auf die offene Fläche.
    player_lookup = Player.where(id: player_ids).index_by(&:id)
    hidden = PublicPlayerNames.hidden_ids

    next_position_diff = 1
    sorted_results.each_with_index do |player_result, index|
      player = player_lookup[player_result[:player_id]]
      player_result[:first_name] = player_result[:first_name].presence || player&.first_name
      player_result[:last_name] = player_result[:last_name].presence || player&.last_name
      # Nach dem Rueckfall auf den Spielerdatensatz, nicht davor: Der maskierte
      # Vorname ist leer, `presence` wuerde sonst genau daran den echten Vornamen
      # aus dem Profil nachziehen.
      player_result[:first_name], player_result[:last_name] =
        PublicPlayerNames.mask_names(player_result[:player_id], player_result[:first_name],
                                     player_result[:last_name], hidden)
      player_result[:sort] = index
      if last_entry.nil?
        player_result[:position] = 1
      elsif (player_result[:goals] == last_entry[:goals]) &&
            (player_result[:assists] == last_entry[:assists])
        player_result[:position] = last_entry[:position]
        next_position_diff += 1
      else
        player_result[:position] = last_entry[:position] + next_position_diff
        next_position_diff = 1
      end

      last_entry = player_result
    end

    sorted_results.compact
  end

  # `visited` sind die Ligen, deren Tabelle gerade schon berechnet wird. Es
  # schützt die Vorrundenkette (LeaguePrerounds) vor Ringen.
  def table(visited: [id])
    g = games
    results = evaluate_table_results(g)

    apply_direct_encounter_games!(results) if league_id_direct_encounters.present?
    apply_preround_points!(results, visited)

    sorted_results = if direct_comparison
                       sort_by_direct_comparison(results.values, g)
                     else
                       results.values.sort_by do |r|
                         [-r[:points], -r[:goals_diff], -r[:goals_scored]]
                       end
                     end

    last_entry = nil
    next_position_diff = 1
    sorted_results.each_with_index do |team_result, index|
      team_result[:sort] = index
      if last_entry.nil?
        team_result[:position] = 1
      elsif (team_result[:points] == last_entry[:points]) &&
            (team_result[:goals_diff] == last_entry[:goals_diff]) &&
            (team_result[:goals_scored] == last_entry[:goals_scored])
        team_result[:position] = last_entry[:position]
        next_position_diff += 1
      else
        team_result[:position] = last_entry[:position] + next_position_diff
        next_position_diff = 1
      end

      last_entry = team_result
    end

    annotate_with_qualifications!(sorted_results)

    sorted_results
  end

  def grouped_table
    all_games = games
    groups = all_games.map(&:group_identifier).uniq.reject(&:nil?).sort
    grouped = {}

    groups.each do |group|
      grouped[group] = group_template(group)

      group_games = all_games.select { |game| game.group_identifier == group }
      results = evaluate_table_results(group_games, include_teams_without_games: false)

      sorted_results = if direct_comparison
                         sort_by_direct_comparison(results.values, group_games)
                       else
                         results.values.sort_by do |r|
                           [-r[:points], -r[:goals_diff], -r[:goals_scored]]
                         end
                       end

      last_entry = nil
      next_position_diff = 1
      sorted_results.each_with_index do |team_result, index|
        team_result[:sort] = index
        if last_entry.nil?
          team_result[:position] = 1
        elsif (team_result[:points] == last_entry[:points]) &&
              (team_result[:goals_diff] == last_entry[:goals_diff]) &&
              (team_result[:goals_scored] == last_entry[:goals_scored])
          team_result[:position] = last_entry[:position]
          next_position_diff += 1
        else
          team_result[:position] = last_entry[:position] + next_position_diff
          next_position_diff = 1
        end

        last_entry = team_result
      end

      annotate_with_qualifications!(sorted_results)
      grouped[group][:table] = sorted_results
    end

    grouped
  end

  def evaluate_scorer
    game_scores = games.map do |game|
      next unless game.ended? && !game.result.nil?

      game.evaluate_scorer
    end.compact

    result = {}

    game_scores.each do |game_score|
      game_score.each do |player_id, score|
        if result.include?(player_id)
          # sum the items
          result[player_id].each do |key, _|
            next if %i[player_id team_id team_name first_name last_name].include?(key)

            result[player_id][key] += score[key]
          end
        else
          # otherwise just set the score
          result[player_id] = score
        end
      end
    end

    result
  end

  def empty_table_item(team)
    # Punktekorrekturen liegen an der Liga (self-contained pro Saison). Solange
    # eine Liga noch nicht backfilled ist, greift der Fallback auf die globale
    # Setting.point_corrections, damit bestehende Korrekturen weiter wirken.
    league_point_corrections = point_corrections.presence || Setting.point_corrections(id)
    team_point_corrections = league_point_corrections.present? ? league_point_corrections[team.id.to_s] : nil

    {
      games: 0,
      won: 0,
      draw: 0,
      lost: 0,
      won_ot: 0,
      lost_ot: 0,
      goals_scored: 0,
      goals_received: 0,
      goals_diff: 0,
      points: team_point_corrections.present? ? team_point_corrections['points'] : 0,
      team_name: team.name,
      team_id: team.id,
      team_logo: team.logo_url_fallback,
      team_logo_small: team.logo_small_url_fallback,
      point_corrections: team_point_corrections
    }
  end

  def annotate_with_qualifications!(results)
    quals = qualifications.order(:rank_from).to_a
    return if quals.empty?

    results.each do |entry|
      qual = quals.find { |q| entry[:position].between?(q.rank_from, q.rank_to) }
      entry[:qualification_type] = qual&.qualification_type
      entry[:qualification_label] = qual&.label
    end
  end

  def evaluate_table_results(g = games, include_teams_without_games: true)
    results = {}

    # Pre-populate all league teams so teams with no games still appear.
    # Nicht für Gruppentabellen: dort ergibt sich die Zugehörigkeit allein aus
    # den Spielen der Gruppe, sonst landen alle Liga-Teams in jeder Gruppe.
    #
    # Mit Logo-Preload, weil empty_table_item je Zeile logo_url_fallback und
    # logo_small_url_fallback liest – dieselbe Stelle wie im Spielplan, nur auf
    # der Tabellenseite (siehe TEAM_WITH_LOGO_PRELOAD).
    if include_teams_without_games
      teams.includes(TEAM_WITH_LOGO_PRELOAD).each { |team| results[team.id] = empty_table_item(team) }
    end

    g.each do |game|
      [game.home_team, game.guest_team].each do |team|
        next unless team

        results[team.id] ||= empty_table_item(team)
      end

      next unless game.ended? && !game.result.nil?

      [game.home_team, game.guest_team].each do |team|
        results[team.id][:games] += 1
      end

      results[game.home_team.id][:goals_scored] += game.result[:home_goals]
      results[game.home_team.id][:goals_received] += game.result[:guest_goals]
      results[game.guest_team.id][:goals_scored] += game.result[:guest_goals]
      results[game.guest_team.id][:goals_received] += game.result[:home_goals]

      # Die beidseitige kampflose Wertung gibt keiner Mannschaft Punkte. Das
      # entscheidet die Wertungsart, nicht die Torzahl -- deshalb der Punktestand
      # vor der Auswertung und die Ruecknahme danach, statt eines Riegels je
      # Zweig: Bis hierher genuegte einer am Unentschieden, weil die Vorgabe
      # immer -8:-8 ergab und die Wertung damit gar nicht anders enden konnte.
      # Mit einem festgesetzten Ergebnis kann sie ungleich ausgehen und faende
      # sonst den Weg in den Sieg-Zweig, samt voller Punktzahl fuer die
      # Mannschaft mit den mehr Toren.
      punkte_vorher = [results[game.home_team.id][:points], results[game.guest_team.id][:points]]

      # won_points won_overtime_points lost_overtime_points draw_points
      if game.result[:home_goals] == game.result[:guest_goals]
        # draw
        results[game.home_team.id][:draw] += 1
        results[game.guest_team.id][:draw] += 1
        results[game.home_team.id][:points] += draw_points
        results[game.guest_team.id][:points] += draw_points
      elsif game.result[:home_goals] > game.result[:guest_goals]
        # home won
        if game.overtime
          # home won overtime
          results[game.home_team.id][:won_ot] += 1
          results[game.guest_team.id][:lost_ot] += 1
          results[game.home_team.id][:points] += won_overtime_points
          results[game.guest_team.id][:points] += lost_overtime_points
        else
          # home won regular time
          results[game.home_team.id][:won] += 1
          results[game.guest_team.id][:lost] += 1
          results[game.home_team.id][:points] += won_points
        end
      elsif game.result[:home_goals] < game.result[:guest_goals]
        # guest won
        if game.overtime
          # guest won overtime
          results[game.guest_team.id][:won_ot] += 1
          results[game.home_team.id][:lost_ot] += 1
          results[game.guest_team.id][:points] += won_overtime_points
          results[game.home_team.id][:points] += lost_overtime_points
        else
          # guest won regular time
          results[game.guest_team.id][:won] += 1
          results[game.home_team.id][:lost] += 1
          results[game.guest_team.id][:points] += won_points
        end
      end

      # Zurueck auf den Stand vor der Auswertung -- Tore, Siege und Niederlagen
      # bleiben stehen, nur die Punkte nicht.
      results[game.home_team.id][:points], results[game.guest_team.id][:points] = punkte_vorher if game.forfait == 3
    end

    results.each_key do |team_id|
      # calculate goal difference
      results[team_id][:goals_diff] = results[team_id][:goals_scored] - results[team_id][:goals_received]
    end

    # point corrections
    results
  end

  def teams
    Team.where(league_id: id).or(Team.where("#{id} = ANY (cup_leagues)")).order(:name)
  end

  # returns:
  # {
  #   id: Int,
  #   leagueName: String,
  #   leagueShortName: String,
  #   matchDays: [
  #     {
  #       games: [ Int ] // Liste von Spiel ids
  #     }
  #   ]
  # }
  def ticker_hash
    {
      id:,
      leagueName: name,
      leagueShortName: short_name,
      sortKey: order_key,
      gameDays: game_days_for_ticker
    }
  end

  def game_days_for_ticker
    gameday_whitelist = Setting.game_day_for_league id, season_id

    temp = {}
    stages = {}
    game_days.where(number: gameday_whitelist).includes(:games).each do |gd|
      temp[gd.number] ||= []
      temp[gd.number] << gd.game_ids
      temp[gd.number].flatten!
      stages[gd.number] ||= gd.stage
    end

    temp.map do |k, v|
      {
        gameDayNumber: k,
        title: game_day_title(k.to_s, stage: stages[k].to_s),
        games: v
      }
    end.sort { |a, b| a[:gameDayNumber] <=> b[:gameDayNumber] }
  end

  def game_day_titles
    stages = game_day_stages
    game_day_numbers.map do |game_day_number|
      game_day_title_hash(game_day_number, stage: stages[game_day_number.to_i].to_s)
    end
  end

  def game_day_title_hash(game_day_number, stage: nil)
    { game_day_number:, title: game_day_title(game_day_number, stage:) }
  end

  # Beschriftung eines Spieltags (Reiter, Spielseite, Kalender, Ticker):
  #   1. die Phase der Spieltagsnummer (#1007), etwa „Viertelfinale“,
  #   2. sonst bei einem Pokal die alte feste Zuordnung (game_day_title_cup),
  #   3. sonst „N. Spieltag“.
  #
  # `stage`: die Phase, wenn der Aufrufer sie schon kennt (auch '' für „keine“).
  # nil heißt „nicht bekannt“ und kostet eine Abfrage.
  def game_day_title(game_day_number, stage: nil)
    stage = game_day_stages[game_day_number.to_i] if stage.nil?
    title = GameDay.stage_title(stage, game_day_number) if stage.present?
    return title if title.present?
    return game_day_title_cup(game_day_number.to_s) if cup_game_day_titles?

    "#{game_day_number}. Spieltag"
  end

  # Phase je Spieltagsnummer: { 3 => 'quarterfinal' }. Die Phase ist über
  # alle Spieltage einer Nummer gleich (GameDay#sync_stage_to_siblings); bei
  # Altbeständen mit Abweichung gilt die des ältesten Spieltags.
  def game_day_stages
    pairs = if game_days.loaded?
              game_days.sort_by(&:id).map { |gd| [gd.number, gd.stage] }
            else
              game_days.where.not(stage: nil).order(:id).pluck(:number, :stage)
            end
    pairs.each_with_object({}) do |(number, stage), result|
      result[number.to_i] ||= stage if stage.present?
    end
  end

  # Die feste Pokal-Zuordnung nur für Ligen, die tatsächlich Pokal sind. Bis
  # #1007 hing sie allein an den Kategorien 3 und 4; Kategorie 3 heißt
  # inzwischen „Halbfeld“, eine neue Halbfeld-Liga hätte dann „Runde 1“ und ab
  # dem vierten Spieltag „Achtelfinale“ bis „Finale“ geheißen. Im Bestand
  # (Staging, 09.12.2026) sind alle 317 Ligen der beiden Kategorien Pokale;
  # für sie ändert sich nichts.
  def cup_game_day_titles?
    %w[3 4].include?(league_category_id.to_s) && league_type.to_s == 'cup'
  end

  def game_day_title_cup(game_day_number)
    best_of_eight = Setting.start_best_of_eight id

    if best_of_eight.present?
      case game_day_number
      when best_of_eight.to_s
        'Achtelfinale'
      when (best_of_eight + 1).to_s
        'Viertelfinale'
      when (best_of_eight + 2).to_s
        'Halbfinale'
      when (best_of_eight + 3).to_s
        'Finale'
      else
        "Runde #{game_day_number}"
      end
    else
      case game_day_number
      when '4'
        'Achtelfinale'
      when '5'
        'Viertelfinale'
      when '6'
        'Halbfinale'
      when '7'
        'Finale'
      else
        "Runde #{game_day_number}"
      end
    end
  end

  def licenses(full_license_hash = true, only_current_licenses = true)
    League.licenses_for(self, full_license_hash:, only_current_licenses:).fetch(id, [])
  end

  # Lizenzlisten mehrerer Ligen in einem Rutsch: { league_id => [team_item, …] }.
  #
  # Admin::LicensesController#index braucht die Listen über alle Ligen einer
  # Saison. Liga für Liga kostete das je Liga eine eigene Spieler-Abfrage – und
  # das ist ein Sequential Scan über die ganze players-Tabelle, weil die Lizenzen
  # in einer JSONB-Spalte ohne passenden Index liegen – plus je Team die drei
  # ActiveStorage-Zugriffe von Team#full_hash. Gebündelt fällt beides einmal für
  # alle Ligen an, statt einmal pro Liga.
  #
  # team_hash: :light liefert nur die Felder, die Lizenzlisten lesen, und lässt
  # damit die Logo- und Spielbetriebs-Auflösung weg.
  # with_other_licenses: false spart das Nachladen der fremden Teams.
  # with_release_dates: false spart die Freigabe-Abfrage. Nur die Lizenzliste
  # einer Liga zeigt das Datum; die Verbandsuebersicht laedt ueber ALLE Ligen
  # einer Saison und wuerde die Abfrage sonst fuer nichts bezahlen.
  def self.licenses_for(leagues, full_license_hash: true, only_current_licenses: true, team_hash: :full,
                        with_other_licenses: true, with_release_dates: true, statuses: License::ACTIVE_STATUSES,
                        all_team_licenses: false)
    leagues = Array(leagues)
    return {} if leagues.empty?

    teams_by_league = license_teams_by_league(leagues, team_hash)
    all_teams = teams_by_league.values.flatten.uniq(&:id)
    team_licenses = Player.find_by_team_ids(all_teams.map(&:id))

    teams_by_id = all_teams.index_by(&:id)
    teams_by_id.merge!(license_foreign_teams(team_licenses, teams_by_id.keys)) if with_other_licenses

    release_dates = with_release_dates ? license_release_dates(team_licenses, all_teams) : {}
    suspensions = license_suspensions(team_licenses)
    # Spielberechtigung je Zeile (GfPlayability): Freigaben einmal für alle.
    GfPlayabilityCache.preload_releases(team_licenses.values.flatten.map(&:id))

    leagues.to_h do |league|
      [league.id, league.build_license_items(teams_by_league[league.id] || [], team_licenses, teams_by_id,
                                             full_license_hash, only_current_licenses,
                                             team_hash, with_other_licenses,
                                             context: { release_dates:, suspensions:, statuses:,
                                                        all_team_licenses: })]
    end
  end

  # Zeitpunkt, zu dem eine Freigabe wirksam wurde, je [Spieler, Verein, Saison],
  # in einer Abfrage fuer alle Ligen des Aufrufs.
  #
  # Ausgegeben wird `lv_approved_at`, also der VOLLZUG DURCH DEN LANDESVERBAND
  # -- nicht die Zustimmung des abgebenden Vereins (`club_approved_at`), die im
  # dreistufigen Verfahren davor liegt und bis zu EXPIRE_AFTER_DAYS frueher sein
  # kann. Erst mit dem Vollzug legt execute_release! die Mitgliedschaft im
  # aufnehmenden Verein an, der Spieler ist also erst ab diesem Zeitpunkt
  # freigegeben.
  #
  # Quelle ist ausschliesslich der genehmigte Freigabe-Vorgang, nicht der
  # Zweitvereins-Eintrag in Player#clubs.
  #
  # Diese Grenze hat sich mit api#572 verschoben: PlayersController#add_additional_club
  # -- ein aktiver Weg fuer Admin und SBK, nicht bloss Altbestand -- schreibt seither
  # ebenfalls einen Vorgang und erscheint damit hier. Das ist gewollt: Der Vorgang
  # traegt als `lv_approved_at` den Zeitpunkt, zu dem die Zugehoerigkeit im
  # aufnehmenden Verein entstanden ist, also genau das, was diese Spalte meint. Bis
  # dahin blieb, wer den Zusatzverein auf diesem Weg bekommen hatte, hier leer,
  # obwohl er freigegeben war.
  #
  # Zwei Restfaelle bleiben ohne Datum, beide bewusst: Freigaben aus der Zeit vor
  # api#572, soweit der Datenlauf `transfers:backfill_profile_releases` sie nicht
  # nachtragen konnte, und Freigaben zu einem Profil ohne ermittelbaren abgebenden
  # Verein, fuer das der Vorgang mangels Pflichtangabe nicht entsteht.
  #
  # Sortierung absteigend, damit `to_h` (letzter Treffer je Schluessel gewinnt)
  # den AELTESTEN Satz behaelt: Freigegeben ist der Spieler ab der ersten
  # wirksamen Freigabe, und genau das ist die Angabe, gegen die eine Frist
  # gelesen wird. Ein spaeterer zweiter Antrag darf sie nicht ueberschreiben.
  # Wer die Sortierung anfasst, dreht diese Auswahl stillschweigend um.
  #
  # `where.not(lv_approved_at: nil)` ist rein vorsorglich: Alle Wege in den Status
  # `approved` setzen den Zeitpunkt (execute_release!, seit api#572 auch
  # PlayersController#record_direct_release! und der Datenlauf; execute_transfer!
  # ebenfalls, ist fuer Freigaben aber nicht erreichbar). Ein kuenftiger
  # Genehmigungsweg, der die Spalte vergisst, wuerde durch die NULLS-Sortierung von
  # Postgres sonst ein echtes Datum verdecken.
  def self.license_release_dates(team_licenses, teams)
    player_ids = team_licenses.each_value.flat_map { |players| players.map(&:id) }.uniq
    club_ids = teams.flat_map(&:all_club_ids).compact.uniq
    return {} if player_ids.empty? || club_ids.empty?

    TransferRequest.where(request_type: 'release', status: 'approved',
                          player_id: player_ids, requesting_club_id: club_ids)
                   .where.not(lv_approved_at: nil)
                   .order(lv_approved_at: :desc)
                   .pluck(:player_id, :requesting_club_id, :season_id, :lv_approved_at)
                   .to_h { |pid, club_id, season, approved_at| [[pid, club_id, season.to_i], approved_at] }
  end

  # Teams je Liga in einer Abfrage. Deckt wie League#teams auch die Teams ab, die
  # nur über cup_leagues zur Liga gehören.
  def self.license_teams_by_league(leagues, team_hash)
    league_ids = leagues.map(&:id)
    # Sortierung wie League#teams (:name) – die Liga-Lizenzansicht zeigt die
    # Mannschaften alphabetisch und sortiert nicht selbst nach. :id nur als
    # Tiebreaker, damit die Reihenfolge bei gleichem Namen bestimmt bleibt.
    scope = Team.where(league_id: league_ids)
                .or(Team.where('cup_leagues && ARRAY[?]::int[]', league_ids))
                .order(:name, :id)
    # :league für other_licenses (league_name, gf_adult?, female), bei :full
    # zusätzlich alles, was Team#full_hash liest.
    scope = if team_hash == :full
              scope.includes(TEAM_WITH_LOGO_PRELOAD + [{ league: :game_operation }])
            else
              scope.includes(:league)
            end
    teams = scope.to_a
    leagues.to_h do |league|
      [league.id, teams.select { |t| t.league_id == league.id || Array(t.cup_leagues).include?(league.id) }]
    end
  end

  # Teams, auf die Lizenzen zeigen, die keiner der geladenen Ligen gehören.
  def self.license_foreign_teams(team_licenses, known_team_ids)
    known = known_team_ids.to_set
    foreign_team_ids = Set.new
    team_licenses.each_value do |players|
      players.each do |player|
        (player.licenses || []).each do |l|
          t_id = l['team_id'].to_i
          foreign_team_ids << t_id unless known.include?(t_id)
        end
      end
    end
    return {} if foreign_team_ids.empty?

    Team.includes(:league).where(id: foreign_team_ids.to_a).index_by(&:id)
  end

  # Nur die Felder, die die Lizenzlisten lesen – ohne die Logo-Auflösung von
  # Team#full_hash, die pro Team drei ActiveStorage-Zugriffe kostet.
  def self.license_light_team_hash(team)
    { id: team.id, name: team.name, short_name: team.short_name,
      league_id: team.league_id, club_id: team.club_id }
  end

  def build_license_items(league_teams, team_licenses, teams_by_id, full_license_hash,
                          only_current_licenses, team_hash = :full, with_other_licenses = true,
                          context: {})
    # `context` bündelt, was für alle Zeilen dieses Aufrufs gleich ist: die
    # beiden vorab geladenen Nachschlage-Tabellen (:release_dates,
    # :suspensions), die der Zeile je eine eigene Abfrage ersparen, und mit
    # :statuses die Statusgrenze der Liste.
    #
    # Vorgabe der Statusgrenze bleibt erteilt/beantragt: Wer den Kader einer
    # Liga abfragt, meint die spielberechtigten und die offenen Anträge. Nur
    # die Verbandsübersicht (Admin::LicensesController) weitet sie aus: Sie
    # bietet einen Statusfilter samt Widerruf-Knopf für abgelehnte Anträge an
    # und soll jede beantragte Lizenz zeigen, auch die später ungültigen
    # (#787). Dazu setzt sie :all_team_licenses, damit mehrere Lizenzen
    # desselben Spielers bei derselben Mannschaft je eine Zeile bekommen.
    #
    # License::ACTIVE_STATUSES bleibt davon unberührt: Es steuert weiter die
    # WEITEREN Lizenzen je Spieler (other_license_items), die als "weitere
    # aktive Lizenzen" gemeint sind und nicht als vollständige Liste.
    release_dates = context[:release_dates] || {}
    suspensions   = context[:suspensions] || {}
    statuses      = context[:statuses] || License::ACTIVE_STATUSES
    all_team_licenses = context[:all_team_licenses] || false

    result = []
    league_teams.each do |team|
      team_item = team_hash == :full ? team.full_hash : League.license_light_team_hash(team)
      team_club_ids = team.all_club_ids

      team_item[:players] = []
      (team_licenses[team.id] || []).each do |player|
        # Die Kaderlisten zeigen je Spieler und Mannschaft genau eine Lizenz,
        # die aktive vor der zuletzt geaenderten. Die Verbandsuebersicht will
        # jede jemals beantragte Lizenz als eigene Zeile sehen (#787): Neben
        # einer neueren erteilten Lizenz bliebe eine geloeschte sonst unsichtbar.
        team_lics = if all_team_licenses
                      player.licenses_for_team(team.id, season_id:)
                    else
                      [player.license_for_team(team.id, season_id:)].compact
                    end
        player_hash = nil

        team_lics.each do |license|
          # full_hash einmal je Spieler; jede weitere Zeile bekommt eine flache
          # Kopie, weil team_license und other_licenses je Zeile gesetzt werden.
          player_hash ||= player.full_hash(full_license_hash, only_current_licenses)
          player_item = team_lics.size > 1 ? player_hash.dup : player_hash

          # Maßgeblich ist der Status, den die Lizenz OHNE Sperre hätte. Eine
          # Mannschaft hängt über cup_leagues auch an ihren Pokalligen, dieselbe
          # Lizenz steht also in dieser Liste und in der des Pokals; der
          # gespeicherte Sperrstatus kann nur einer der beiden gerecht werden.
          # Bis #605 filterte diese Stelle hart auf erteilt/beantragt, und eine
          # gesperrte Lizenz verschwand deshalb aus JEDER Liste -- auch aus der
          # des Pokals, in dem der Spieler weiterhin spielen darf.
          base_status = LicenseEffectiveStatus.base_entry(license)
          next unless base_status

          base_status_id = base_status['license_status_id']
          next unless statuses.include?(base_status_id.to_i)

          # Greift eine aktive Sperre auf diese Lizenz in DIESER Liga? Gefragt
          # wird das nur für eine erteilte oder beantragte Lizenz: Eine Sperre
          # setzt die Spielberechtigung aus, und ein abgelehnter Antrag hat
          # keine. Ohne diese Grenze trüge er in der Verbandsübersicht den
          # Status "gesperrt" statt "abgelehnt", sobald der Spieler irgendwo
          # gesperrt ist -- und der Widerruf-Knopf hängt am Status.
          base_active = License::ACTIVE_STATUSES.include?(base_status_id.to_i)
          suspension = Array(suspensions[player.id]).find { |s| s.covers_license_in?(self, team) } if base_active
          last_status_id = suspension ? License::SUSPENDED : base_status_id
          last_status_code = License::NAMES[last_status_id.to_i]

          # .to_i wie zwei Zeilen darueber: Die Status-ID liegt in der JSONB-History
          # nicht typgarantiert vor. Ohne die Umwandlung stand eine Lizenz mit
          # '1'/'2' als String zwar in der Liste, aber ohne Beantragungs- und
          # Erteilungsdatum -- seit die Lizenzliste beide zeigt, ist das kein
          # kosmetischer Mangel mehr.
          #
          # Das Erteilungsdatum kommt aus dem Basis-Eintrag: Eine gesperrte Lizenz
          # ist erteilt, und ohne den Rückgriff stünde die Zeile ohne Datum da.
          approved_at = (base_status['created_at'].to_datetime if base_status_id.to_i == 1)
          # Juengster Antrag nach Zeitpunkt wie in Team#licenses, sonst zeigen
          # Mannschafts- und Ligaliste verschiedene Antragsdaten (#725).
          requests = license['history'].select { |lh| lh['license_status_id'].to_i == 2 }
          requested_at = requests.max_by { |h| LicenseEffectiveStatus.sort_key(h) }&.dig('created_at')&.then(&:to_datetime)

          shown_status = suspension ? LicenseEffectiveStatus.current_entry(license) : base_status
          player_item[:team_license] = {
            license:,
            last_status: shown_status,
            last_status_id:,
            last_status_code:,
            # Der Status ohne Sperre, damit die Oberfläche zeigen kann, worauf
            # die Lizenz nach dem Ablauf zurückfällt.
            base_status_id:,
            # Die letzte Statusaenderung der Zeile: wann, wer und warum. Fuer eine
            # geloeschte oder transferungueltige Lizenz ist das die einzige
            # Auskunft, warum sie nicht mehr gilt (#787).
            status_changed_at: shown_status&.dig('created_at'),
            status_changed_by: shown_status&.dig('created_by').presence&.to_i,
            status_reason: shown_status&.dig('reason').presence,
            suspension: suspension_item(suspension),
            approved_at:,
            requested_at:,
            released_at: release_date_for(player, team_club_ids, release_dates),
            # Nur über die Overage-Regel spielberechtigt (age_eligible?). Je
            # Zeile, weil die Regel an der Liga hängt und dieselbe Spielerin in
            # einer Pokalliste ohne Regel keine Ausnahme braucht.
            female_overage: female_overage?(player.birthdate, player.gender)
          }
          # Spielberechtigung je Liste (api#892, § 6.8): Der Status bleibt, die
          # Zeile trägt den Hinweis. `context[:at]`: Ende des Spieltags.
          if base_active
            playability = GfPlayability.check(player, license, self, team, at: context[:at], teams_by_id:)
            player_item[:team_license][:playability] = playability.as_json if playability
          end

          if with_other_licenses
            # Für die Genehmigungskarte eines offenen Antrags: Pflicht und
            # Erlaubnis der Erst-/Zweitlizenz entscheidet die API (api#891).
            if base_status_id.to_i == License::REQUESTED && team.league&.gf_league_competition?
              # Mit dem angemeldeten Konto (#1063): Antragsstand und
              # „kostenfrei ablehnen“ hängen an der Rolle.
              player_item[:team_license][:gf] =
                GfRoleAssignment.new(player, user: User.current_user, ph: gf_flags_permission_hash)
                                .flags(license, with_correction: false)
                                .slice(:gf_league_competition, :gf_role_required, :gf_role_allowed, :gf_pair_role,
                                       :gf_request, :gf_requested_role, :gf_free_rejection_allowed)
            end
            player_item[:other_licenses] = other_license_items(player, team.id, teams_by_id, License::ACTIVE_STATUSES)
            annotate_license_teams!(player_item, teams_by_id, Array(suspensions[player.id]),
                                    row_team_id: team.id, row_status_id: last_status_id)
          end

          team_item[:players] << player_item
        end
      end

      result << team_item
    end

    result
  end

  # Mannschaft und Liga je Lizenz benennen. Die Genehmigungskarte listet ALLE
  # Lizenzen der Saison und braucht zu jeder den Namen; die rohen Lizenzeintraege
  # tragen nur eine team_id.
  #
  # Bisher holte das Frontend je Lizenz `admin/teams/:id` nach. Das ist nicht nur
  # ein Aufruf je Zeile, es scheiterte auch: `can_read_admin_team?` prueft den
  # Spielbetrieb der Liga der Mannschaft, eine Zweitlizenz in einem anderen
  # Verband gibt also 403 -- und der warf die zustaendige SBK aus der eigenen
  # Liga heraus auf die Startseite, bevor sie den Antrag entscheiden konnte.
  # Gemeldet am 26.08.2026 aus der Regionalliga Nordwest zu einem Spieler mit
  # Erstlizenz in der 2. Bundesliga.
  #
  # `teams_by_id` traegt hier bereits jede Mannschaft, auf die eine Lizenz dieser
  # Spieler verweist (League.license_foreign_teams laedt sie ohne Ruecksicht auf
  # Status und Saison, mit `includes(:league)`). Die Benennung kostet also keine
  # weitere Abfrage und deckt auch abgelehnte Lizenzen ab, die
  # `other_license_items` bewusst weglaesst.
  #
  # Nur wenn die fremden Mannschaften geladen sind (`with_other_licenses`):
  # Sonst stehen sie nicht in `teams_by_id`, und die Namen wuerden je nach
  # Aufrufer fehlen, statt einheitlich zu erscheinen. Eine Lizenz ohne
  # auflösbare Mannschaft (geloescht) bleibt ohne Namen; die Karte zeigt dann
  # wie bisher die ID.
  #
  # Dieselbe Schleife setzt `effective_status_id`, den Status einschliesslich
  # einer Sperre, die in der History gar nicht steht -- Begruendung an der
  # Methode darunter.
  #
  # Gearbeitet wird auf KOPIEN der Lizenz-Hashes. `Player#full_hash` reicht das
  # JSONB-Attribut unveraendert durch, die Hashes sind also zwischen allen Ligen
  # eines `licenses_for`-Aufrufs dieselben Objekte -- und `effective_status_id`
  # haengt fuer die Lizenz der eigenen Zeile an der Liga DIESER Liste. Ohne die
  # Kopie schriebe die zuletzt gebaute Liste ihren Wert in die vorher gebauten.
  # `team_license[:license]` zeigt weiter auf den rohen Eintrag; die Oberflaeche
  # liest daraus nur `id` und `gf_role`.
  def annotate_license_teams!(player_item, teams_by_id, player_suspensions = [],
                              row_team_id: nil, row_status_id: nil)
    player_item[:licenses] = Array(player_item[:licenses]).map do |lic|
      next lic unless lic.is_a?(Hash)

      team = teams_by_id[lic['team_id'].to_i]
      next lic unless team

      status_id = if lic['team_id'].to_i == row_team_id.to_i
                    row_status_id
                  else
                    license_effective_status_id(lic, team, player_suspensions)
                  end

      annotated = lic.dup
      annotated[:team_name] = team.name
      annotated[:league_name] = team.league&.name
      # Ohne ermittelbaren Basis-Status (leere History, oder nur Sperr-Eintraege)
      # kaeme hier eine 0 heraus, die `License::NAMES` nicht kennt. Dann lieber
      # kein Feld: Die Oberflaeche faellt auf ihre eigene Lesart zurueck, statt
      # eine Zahl ohne Namen anzuzeigen. Ebenso bleibt eine Lizenz ohne
      # aufloesbare Mannschaft ganz ohne das Feld (`next lic` oben).
      annotated[:effective_status_id] = status_id.to_i if status_id.to_i.positive?
      annotated
    end
  end

  # Der Status einer FREMDEN Lizenz -- also einer, die nicht zur Mannschaft
  # dieser Zeile gehoert -- einschliesslich einer Sperre, die auf ihr liegt.
  #
  # Die Genehmigungskarte liest den Status je Lizenz aus deren roher History.
  # Zwei Sperrarten stehen dort aber nicht drin:
  #
  # * Die Wettbewerbssperre (SCOPE_COMPETITION) schreibt ueberhaupt keinen
  #   Eintrag, Player#write_suspended_status! nimmt nur SCOPE_ALL und
  #   SCOPE_TEAM.
  # * Die Liga-Sperre (SCOPE_LEAGUE) ebenso.
  #
  # Das ist dort richtig: Der gespeicherte Status ist EINER je Lizenz, waehrend
  # diese beiden Sperren nur einen Teil der Wettbewerbe treffen, in denen
  # dieselbe Lizenz gilt -- eine Mannschaft haengt ueber cup_leagues auch an
  # ihren Pokalligen (siehe LicenseEffectiveStatus). Wer den Status aus der
  # History liest, sieht so gesperrte Lizenzen aber als `erteilt`, also als
  # spielberechtigt.
  #
  # Die Lizenz der eigenen Zeile laeuft NICHT hier durch: Sie uebernimmt
  # `last_status_id` der Zeile, den build_license_items gegen die Liga DIESER
  # Liste bestimmt hat. Andernfalls truege dieselbe Lizenz in der Pokalliste
  # zwei Antworten -- die Zeile `erteilt` (im Pokal darf er spielen) und ihr
  # Lizenzeintrag `gesperrt` (die Sperre liegt auf der Stammliga).
  #
  # Fuer eine fremde Lizenz entscheidet die Liga IHRER Mannschaft, denn die
  # nennt die Zeile daneben (`team_name`/`league_name`). Grenze davon: Haengt
  # jene Mannschaft ueber cup_leagues noch in einem zweiten Wettbewerb, wird
  # nur die Stammliga bewertet -- eine Sperre, die allein den Zweitwettbewerb
  # trifft, bleibt an dieser Zeile unsichtbar.
  #
  # Nur eine aktive Lizenz kann gesperrt sein -- dieselbe Grenze wie in
  # build_license_items, das ebenfalls den Basis-Status prueft: Eine abgelehnte
  # oder zurueckgezogene Lizenz hat keine Spielberechtigung, die eine Sperre
  # aussetzen koennte. (Player#write_suspended_status! zieht dieselbe Grenze am
  # AKTUELLEN Status, nicht am Basis-Status -- fuer eine Lizenz, die bereits
  # einen Sperr-Eintrag traegt, ist das ein Unterschied.)
  def license_effective_status_id(license, team, player_suspensions)
    base_status_id = LicenseEffectiveStatus.base_status_id(license)
    return base_status_id unless License::ACTIVE_STATUSES.include?(base_status_id)

    suspended = player_suspensions.any? { |s| s.covers_license_in?(team.league, team) }
    suspended ? License::SUSPENDED : base_status_id
  end

  # Freigabedatum des Spielers fuer die Mannschaft dieser Liste.
  #
  # Eine Spielgemeinschaft gehoert mehreren Vereinen -- freigegeben ist der
  # Spieler schon, wenn EINER davon die Freigabe erhalten hat. Bei mehreren
  # zaehlt deshalb die FRUEHESTE (`min`), passend zur Sortierung in
  # license_release_dates: Die Liste beantwortet, seit wann der Spieler
  # freigegeben ist, nicht wann das zuletzt bestaetigt wurde.
  #
  # Die Saison im Schluessel ist die der LIGA, nicht die laufende: Die Liste
  # einer vergangenen Saison zeigt die Freigaben von damals.
  def release_date_for(player, team_club_ids, release_dates)
    season = season_id.to_i
    team_club_ids.filter_map { |club_id| release_dates[[player.id, club_id, season]] }.min
  end

  # Weitere aktive Lizenzen desselben Spielers in dieser Saison, ohne die des
  # übergebenen Teams. Kontext für die Genehmigungskarte.
  def other_license_items(player, team_id, teams_by_id, active_statuses)
    player.licenses.filter_map do |l|
      t_id = l['team_id'].to_i
      next if t_id == team_id

      # Wie in build_license_items der Status OHNE Sperre: Eine gesperrte
      # Zweitlizenz gehoert in die Genehmigungskarte, sonst faellt sie aus dem
      # Kontext, in dem ueber die Erst-/Zweitlizenz-Zuordnung entschieden wird.
      current_status = LicenseEffectiveStatus.base_status_id(l)
      next unless active_statuses.include?(current_status)

      other_team = teams_by_id[t_id]
      next unless other_team

      other_league = other_team.league
      # Die Saison entscheidet die LIGA der anderen Mannschaft, nicht das Feld
      # season_id im Lizenz-Eintrag. Altbestände tragen dort nichts, und die
      # frühere Bedingung (`lic_season.nil? ||`) liess genau die deshalb als
      # aktuell durch: Lizenzen von 2012 landeten in other_licenses und brachten
      # die Genehmigungskarte dazu, eine Erst-/Zweitlizenz-Zuordnung zu
      # verlangen, die Player#gf_competition_licenses (strikter Saisonvergleich)
      # anschliessend nirgends verbucht hätte.
      next unless other_league && other_league.season_id.to_s == season_id.to_s

      {
        license_id: l['id'],
        team_name: other_team.name,
        league_name: other_league&.short_name,
        last_status_id: current_status,
        # Kontext für die Erst-/Zweitlizenz-Zuordnung bei der Genehmigung:
        # liegt die andere Lizenz im selben GF-Erwachsenen-Wettbewerb?
        gf_adult: other_league&.gf_adult? || false,
        gf_league_competition: other_league&.gf_league_competition? || false,
        female: other_league&.female,
        gf_role: l['gf_role']
      }
    end
  end

  def gf_flags_permission_hash
    @gf_flags_permission_hash ||= User.current_user&.permission_hash || {}
  end
  private :gf_flags_permission_hash

  def licenses_csv
    league_teams = teams.to_a
    team_licenses = Player.find_by_team_ids(league_teams.map(&:id))

    status = { '1' => 'erteilt', '2' => 'beantragt', '3' => 'abgelehnt', '4' => 'gelöscht', '5' => 'Löschung beantragt',
               '6' => 'Transfer', '7' => 'ignoriert', '8' => 'zurückgezogen', '9' => 'gesperrt' }

    league_teams.each do |team|
      puts team.name
      team_licenses[team.id].each do |player|
        license = player.license_for_team(team.id, season_id:)

        last_status = LicenseEffectiveStatus.current_entry(license)
        last_status_id = last_status['license_status_id']
        last_status_code = status[last_status_id.to_s]

        approved_at = (last_status['created_at'].to_datetime.strftime('%d.%m.%Y %H:%M:%S') if last_status_id == 1)
        requests = license['history'].select { |lh| lh['license_status_id'] == 2 }
        requested_at = requests.max_by { |h| LicenseEffectiveStatus.sort_key(h) }
                               &.dig('created_at')&.then(&:to_datetime)&.strftime('%d.%m.%Y %H:%M:%S')

        puts "#{player.last_name},#{player.first_name},#{last_status_code},#{requested_at},#{approved_at || '-'},#{team.name}"
      end

      nil
    end
  end

  def fix_wrong_settings(female, league_category_id, league_class_id)
    team_ids = teams.map(&:id)

    team_licenses = {}
    teams.each do |team|
      team_licenses[team.id.to_s] = Player.find_by_team_id team.id
    end

    teams.each do |team|
      team_licenses[team.id.to_s].each do |player|
        player.licenses.map! do |license|
          if license['team_id'] == team.id.to_s
            license['league_category_id'] = league_category_id
            license['league_class_id'] = league_class_id
          end
          license
        end
        player.save
      end
    end

    self.female = female
    self.league_category_id = league_category_id
    self.league_class_id = league_class_id

    save
  end

  def delete_games_and_game_days!
    # check for played games
    if games.map(&:deletable?).reduce(&:&)
      ActiveRecord::Base.transaction do
        game_days.each { |gd| gd.games.destroy_all }
        game_days.destroy_all
      end
    end
  end

  def delete_all_licenses!
    teams = Team.where(league_id: id)
    teams.each do |team|
      players = Player.find_by_team_id team.id
      players.each { |p| p.delete_license!(team.id) }
    end
  end

  def remove_games_game_days_licensens_teams!
    ActiveRecord::Base.transaction do
      delete_all_licenses!
      delete_games_and_game_days!
      teams = Team.where(league_id: id)
      teams.destroy_all
    end
  end

  def user_permissions(user)
    perm = []

    go = game_operation_id

    # we calculate the intersection between this and the users permissions
    #  e.g. [0,1] & [0] => [0]
    #  if we have a non empty array, the permission is present.
    global_or_go = [0, go]

    admin = user.permission_hash[:admin].present? && (global_or_go & user.permission_hash[:admin]).present?
    sbk = user.permission_hash[:sbk].present? && (global_or_go & user.permission_hash[:sbk]).present?
    rsk = user.permission_hash[:rsk].present? && (global_or_go & user.permission_hash[:rsk]).present?

    # # edit home team players before game
    # perm << :pregame_edit_home if admin || sbk || (user.permission_hash[:vm].to_a & home_team.all_club_ids).present? || user.permission_hash[:vm].to_a.include?(home_team_id)
    # # edit guest team players before game
    # perm << :pregame_edit_guest if admin || sbk || (user.permission_hash[:vm].to_a & guest_team.all_club_ids).present? || user.permission_hash[:vm].to_a.include?(guest_team_id)

    # # only allowed to edit nominated_referees
    # perm << :edit_referee_nomination if admin || sbk || rsk

    # # edit all game info
    # perm << :edit_game_report if admin || sbk || user.permission_hash[:vm].to_a.include?(game_day_club_id)

    # Fuenf Rechte an derselben Bedingung. Zusammengefasst, weil die Klasse mit
    # fuenf Einzelzeilen die Laengengrenze von 1000 Zeilen reisst: Weder der
    # Spielplan-Export (:export_schedule) noch die Stream-Playlist weiter oben
    # kippt sie allein, erst beide zusammen. Eine Bedingung, eine Zeile -- und
    # ein neues Recht dieser Klasse haengt sich hinten an statt eine Zeile mehr
    # zu kosten.
    perm += %i[update_league download_template export_schedule import_games delete_league] if admin || sbk

    perm
  end

  def self.admin_user_leagues(user)
    result = []
    leagues = League.current_season.with_resolved_media_includes
                    .order(season_id: :desc, game_operation_id: :asc).order('order_key::int')

    # für jeden verband:
    # name, id, kuerzel, ligen
    go_ids = []

    # wenn admin oder sbk global: füge alle hinzu
    ph = user.permission_hash
    if ph[:admin]&.include?(0) || ph[:sbk]&.include?(0)
      go_ids = GameOperation.all.pluck(:id)
    elsif ph[:admin].present? || ph[:sbk].present?
      go_ids << ph[:admin] if ph[:admin].present?
      go_ids << ph[:sbk] if ph[:sbk].present?
      go_ids.flatten!
    end

    show_license_fee_exempt = license_fee_exempt_editor?(user)
    group_counts = League.unscoped.where.not(league_group_id: nil).group(:league_group_id).count

    GameOperation.includes(state_association: { logo_attachment: :blob }).find(go_ids).each do |go|
      item = go.meta_hash
      item[:leagues] = leagues.where(game_operation_id: go.id).map do |league|
        hash = league.full_hash
        hash[:license_fee_exempt] = league.license_fee_exempt if show_license_fee_exempt
        hash
      end
      # Ligagruppen des Spielbetriebs (api#1012) fuer die Verwaltung in der
      # Ligenliste und das Auswahlfeld der Liga-Bearbeitung.
      item[:league_groups] = go.league_groups.order(:name).map { |g| g.admin_hash(group_counts[g.id] || 0) }
      result << item
    end

    result
  end

  def self.admin_league_permissions(user)
    result = []

    # für jeden verband:
    # name, id, kuerzel, ligen
    go_ids = []

    # wenn admin oder sbk global: füge alle hinzu
    ph = user.permission_hash
    if ph[:admin]&.include?(0) || ph[:sbk]&.include?(0)
      go_ids = GameOperation.all.pluck(:id)
    elsif ph[:admin].present? || ph[:sbk].present?
      go_ids << ph[:admin] if ph[:admin].present?
      go_ids << ph[:sbk] if ph[:sbk].present?
      go_ids.flatten!
    end

    GameOperation.includes(state_association: { logo_attachment: :blob }).find(go_ids).each do |go|
      item = go.meta_hash
      item[:leagues] = leagues.where(game_operation_id: go.id).map(&:full_hash)
      result << item
    end

    result
  end

  def self.user_leagues_license_list(user)
    result = []

    # für jeden verband:
    # name, id, kuerzel, ligen
    go_ids = []

    # wenn admin oder sbk global: füge alle hinzu
    ph = user.permission_hash

    # Alle Rollen additiv auswerten: die frühere if/elsif-Kette ließ die
    # Admin-/SBK-Rolle gewinnen, sodass ein Nutzer mit zusätzlicher VM-/TM-Rolle
    # die Ligen seiner Vereine bzw. Teams außerhalb des eigenen Spielbetriebs
    # nicht mehr sah.
    if ph[:admin]&.include?(0) || ph[:sbk]&.include?(0)
      go_ids = GameOperation.all.pluck(:id)
    elsif ph[:admin].present? || ph[:sbk].present?
      go_ids << ph[:admin] if ph[:admin].present?
      go_ids << ph[:sbk] if ph[:sbk].present?
      go_ids.flatten!
    end

    # Ligen aus der Verbands-Berechtigung (Admin/SBK) …
    go_leagues = if go_ids.present?
                   League.current_season.with_resolved_media_includes.where(game_operation_id: go_ids)
                         .order(season_id: :desc, game_operation_id: :asc).order('order_key::int').to_a
                 else
                   []
                 end

    # … plus Ligen der eigenen Vereine (VM) und Mannschaften (TM).
    teams = []
    teams += Club.where(id: ph[:vm]).flat_map(&:current_teams) if ph[:vm].present?
    teams += Team.current_season.where(id: ph[:tm]).to_a if ph[:tm].present?
    team_leagues = teams.compact.uniq.flat_map(&:leagues).uniq

    leagues_by_go = (go_leagues + team_leagues).uniq.group_by(&:game_operation_id)

    # Für Admin/SBK bleiben die eigenen Spielbetriebe auch ohne Ligen sichtbar
    # (bisheriges Verhalten); über VM/TM hinzugekommene nur, wenn sie Ligen haben.
    visible_go_ids = (go_ids + leagues_by_go.keys).uniq
    GameOperation.includes(state_association: { logo_attachment: :blob })
                 .where(id: visible_go_ids).order(:id).each do |go|
      item = go.meta_hash
      item[:leagues] = leagues_by_go.fetch(go.id, []).sort_by { |l| l.order_key.to_i }.map(&:full_hash)
      result << item if go_ids.include?(go.id) || item[:leagues].present?
    end

    result
  end

  private

  # Geburtsdatum als Date, oder nil, wenn es fehlt oder nicht lesbar ist. Beide
  # Altersregeln behandeln nil als "keine Sperre", deshalb wird hier nicht
  # geworfen. players.birthdate ist eine date-Spalte; der String-Zweig ist
  # Vorsicht fuer Aufrufe mit rohem Parameter- oder Importwert, nicht die
  # Beschreibung des Bestands. Gleiche Form wie DocumentType#parse_birthdate.
  def parsed_birthdate(birthdate)
    return nil if birthdate.blank?
    return birthdate if birthdate.is_a?(Date)

    Date.parse(birthdate.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  # players.gender kennt "M", "W" und "D" (siehe PlayerWording); upcase, weil
  # der Altbestand auch Kleinbuchstaben tragen kann.
  def female_gender?(gender)
    gender.to_s.strip.upcase == 'W'
  end

  # Die Overage-Regel lockert eine Obergrenze ("geboren ab"). Bei "geboren bis"
  # oder ohne Stichtag hat sie nichts zu lockern und wäre still wirkungslos
  # gespeichert; das soll im Ligeneditor auffallen.
  def female_overage_needs_born_from_deadline
    return if female_overage_years.blank?
    return if deadline.present? && !before_deadline

    errors.add(:female_overage_years, 'gilt nur zusammen mit einem Stichtag „geboren ab“')
  end

  # Eine Liga kann nur in eine Gruppe ihres eigenen Spielbetriebs (api#1012).
  # Sonst stuende sie in der Navigation eines fremden Verbands unter einer
  # Gruppe, die dort niemand pflegen kann.
  def league_group_in_same_game_operation
    return if league_group.nil? || league_group.game_operation_id == game_operation_id

    errors.add(:league_group_id, 'gehört zu einem anderen Spielbetrieb')
  end

  # Reihenfolge des Spielplans: Spieltag, Datum, Uhrzeit, Spielnummer.
  #
  # Die Uhrzeit steht vor der Spielnummer, weil die Nummern bei Pokal- und
  # Playoff-Spieltagen der Paarung folgen, nicht dem Ablauf; nach Nummer
  # sortiert sprang der Tag zeitlich hin und her. Laufen mehrere Hallen
  # parallel, wechselt die Halle dafür von Zeile zu Zeile. #431 hatte die
  # Nummer deswegen vor die Uhrzeit gezogen; beim FD-Pokal las sich der Tag
  # dadurch durcheinander. Das Datum bleibt davor, weil sich ein Spieltag über
  # mehrere Tage erstrecken kann.
  #
  # start_time ist eine Textspalte; die Uhrzeit wird deshalb zweistellig
  # normalisiert, sonst sortierte „9:00" als Text hinter „10:00". Spiele ohne
  # lesbare Uhrzeit stehen am Ende ihres Tages.
  #
  # Bei gleicher Uhrzeit entscheidet die Spielnummer. game_number ist eine
  # Textspalte und trägt auch „HF1", „FIN" oder „Pl. 3", die schedule_item zu 0
  # macht; solche Spiele stehen hinter den durchnummerierten gleicher Uhrzeit.
  #
  # game_id zuletzt, damit die Reihenfolge eindeutig ist: sort_by ist nicht
  # stabil, und schedule sortiert ein ganzes Saison-Array, game_day_schedule
  # nur einen Spieltag. Ohne diesen Anker könnten gleiche Schlüssel in den
  # beiden Ansichten unterschiedlich landen.
  def schedule_sort_key(game)
    number = game[:game_number].to_i

    [game[:game_day].to_i, game[:date].to_s, schedule_sort_time(game[:time]),
     number.positive? ? 0 : 1, number, game[:game_id].to_i]
  end

  def schedule_sort_time(time)
    match = time.to_s.strip.match(/\A(\d{1,2})[:.](\d{2})/)
    return [1, time.to_s] unless match

    [0, format('%<hour>02d:%<minute>s', hour: match[1].to_i, minute: match[2])]
  end

  def group_template(group_identifier)
    return {} if group_identifier.nil?

    group = group_identifier.split('_').last

    {
      group_identifier:,
      name: ['Gruppe ', group.upcase].join
    }
  end

  def sort_by_direct_comparison(results_array, all_games)
    by_points = results_array.group_by { |r| r[:points] }
    sorted = []

    by_points.keys.sort.reverse.each do |pts|
      group = by_points[pts]
      if group.size == 1
        sorted << group.first
        next
      end

      group_ids = group.map { |r| r[:team_id] }.to_set
      h2h_games = all_games.select do |g|
        g.ended? && !g.result.nil? &&
          group_ids.include?(g.home_team_id) &&
          group_ids.include?(g.guest_team_id)
      end

      # Der direkte Vergleich zählt erst, wenn jedes Paar der Punktgleichen
      # mindestens einmal gegeneinander gespielt hat. Sonst vergleicht die
      # Mini-Tabelle ungleich viele Duelle, und ein Team ohne Duell geht mit
      # 0:0 neutral ein: Bei drei Teams auf gleichen Punkten, von denen eins
      # noch gegen keins der anderen gespielt hatte, stand dieses vor dem Team,
      # das ein Duell verloren hatte, auch bei viel schlechterer Tordifferenz
      # (Liga 2599 am 11.10.2026).
      unless all_pairs_played?(group_ids, h2h_games)
        sorted.concat(group.sort_by { |r| [-r[:goals_diff], -r[:goals_scored]] })
        next
      end

      h2h = group.each_with_object({}) do |r, h|
        h[r[:team_id]] = { points: 0, goals_scored: 0, goals_received: 0 }
      end

      h2h_games.each do |game|
        home_id = game.home_team_id
        guest_id = game.guest_team_id
        h2h[home_id][:goals_scored] += game.result[:home_goals]
        h2h[home_id][:goals_received] += game.result[:guest_goals]
        h2h[guest_id][:goals_scored] += game.result[:guest_goals]
        h2h[guest_id][:goals_received] += game.result[:home_goals]

        if game.result[:home_goals] == game.result[:guest_goals]
          h2h[home_id][:points] += draw_points
          h2h[guest_id][:points] += draw_points
        elsif game.result[:home_goals] > game.result[:guest_goals]
          if game.overtime
            h2h[home_id][:points] += won_overtime_points
            h2h[guest_id][:points] += lost_overtime_points
          else
            h2h[home_id][:points] += won_points
          end
        else
          if game.overtime
            h2h[guest_id][:points] += won_overtime_points
            h2h[home_id][:points] += lost_overtime_points
          else
            h2h[guest_id][:points] += won_points
          end
        end
      end

      sorted.concat(group.sort_by do |r|
        tid = r[:team_id]
        h = h2h[tid]
        h2h_diff = h[:goals_scored] - h[:goals_received]
        [-h[:points], -h2h_diff, -h[:goals_scored], -r[:goals_diff], -r[:goals_scored]]
      end)
    end

    sorted
  end

  def all_pairs_played?(team_ids, h2h_games)
    played = h2h_games.to_set { |g| [g.home_team_id, g.guest_team_id].sort }

    team_ids.to_a.combination(2).all? { |pair| played.include?(pair.sort) }
  end
end
