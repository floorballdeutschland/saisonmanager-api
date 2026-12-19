# Spielersperre mit Geltungsbereich und Dauer (#508, erweitert in #604).
#
# Zwei Achsen, die unabhaengig voneinander sind:
#
# * **Dauer**: bis zu einem Datum (`valid_until`) oder ueber eine Anzahl von
#   Spielen (`games_total`). Beides gleichzeitig ist erlaubt und sinnvoll: Das
#   Datum ist dann die Obergrenze, damit eine Sperre nicht ueber Saisongrenzen
#   haengen bleibt, wenn die restlichen Spiele nie stattfinden.
# * **Geltungsbereich** (`scope_kind`): alles, ein Wettbewerb, eine Liga oder
#   eine Mannschaft.
#
# Der Wettbewerb ist die Kombination aus Altersklasse, Feldgroesse und
# Wettbewerbsgruppe (siehe LeagueCompetition). Damit gilt eine Sperre im
# Ligaspielbetrieb auch in den Playoffs, aber nicht im Pokal, der separat
# gefuehrt wird.
class PlayerSuspension < ApplicationRecord
  belongs_to :player

  # Der ganze Spieler. Blockiert zusaetzlich JEDEN neuen Lizenzantrag, wirkt
  # also weit ueber den eigenen Spielbetrieb hinaus -- deshalb darf sie nur der
  # Heimatverband setzen (siehe Admin::PlayerSuspensionsController).
  SCOPE_ALL = 'all'.freeze
  # Altersklasse + Feldgroesse + Wettbewerbsgruppen.
  SCOPE_COMPETITION = 'competition'.freeze
  # Genau eine Liga.
  SCOPE_LEAGUE = 'league'.freeze
  # Genau eine Mannschaft, also eine einzelne Team-Lizenz. Wirkt in jedem
  # Wettbewerb dieser Mannschaft, weil eine Lizenz ueber cup_leagues auch deren
  # Pokalspiele deckt.
  SCOPE_TEAM = 'team'.freeze
  SCOPE_KINDS = [SCOPE_ALL, SCOPE_COMPETITION, SCOPE_LEAGUE, SCOPE_TEAM].freeze

  # Vorbelegung des Wettbewerbs-Geltungsbereichs: Ligaspielbetrieb und
  # DM/Endrunde, nicht der Pokal. DM und Endrunden sind Fortfuehrungen des
  # Ligaspielbetriebs (Entscheidung vom 04.09.2026); dass sie trotzdem eine
  # eigene Gruppe sind, haelt den Einzelfall abwaehlbar.
  DEFAULT_COMPETITION_GROUPS = [League::GROUP_LIGA, League::GROUP_MEISTERSCHAFT].freeze

  # Ohne Angabe gilt dieselbe Ableitung wie bei der Migration des Bestands:
  # eine Sperre mit Mannschaft ist eine Team-Sperre, eine ohne gilt fuer alles.
  # Damit scheitert kein Datenlauf und kein Aufruf aus der Konsole am neuen
  # Pflichtfeld, und die Bedeutung bleibt die von vor #604.
  #
  # Zweimal registriert, und das mit Absicht: `before_validation`, damit die
  # Inklusionspruefung einen Wert sieht, und `before_create` fuer die Wege, die
  # mit `save(validate: false)` an den Validierungen vorbeigehen (Datenlauf,
  # Konsole, merge_into!). Die Spalte ist NOT NULL, ein nil darf sie also auf
  # keinem Weg erreichen. `||=` macht die zweite Ausfuehrung wirkungslos.
  before_validation :derive_scope_kind, on: :create
  before_create :derive_scope_kind

  validates :valid_from, presence: true
  validates :scope_kind, inclusion: { in: SCOPE_KINDS }
  validates :games_total, numericality: { only_integer: true, greater_than: 0 }, allow_nil: true
  validate :valid_until_after_valid_from
  validate :duration_given
  validate :scope_target_given

  scope :active, -> { where(lifted_at: nil) }
  # Sperren, die jeden Lizenzantrag blockieren. Bis #604 war das gleichbedeutend
  # mit `team_id IS NULL`; seit es Wettbewerbssperren gibt, ist es das nicht
  # mehr -- die tragen ebenfalls kein Team.
  scope :player_wide, -> { where(scope_kind: SCOPE_ALL) }
  scope :games_based, -> { where.not(games_total: nil) }
  # Ohne Enddatum laeuft eine Sperre, bis die Spiele abgesessen sind.
  scope :covering, ->(date) { where('valid_from <= :d AND (valid_until IS NULL OR valid_until >= :d)', d: date) }
  scope :due, ->(date) { active.where('valid_until IS NOT NULL AND valid_until < ?', date) }

  # Aktive Sperren dieser Spieler -- je Spieler-id, in EINER Abfrage. Jede
  # Lizenzliste braucht dieselbe Nachschlagetabelle: Der angezeigte Status
  # entsteht aus dem Basis-Eintrag der Lizenzhistorie und den Sperren, und ohne
  # die Vorabladung faellt eine Abfrage je Spieler an.
  #
  # `date: nil` laesst das Zeitfenster offen. Das brauchen die Lizenzlisten
  # eines Spieltags: Sie gelten fuer EIN Datum, und das ist das des Spieltags,
  # nicht der Tag des Abrufs -- ein Link lebt 72 Stunden und wird auch am
  # Vorabend geoeffnet. Bei mehreren Spieltagen in einer Antwort unterscheidet
  # sich das Datum je Mannschaft, deshalb wird dann in Ruby mit
  # `window_covers?` gefiltert statt in SQL.
  #
  # Bewusst OHNE Lazy-Ablauf (Player#expire_due_suspensions!): Diese Listen sind
  # GET-Anfragen, teils oeffentlich und ohne Anmeldung. Aufgeraeumt wird die
  # History beim naechsten Blick ins Spielerprofil.
  def self.active_by_player(player_ids, date: Date.current)
    ids = Array(player_ids).compact.uniq
    return {} if ids.empty?

    scope = active.where(player_id: ids)
    scope = scope.covering(date) if date.present?
    scope.group_by(&:player_id)
  end

  # Klartext einer Wettbewerbsgruppe. Dieselben Woerter wie im Sperrformular
  # (`playerAdmin.edit.group_*`), damit eine Absage der API die Auswahl
  # benennt, die der Anwender vor sich sieht.
  GROUP_LABELS = {
    League::GROUP_LIGA          => 'Ligaspielbetrieb',
    League::GROUP_POKAL         => 'Pokal',
    League::GROUP_MEISTERSCHAFT => 'DM/Endrunde'
  }.freeze

  def self.competition_group_label(group)
    GROUP_LABELS.fetch(group.to_s, group.to_s)
  end

  # Die Wettbewerbsgruppen, die eine Sperre am Ende traegt: die uebergebenen
  # oder, wenn nichts kam, die Vorbelegung. An EINER Stelle, weil zwei Leser
  # dieselbe Antwort brauchen -- Player#suspend! beim Schreiben und der
  # Controller beim Pruefen, ob die Sperre ueberhaupt in ihrer eigenen Liga
  # gilt. Eine zweite Auslegung waere genau die Art Abweichung, die niemandem
  # auffaellt.
  def self.effective_competition_groups(groups)
    return DEFAULT_COMPETITION_GROUPS.dup if groups.nil?

    Array(groups).map(&:to_s).select(&:present?)
  end

  def player_wide?
    scope_kind == SCOPE_ALL
  end

  def active?
    lifted_at.nil?
  end

  def games_based?
    games_total.present?
  end

  def remaining_games
    return nil unless games_based?

    [games_total - games_served.to_i, 0].max
  end

  def served_out?
    games_based? && games_served.to_i >= games_total
  end

  # Laeuft die Sperre an diesem Tag?
  def window_covers?(date)
    return false if valid_from.blank? || valid_from > date

    valid_until.blank? || valid_until >= date
  end

  # Greift die Sperre in dieser Liga? Maßgeblich ist die Liga, in der gespielt
  # bzw. lizenziert wird, nicht die Stammliga der Mannschaft: Ein Pokalspiel
  # laeuft in der Pokalliga, auch wenn die Mannschaft in einer Liga zu Hause ist.
  def covers_league?(league)
    case scope_kind
    when SCOPE_ALL then true
    when SCOPE_TEAM then false
    when SCOPE_LEAGUE then league.present? && league_id.present? && league_id.to_i == league.id
    when SCOPE_COMPETITION then league.present? && competition_covers?(league)
    else true # unbekannter Scope: im Zweifel greift die Sperre
    end
  end

  # Greift die Sperre fuer diese Mannschaft, ueber ihre Stammliga bewertet?
  def covers_team?(team)
    return false if team.blank?
    return true if scope_kind == SCOPE_ALL
    return covers_team_chain?(team) if scope_kind == SCOPE_TEAM

    covers_league?(team.league) || covers_chain_league?(team)
  end

  # Greift die Sperre auf die Lizenzzeile dieser Mannschaft in der Liste DIESER
  # Liga? Genau diese Frage stellt die Lizenzliste: Dieselbe Lizenz steht in der
  # Liste der Liga und in der des Pokals, und die Antwort darf sich
  # unterscheiden.
  def covers_license_in?(league, team)
    return covers_team_chain?(team) if scope_kind == SCOPE_TEAM

    covers_league?(league) || covers_chain_league?(team)
  end

  # Eine Sperre für die Mannschaft oder Liga der Vorrunde gilt auch für die
  # Kopie in der Fortführung (api#891 Abschnitt 7): Die Kette folgt den
  # gespeicherten Vorrundenteams.
  def covers_team_chain?(team)
    return false if team.blank?
    return true if team_id.to_i == team.id

    team.preround_team_id.present? && team.stored_preround_chain.any? { |t| t.id == team_id.to_i }
  end

  def covers_chain_league?(team)
    return false unless scope_kind == SCOPE_LEAGUE && team&.preround_team_id.present?

    team.stored_preround_chain.drop(1).any? { |t| t.league_id.to_i == league_id.to_i }
  end

  # Klartext des Geltungsbereichs fuer Oberflaeche und Protokoll.
  def scope_summary
    case scope_kind
    when SCOPE_ALL then 'alle Wettbewerbe'
    when SCOPE_TEAM then 'eine Mannschaft'
    when SCOPE_LEAGUE then League.unscoped.find_by(id: league_id)&.name || 'eine Liga'
    when SCOPE_COMPETITION
      [[age_group.presence, field_size_label].compact.join(' '),
       competition_group_labels,
       game_operation_label].reject(&:blank?).join(', ')
    else scope_kind.to_s
    end
  end

  # Zaehlt ein abgeschlossenes Spiel auf alle Sperren an, fuer die es zaehlt.
  #
  # Der Einstieg laeuft ueber die Sperren und nicht ueber die Spieler des
  # Spiels: Aktive Sperren mit Spielezaehler sind eine Handvoll Datensaetze,
  # waehrend die Aufstellung eines Spiels jedes Mal ueber die players-Tabelle
  # ginge. Ausserdem ist gerade der gesperrte Spieler NICHT in der Aufstellung.
  def self.count_closed_game!(game, user_id: nil)
    return 0 unless game&.match_record_closed?

    league = game.league
    team_ids = [game.home_team_id, game.guest_team_id].compact
    return 0 if league.blank? || team_ids.empty?

    date = game_date(game)
    # Ohne lesbares Spieldatum laesst sich nicht feststellen, ob das Spiel in
    # die Sperre fiel. Dann zaehlt es nicht: Die Sperre laeuft eher zu lang als
    # zu kurz.
    return 0 if date.blank?

    active.games_based.includes(:player).count do |suspension|
      suspension.count_game!(game, league: league, team_ids: team_ids, date: date, user_id: user_id)
    end
  end

  # `game_days.date` ist eine ZEICHENKETTE, keine Datumsspalte (wie
  # `games.game_number` und `leagues.season_id` auch). Ein Vergleich mit einem
  # Date wirft deshalb `comparison of Date with String failed`, statt einfach
  # falsch zu rechnen.
  def self.game_date(game)
    raw = game.game_day&.date
    return nil if raw.blank?
    return raw.to_date if raw.respond_to?(:to_date) && !raw.is_a?(String)

    begin
      Date.parse(raw.to_s)
    rescue ArgumentError, TypeError
      nil
    end
  end

  # Ein Spiel auf diese Sperre anrechnen. Gibt zurueck, ob gezaehlt wurde.
  def count_game!(game, league:, team_ids:, date:, user_id: nil)
    return false unless countable?(game, league, team_ids, date)

    counted = false
    with_lock do
      # Zweiter Blick unter der Sperre der Zeile: Zwei Spielberichte, die
      # gleichzeitig geschlossen werden, duerfen nicht beide dasselbe Spiel
      # zaehlen.
      unless Array(served_game_ids).include?(game.id)
        update!(games_served: games_served.to_i + 1,
                served_game_ids: Array(served_game_ids) + [game.id])
        counted = true
      end
    end

    player.lift_suspension!(self, user_id: user_id || created_by, reason: 'Sperre abgesessen') if served_out?
    counted
  end

  private

  def derive_scope_kind
    self.scope_kind ||= team_id.present? ? SCOPE_TEAM : SCOPE_ALL
  end

  def countable?(game, league, team_ids, date)
    return false unless games_based?
    return false unless active?
    return false if Array(served_game_ids).include?(game.id)
    return false unless window_covers?(date)

    team_ids.any? { |team_id| counts_for_team?(team_id, league) }
  end

  # Es zaehlen nur Spiele, fuer die der Spieler ohne die Sperre spielberechtigt
  # gewesen waere. Gelesen wird deshalb der Status, den die Lizenz OHNE Sperre
  # haette -- bei einer spielerweiten Sperre steht in der History `gesperrt`.
  def counts_for_team?(team_id, league)
    return false unless player.eligible_for_team?(team_id, season_id: league.season_id)
    return self.team_id.to_i == team_id.to_i if scope_kind == SCOPE_TEAM

    covers_league?(league)
  end

  def competition_covers?(league)
    return false unless season_id.blank? || season_id.to_s == league.season_id.to_s
    return false unless Array(competition_groups).include?(league.competition_group)
    return false unless dimension_matches?(age_group, league.effective_age_group)
    return false unless dimension_matches?(field_size, league.effective_field_size)

    # Spielbetriebs-Grenze. Bundesliga und Regionalliga sind beide "Herren
    # Grossfeld, Ligaspielbetrieb"; die SBK hat ihre Weisungsbefugnis aber nur
    # im eigenen Spielbetrieb. Ohne diese Pruefung haette eine Sperre der SBK FD
    # still auch die Ligen der Landesverbaende erfasst.
    #
    # Anders als bei Altersklasse und Feldgroesse zaehlt hier NICHT "leer gilt
    # als Treffer": Ein leerer Wert an der SPERRE heisst "alle Spielbetriebe"
    # (nur die Bundesadministration darf das setzen), ein leerer Wert an der
    # LIGA ist ein Datenfehler und darf keine fremde Sperre einfangen.
    game_operation_id.blank? || game_operation_id.to_i == league.game_operation_id.to_i
  end

  # Ein leerer Wert auf einer der beiden Seiten gilt als Treffer. Das ist die
  # sichere Richtung: An Playoff- und Endrundenligen bleiben Altersklasse und
  # Feldgroesse oft leer (Saison 17: 21 der 28 Luecken lagen bei cup/champ),
  # und ein gesperrter Spieler, der wegen eines leeren Feldes auflaufen darf,
  # waere der schwerere Fehler.
  def dimension_matches?(mine, theirs)
    mine.blank? || theirs.blank? || mine.to_s == theirs.to_s
  end

  def field_size_label
    case field_size
    when 'GF' then 'Großfeld'
    when 'KF' then 'Kleinfeld'
    else field_size.presence
    end
  end

  # Ohne Spielbetriebs-Grenze wird das ausdruecklich gesagt: Eine Sperre, die
  # in jedem Verband greift, darf nicht wie eine gewoehnliche aussehen.
  def game_operation_label
    return 'alle Spielbetriebe' if game_operation_id.blank?

    GameOperation.find_by(id: game_operation_id)&.name
  end

  def competition_group_labels
    Array(competition_groups).map { |g| self.class.competition_group_label(g) }.join(' und ')
  end

  def valid_until_after_valid_from
    return if valid_from.blank? || valid_until.blank?

    errors.add(:valid_until, 'muss nach dem Beginn liegen') if valid_until < valid_from
  end

  # Ohne Dauer waere die Sperre unbefristet, und aufheben koennte sie nur noch
  # jemand von Hand.
  def duration_given
    return if valid_until.present? || games_total.present?

    errors.add(:base, 'Eine Sperre braucht ein Enddatum oder eine Anzahl von Spielen.')
  end

  def scope_target_given
    case scope_kind
    when SCOPE_TEAM
      errors.add(:team_id, 'fehlt für eine Sperre auf eine Mannschaft') if team_id.blank?
    when SCOPE_LEAGUE
      errors.add(:league_id, 'fehlt für eine Sperre auf eine Liga') if league_id.blank?
    when SCOPE_COMPETITION
      if Array(competition_groups).empty?
        errors.add(:competition_groups, 'Mindestens ein Wettbewerb muss ausgewählt sein.')
      end
      unknown = Array(competition_groups) - League::COMPETITION_GROUPS
      errors.add(:competition_groups, "unbekannt: #{unknown.join(', ')}") if unknown.any?
    end
  end
end
