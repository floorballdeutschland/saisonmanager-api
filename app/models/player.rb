class Player < ApplicationRecord
  include PlayerUnmerging
  include PlayerLicenseIds
  include PlayerGfRoles
  include PlayerGfLicenseRequests
  include PlayerLicenseCopies

  has_paper_trail

  belongs_to :created_at_user, class_name: 'User', optional: true
  belongs_to :updated_at_user, class_name: 'User', optional: true

  # Auch archivierte Nachweise gehen mit: Wird ein Spielerprofil wirklich
  # geloescht (und nicht nur deaktiviert), soll nichts von der Person
  # zurueckbleiben. Das Archiv sichert die Belegbarkeit gegen das Ersetzen und
  # Loeschen einzelner Dokumente, nicht gegen das Loeschen der Person.
  has_many :license_documents, dependent: :destroy
  has_many :suspensions, class_name: 'PlayerSuspension', dependent: :destroy

  validates :nation_id, presence: true
  validate :nation_id_is_positive, if: -> { nation_id.present? }
  validates :email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true

  # Führende und nachgestellte Leerzeichen verhindern das exakte Matching bei
  # Transfer/Freigabe (api#496) — am Bildschirm ist ein Leerzeichen am Namensende
  # unsichtbar, der Vergleich schlägt aber fehl. Neu angelegte und geänderte
  # Profile sind damit sauber; den Bestand zieht `trim_player_names.rake`
  # einmalig nach.
  before_validation :strip_names

  # Randleerzeichen in Namen (api#496). Die beiden Bereiche gehören zusammen:
  # `with_exact_name` muss genau den Rand ignorieren, den #strip_names beim
  # Speichern entfernt, sonst findet die Suche einen Teil des Altbestands
  # weiterhin nicht.
  #
  # Postgres `TRIM(x)` ist `btrim(x, ' ')` und kennt ausschließlich das
  # Leerzeichen, `String#strip` räumt zusätzlich Tabulator, Zeilenumbruch,
  # Wagenrücklauf, Zeilen- und Seitenvorschub weg. Ein Name mit Tabulator am
  # Ende (CSV-/Excel-Import) wäre mit `TRIM` weder auffindbar noch würde
  # `players:report_untrimmed_names` ihn melden — der Bericht meldete 0, und der
  # Fehler bliebe. Deshalb `BTRIM` mit derselben Zeichenmenge auf beiden Seiten.
  #
  # Nicht abgedeckt bleibt das geschützte Leerzeichen (U+00A0) aus Word/Excel:
  # `String#strip` entfernt es ebenfalls nicht, es hier wegzuräumen brächte die
  # beiden Seiten wieder auseinander.
  SQL_NAME_PADDING = "E' \\t\\n\\x0B\\f\\r'".freeze

  # Exakter Treffer auf Vorname, Nachname und Geburtsdatum; Groß-/Kleinschreibung
  # und Randleerzeichen auf beiden Seiten des Vergleichs ignoriert.
  scope :with_exact_name, lambda { |first_name, last_name, birthdate|
    where("LOWER(BTRIM(first_name, #{SQL_NAME_PADDING})) = ? AND " \
          "LOWER(BTRIM(last_name, #{SQL_NAME_PADDING})) = ? AND birthdate = ?",
          first_name.to_s.strip.downcase, last_name.to_s.strip.downcase, birthdate)
  }

  # Profile, deren Name am Rand Leerzeichen trägt. Grundlage von
  # `players:report_untrimmed_names` und `players:trim_names`.
  scope :with_padded_name, lambda {
    where("first_name <> BTRIM(first_name, #{SQL_NAME_PADDING}) OR " \
          "last_name <> BTRIM(last_name, #{SQL_NAME_PADDING})")
  }

  # wo kommt das her?
  # attr_accessor :hash, :prefix

  scope :active, -> { where(deactivated_at: nil) }

  # Profile, deren Name in der oeffentlichen Ausgabe maskiert wird. Siehe
  # PublicPlayerNames.
  scope :public_last_name_hidden, -> { where.not(public_last_name_hidden_at: nil) }

  def meta_hash
    attributes.with_indifferent_access.slice(:id, :last_name, :first_name, :birthdate, :gender, :security_id, :deactivated_at)
  end

  def search_hash
    club_id = clubs&.first&.dig('club_id')
    {
      id:,
      last_name:,
      first_name:,
      birthdate:,
      gender:,
      club_id:,
      # Damit die Suche kennzeichnen kann, dass der Verein dieses Profil aus seiner
      # aktiven Liste genommen hat. Seit api#472 ist es trotzdem auffindbar und
      # transferierbar, also braucht der Treffer diesen Hinweis.
      deactivated_at:
    }
  end

  def full_hash(with_licenses = false, only_current_licenses = false, license_with_titles = false)
    p = {
      id:,
      last_name:,
      first_name:,
      birthdate:,
      gender:,
      nation_id:,
      nation_string:,
      clubs:,
      security_id:,
      email:,
      deactivated_at:,
      deactivation_reason:,
      # Die Maske der Spielerverwaltung zeigt daran den Hinweis und den
      # Gegenknopf. Der Name im selben Hash bleibt der echte: Maskiert wird die
      # Spiel- und Statistikausgabe, nicht die Verwaltung (PublicPlayerNames).
      public_last_name_hidden_at:,
      public_last_name_hidden_reason:
    }

    if with_licenses
      # licenses ist bei Spielern ohne jede Lizenz NULL – ohne Fallback lief das
      # anschliessende map! auf nil und die Spieler-Detailansicht im Admin
      # antwortete mit 500 (Sentry SAISONMANAGER-19).
      p[:licenses] = if only_current_licenses
                       # Die Schwelle einmal lesen, nicht je Lizenz: Setting.current_min_team
                       # kostet 0,93 ms (Messung auf Produktion, siehe Setting.current).
                       # Mal die Zahl der Lizenzen wird daraus der Posten, der die
                       # Lizenzliste des Verbandes ausgebremst hat — ein Spieler mit 41
                       # Lizenzen brauchte so 37 ms statt 0,02 ms fuer diesen Block.
                       min_team_id = Setting.current_min_team
                       (licenses || []).select { |l| l['team_id'].to_i >= min_team_id }
                     else
                       licenses || []
                     end

      if license_with_titles
        # Einmal lesen statt je Lizenz, aus demselben Grund wie current_min_team oben.
        current_season_id = Setting.current_season_id.to_s

        p[:licenses].map! do |lic|
          lic['history']&.map! do |lh|
            lh[:created_by_name] = User.find_by(id: lh['created_by'])&.full_with_username
            lh[:license_status] = License::NAMES[lh['license_status_id'].to_i]

            lh
          end

          # Dieselbe Regel, die der Endpunkt anwendet (License.deletable?), damit der
          # Knopf gar nicht erst erscheint, wo handle_license_request gleich ablehnen
          # würde.
          lic[:delete_allowed] = License.deletable?(lic, current_season_id)
          lic[:reset_allowed] = License.resettable?(lic, current_season_id)

          team = Team.find_by(id: lic['team_id'])
          lic[:team] = team&.full_hash
          lic[:league] = team&.league&.full_hash

          lic
        end
      end
    end

    p
  end

  def some_hash(hash_type = :full, with_licenses = false, only_current_licenses = false)
    case hash_type
    when :full
      full_hash(with_licenses, only_current_licenses)
    when :short
      full_hash(with_licenses, only_current_licenses).select do |k, _v|
        %i[id first_name last_name birthdate].include? k
      end
    else
      {}
    end
  end

  def admin_players_clubs
    {
      club_id:
    }
  end

  # Sagt Abnehmern der Statistik, ob sie die Person namentlich zeigen duerfen,
  # ohne dass das Feld Geburtsdatum herausgeht (siehe PlayersController#stats).
  #
  # Bewusst nur zwei Zustaende: false heisst "minderjaehrig ODER Geburtsdatum
  # unbekannt". Ein eigenes "minderjaehrig" wuerde das Merkmal fuer den ganzen,
  # frei durchzaehlbaren Spielerbestand herausgeben, und kein Abnehmer braucht
  # mehr als "darf genannt werden". Ein Profil mit ausgeblendetem Nachnamen
  # (PublicPlayerNames) ist ebenfalls false: Wer nicht mehr auffindbar sein
  # will, gehoert nicht in fremde Ranglisten.
  #
  # Stichtag ist der JAHRGANG, nicht der Geburtstag: true erst ab dem 1. Januar
  # des Jahres, in dem jemand 19 wird. Ein tagesgenauer Wechsel verriete das
  # volle Geburtsdatum, denn wer alle IDs taeglich abfragt, sieht den Tag, an dem
  # false zu true wird. So springen alle eines Jahrgangs am selben Tag um, und
  # herleitbar ist hoechstens der Jahrgang, der ueber die Altersklassen ohnehin
  # weitgehend oeffentlich ist. Bis zu ein Jahr zu spaet true zu melden ist
  # gewollt, false heisst nur "nicht bestaetigt".
  #
  # Live berechnet und nie in den Stats-Cache legen: Der Langzeit-Cache haelt
  # eine Woche, ein ausgeblendeter Nachname bliebe sonst so lange true. Das
  # Jahr wird in Deutschland bestimmt, der Server laeuft auf UTC.
  def public_adult?
    return false if birthdate.blank? || public_last_name_hidden_at.present?

    birthdate.year <= Time.find_zone!('Europe/Berlin').today.year - 19
  end

  # Setting.current, nicht Setting.first: full_hash nimmt nation_string in JEDE
  # Zeile auf, und Setting.first ist eine ungepufferte Abfrage. In der
  # Lizenzliste des Verbandes lief sie damit einmal je Lizenzzeile.
  def nation_string
    Setting.current['nations']&.dig(nation_id.to_s, 'name')
  end

  def created_by_string
    created_at_user.user_name if created_at_user.present?
  end

  def updated_by_string
    updated_at_user.user_name if updated_at_user.present?
  end

  def main_license_hash(season_id, deadline = Date.today, extra_licenses: [], exempt_team_ids: nil)
    # player clubs
    club_names = valid_clubs(deadline).map do |club_item|
      club = Club.find_by_id(club_item['club_id'])
      club ? club.name : 'CLUB(FEHLER)'
    end

    club_ids = valid_clubs(deadline).map do |club_item|
      club = Club.find_by_id(club_item['club_id'])
      club ? club.id : nil
    end.compact

    season_licenses = billable_licenses(season_id, extra_licenses:, exempt_team_ids:)
    if season_licenses
      sorted_licenses = season_licenses.map! do |x|
        x['sorting'] = League.class_rank(x['league_class_id'])
        x
      end
    end
    license = select_license sorted_licenses if sorted_licenses

    p = create_license_hash(license, sorted_licenses, club_names, club_ids, deadline)
    p.merge(other_license_count: (sorted_licenses || []).count - 1) if p
  end

  def secondary_license_hash(season_id, deadline = Date.today, extra_licenses: [], exempt_team_ids: nil)
    # player clubs
    club_names = valid_clubs(deadline).map do |club_item|
      club = Club.find_by_id(club_item['club_id'])
      club ? club.name : 'CLUB(FEHLER)'
    end

    club_ids = valid_clubs(deadline).map do |club_item|
      club = Club.find_by_id(club_item['club_id'])
      club ? club.id : nil
    end.compact

    season_licenses = billable_licenses(season_id, extra_licenses:, exempt_team_ids:)
    if season_licenses
      sorted_licenses = season_licenses.map! do |x|
        x['sorting'] = League.class_rank(x['league_class_id'])
        x
      end
    end
    licenses = other_licenses sorted_licenses if sorted_licenses

    if sorted_licenses
      licenses.map do |license|
        create_license_hash(license, sorted_licenses, club_names, club_ids, deadline)
      end
    end
  end

  # Lizenzen dieses Spielers in kostenfreien Ligen (#1005), als Zeilen wie die
  # der Abrechnung. Sie fehlen in main_license_hash und secondary_license_hash
  # und landen stattdessen hier, damit die Abrechnung zeigen kann, was nicht
  # berechnet wurde. `exempt_team_ids`: Team-IDs kostenfreier Ligen
  # (League.license_fee_exempt_team_leagues).
  def fee_exempt_license_hashes(season_id, exempt_team_ids, deadline = Date.today, extra_licenses: [])
    return [] if exempt_team_ids.blank?

    exempt = Array(billable_licenses(season_id, extra_licenses:))
             .select { |l| exempt_team_ids.include?(l['team_id'].to_i) }
    return [] if exempt.empty?

    clubs = valid_clubs(deadline).filter_map { |item| Club.find_by_id(item['club_id']) }
    club_names = clubs.map(&:name)
    club_ids = clubs.map(&:id)
    exempt.map { |license| create_license_hash(license, exempt, club_names, club_ids, deadline) }
  end

  def create_license_hash(license, sorted_licenses, club_names, club_ids, deadline)
    p = HashWithIndifferentAccess.new({
                                        id:,
                                        last_name:,
                                        first_name:,
                                        birthdate:,
                                        gender:,
                                        license_hash: sorted_licenses,
                                        license: license.to_json.to_s,
                                        clubs: club_names.to_json,
                                        club_ids: club_ids.to_json
                                      })

    valid_home_club = home_club(deadline)
    if valid_home_club
      p.merge!(home_club_id: valid_home_club.id,
               home_club: valid_home_club.name,
               home_club_operation: valid_home_club.home_game_operation&.name,
               home_club_state: valid_home_club.state)
    end

    if license
      p.merge!(team_id: license['team_id'],
               license_id: license['id'],
               merged_from_id: license[LicenseFeeCalculation::MERGED_FROM_KEY],
               league_class_id: license['league_class_id'],
               history: license['history'],
               league_class: Setting.league_class(license['league_class_id']),
               league_category_id: license['league_category_id'],
               league_category: (license['league_category_id'].present? ? Setting.league_category(license['league_category_id']) : 'x'))
    end

    team = Team.find_by_id license['team_id'] if license
    team_clubs = team.all_clubs if team
    if team_clubs.present?
      p.merge!(license_clubs: team_clubs.to_json, license_club: '', league_id: team.league_id)

      # Abrechnender Verein. Bei Spielgemeinschaften (festgelegt 11.11.2026):
      #   1. der Heimatverein, wenn er Verein der SG ist,
      #   2. sonst der SG-Verein, bei dem der Spieler eine Freigabe hat,
      #   3. ohne Bezug zur SG der erste Verein des Teams (Datenfehler).
      # Bis 2.6.1 stand hier `p[:license_hash_id]`, ein Schluessel, den es nie
      # gab. Regel 1 griff deshalb nie, und mit einem zusaetzlichen Eintrag beim
      # SG-Partner landete die Lizenz dort.
      if team_clubs.map(&:id).include? p[:home_club_id]
        p[:license_club] = p[:home_club]
        p[:license_club_state] = p[:home_club_state]
      elsif (team_clubs.map(&:id) & club_ids).size > 0
        club = Club.find_by_id (team_clubs.map(&:id) & club_ids).first
        p[:license_club] = club ? club.name : 'FEHLER (LC)'
        p[:license_club_state] = club ? club.state : 'FEHLER (LCS)'
      else
        # check which club should be choosen
        club = Club.find_by_id team_clubs.first.id
        p[:license_club] = club ? club.name : 'FEHLER (LCA)'
        p[:license_club_state] = club ? club.state : 'FEHLER (LCSA)'
      end
    end

    p
  end

  def valid_clubs(deadline)
    return [] unless clubs

    # Strukturell kaputte Eintraege (kein Objekt) zaehlen nicht als Mitgliedschaft. Ohne
    # den Riegel bricht jeder Leser darueber ab, und seit home_club_entry DIE Quelle fuer
    # den Heimatverein ist, gehoert er hierher statt in jeden Aufrufer einzeln.
    clubs.reject { |l| !l.is_a?(Hash) || valid_time?(self.class.effective_valid_until(l), deadline) }
  end

  def home_club(deadline)
    entry = home_club_entry(deadline)
    Club.find_by_id entry['club_id'] if entry
  end

  # Der clubs-Eintrag, der den aktuellen Heimatverein traegt — die eine Quelle fuer
  # jeden Leser, der wissen muss, aus welchem Verein eine Person gerade kommt.
  #
  # Es gab davon zwei, und sie widersprachen sich. `home_club` las den LETZTEN
  # gueltigen Heimat-Eintrag, `Admin::TransferRequestsController` suchte mit
  # `clubs.find { |c| c['home_club'] == true && c['valid_until'].nil? }` den ERSTEN.
  # Bei 238 Profilen im Bestand (Stand 18.08.2026) sind zwei Heimat-Eintraege offen,
  # und dort meinten die beiden verschiedene Vereine: Die Oberflaeche zeigte den
  # einen, der Transferantrag ging zur Genehmigung an den anderen.
  #
  # Die alte Controller-Fassung wich in zwei weiteren Punkten ab, beide zum Nachteil:
  #
  #   - `== true` statt Boolean-Cast. In Altdaten steht das Flag als String; ein
  #     solcher Eintrag galt dem Controller nicht als Heimat, und der Antrag scheiterte
  #     mit "Spieler hat keinen aktiven Heimverein", obwohl `home_club` einen findet.
  #   - `valid_until.nil?` statt Stichtagsvergleich. Eine Heimat-Zugehoerigkeit mit
  #     einem Ende in der Zukunft gilt heute noch; der Controller zaehlte sie nicht.
  #
  # Unter mehreren gueltigen Eintraegen gewinnt zuerst der noch LAUFENDE und erst danach
  # der zuletzt begonnene. Der Stichtagsvergleich in `valid_time?` ist tagesgenau, ein
  # heute beendeter Eintrag gilt hier also bis Mitternacht weiter. Solange `.last` allein
  # entschied, fiel das nicht auf: Wer eine Zugehoerigkeit beendet, beendet die aeltere,
  # und der juengste Eintrag war ohnehin der laufende. Seit die Zusammenlegung ihren
  # Heimatverein nach Beleg statt nach Datum waehlt (siehe `_close_surplus_home_clubs`),
  # kann der behaltene der AELTERE der beiden sein. Ohne diesen Vorrang naennte jeder
  # Leser bis Mitternacht weiter den gerade geschlossenen: Die Oberflaeche zeigte den
  # falschen Verein, und ein noch am selben Tag gestellter Transferantrag ginge ueber
  # `former_club_id` an den falschen Landesverband -- genau der Widerspruch, gegen den
  # diese Methode eingefuehrt wurde.
  def home_club_entry(deadline = Date.current)
    gueltig = home_club_hash(deadline)
    return nil if gueltig.blank?

    laufend = gueltig.reject { |c| _endet_bis_zum_stichtag?(c['valid_until'], deadline) }
    (laufend.presence || gueltig).last
  end

  # Heimat-Zugehörigkeiten, die am Stichtag noch gelten.
  #
  # Boolean-Cast statt Truthy-Prüfung: In Altdaten liegt das Flag auch als String,
  # und `'false'` wie `'f'` sind truthy. Ein Zweitspielrecht mit einem solchen Wert
  # zählte damit als Heimat und bestimmte über `home_club` den zuständigen
  # Spielbetrieb — in beide Richtungen falsch: Es verschaffte dem Gastverband
  # Zuständigkeit und nahm sie dem echten Heimatverband.
  def home_club_hash(deadline)
    return unless clubs

    # valid_clubs hat mit demselben Praedikat bereits gefiltert; ein zweiter
    # valid_time?-Aufruf waere tot und wuerde den Melde-Pfad doppelt anstossen.
    valid_clubs(deadline).reject { |l| !ActiveModel::Type::Boolean.new.cast(l['home_club']) }
  end

  def current_licenses(sid = Setting.current_season_id)
    current_licenses_meta(Team.teams_by_season(sid))
  end

  def current_licenses_meta(teams)
    if licenses
      result = licenses.reject do |l|
        !teams.map(&:id).map(&:to_s).include?(l['team_id'].to_s)
      end
    end
    if result
      result.map do |x|
        x['sorting'] = League.class_rank(x['league_class_id'])
        x
      end
    end
  end

  def licenses_by_team(team_id)
    license_for_team(team_id)
  end

  def current_license_status(license)
    # Ueber LicenseEffectiveStatus: Ein Verlaufseintrag ohne `created_at` --
    # im Altbestand vorhanden -- liess den Vergleich frueher mit „comparison of
    # NilClass with String failed" auffliegen, eine 500 in der
    # Antragsuebersicht des Vereins. Seit #725 zaehlt ausserdem der Zeitpunkt
    # statt des Textes.
    status = LicenseEffectiveStatus.current_entry(license)
    return unless status

    status[:created_by_name] = User.find_by(id: status['created_by'])&.full_with_username
    status[:license_status] = License::NAMES[status['license_status_id'].to_i]

    status
  end

  def license_status_by_team(team_id)
    l = licenses_by_team(team_id)

    current_license_status(l) if l.present?
  end

  def transfer(new_club_id, user_id)
    # Siehe TransferRequest#normalize_player_collections!: clubs steht bei
    # einem Teil des Altbestands auf NULL, und map!/<< unten arbeiten direkt
    # auf dem Attribut. Der einzige Aufrufer (TransferRequest#execute_transfer!)
    # normalisiert bereits -- die Zeile sichert die Modellgrenze, damit der
    # naechste Aufrufer sie nicht erneut braucht.
    self.clubs ||= []
    player_clubs = clubs
    # Derselbe Leser wie ueberall sonst, statt einer dritten eigenen Auslegung.
    old_club = home_club_entry&.dig('club_id')

    player_clubs.map! do |c|
      # Jede noch gueltige Zugehoerigkeit wird geschlossen, Heimat wie Zweitspielrecht:
      # Wer den Verein wechselt, nimmt keine der alten mit.
      #
      # Die fruehere Bedingung lautete `c['valid_until'].nil? || c['valid_until'] > Time.now`.
      # Fuer lesbare Daten war sie richtig — ActiveSupport patcht `Time#<=>`, sodass der
      # String-gegen-Time-Vergleich koerziert. Bei einem unlesbaren valid_until warf sie
      # aber `ArgumentError: comparison of String with Time failed`, und der Vereinswechsel
      # brach ab. Ueber valid_time? ist dieser Fall jetzt abgedeckt.
      if c.is_a?(Hash) && !valid_time?(self.class.effective_valid_until(c), Date.current)
        c['valid_until'] = Time.now
        c['valid_set_by'] = user_id
      end

      c
    end

    # set new home club
    player_clubs << {
      'club_id' => new_club_id,
      'home_club' => true,
      'created_at' => Time.now,
      'created_by' => user_id
    }

    Transfer.create({
                      created_by: user_id,
                      former_club_id: old_club,
                      new_club_id:,
                      player_id: id,
                      season_id: Setting.current_season_id
                    })

    clear_deactivation

    save!(validate: false)
  end

  # Kaputter SQL-Default, der versehentlich als String in security_id landete.
  PLACEHOLDER_SECURITY_ID = 'uuid_generate_v4()'.freeze

  # Vermerk am behaltenen Heimatverein einer Zusammenlegung: nach welcher Regel er
  # feststand. Siehe `_close_surplus_home_clubs`.
  HOME_CLUB_DECIDED_BY = 'home_club_decided_by'.freeze
  DECIDED_BY_LICENSE = 'lizenzbeleg'.freeze
  DECIDED_BY_DATE = 'anlagedatum'.freeze
  DECIDED_BY_RELEASE = 'freigabe'.freeze

  # Führt die Secondary (self) in den Master zusammen und deaktiviert self.
  # Gibt die Liste der Verknüpfungen zurück, die wegen Unique-Index-Kollision
  # NICHT auf den Master umgehängt werden konnten und am (deaktivierten)
  # Secondary-Datensatz verbleiben – der Aufrufer muss diese sichtbar machen.
  def merge_into!(master, user_id)
    raise ArgumentError, 'Master und Secondary dürfen nicht identisch sein' if id == master.id
    raise ArgumentError, 'Secondary ist bereits zusammengeführt' if merged_into_id.present?
    raise ArgumentError, 'Master ist bereits zusammengeführt' if master.merged_into_id.present?
    raise ArgumentError, 'Beide Spieler kommen im selben Spiel vor' if _shares_game_with?(master)

    skipped_associations = []
    LicenseMergeMode.run do
      ActiveRecord::Base.transaction do
        # Beide Profile sperren (api#1065): Beide Lizenz-Arrays werden als Ganzes
        # geschrieben, eine gleichzeitige Erteilung ginge sonst still verloren.
        # Reihenfolge nach ID, damit zwei gegenläufige Merges sich nicht verklemmen.
        [self, master].sort_by(&:id).each(&:lock!)
        _merge_into_locked!(master, user_id, skipped_associations)
      end
    end
    skipped_associations
  end

  def _merge_into_locked!(master, user_id, skipped_associations)
    %w[first_name last_name birthdate gender nation_id email].each do |field|
      master[field] = self[field] if master[field].blank? && self[field].present?
    end
    # Eine echte security_id des Secondary schlägt einen Platzhalter des Masters,
    # auch wenn der Master (kleinste ID) bestehen bleibt.
    if _blank_security_id?(master.security_id) && !_blank_security_id?(security_id)
      master.security_id = security_id
    end

    # deep_dup: die zusammengeführten Einträge landen auf dem Master; das
    # anschließende deactivate! mutiert die Clubs/Lizenzen der Secondary und
    # darf die Master-Kopien nicht mit anfassen.
    #
    # Lizenzen zuerst: Stehen nach dem Zusammenfuehren zwei Heimatvereine offen,
    # entscheidet die zuletzt erteilte Lizenz, welcher davon bleibt (siehe
    # `_close_surplus_home_clubs`). Dafuer muss der gemeinsame Lizenzbestand beider
    # Profile schon stehen -- die entscheidende Lizenz kann von jedem der beiden
    # kommen.
    gf_id_map = _merged_license_id_map(licenses, master.licenses)
    master.licenses = _merge_licenses(licenses, master.licenses)
    _remap_copy_sources!(master.licenses, gf_id_map)
    master.clubs = _merge_clubs(clubs, master.clubs, user_id, master.licenses,
                                release_club_ids: -> { _approved_release_club_ids(master) })
    master.save!(validate: false)
    _move_gf_pairs!(master, gf_id_map, user_id)
    _move_gf_license_requests!(master, gf_id_map, user_id)

    _rewrite_player_game_references(master.id)
    skipped_associations.concat(_repoint_player_associations(master.id))

    self.merged_into_id = master.id
    # Beim Merge sind die Nebenwirkungen richtig: Zugehoerigkeiten und Lizenzen
    # liegen jetzt am Master (siehe _merge_clubs/_merge_licenses), und die Dublette
    # darf nirgends mehr als aktives Mitglied oder Lizenznehmer auftauchen. Die
    # regulaere Deaktivierung ruehrt beides bewusst nicht mehr an, deshalb steht das
    # hier explizit.
    _void_memberships_and_licenses!(user_id, reason: MERGE_REASON)
    deactivate!(user_id, reason: MERGE_REASON)

    MergeLog.record!(
      object_type: 'player',
      master_id: master.id, master_label: "#{master.last_name}, #{master.first_name}",
      merged_id: id, merged_label: "#{last_name}, #{first_name}",
      user_id: user_id
    )
  end
  private :_merge_into_locked!

  # Öffentliche Vorab-Prüfung für Merge-Anträge: kommen beide Spieler gemeinsam
  # in einer Aufstellung vor, sind es sicher zwei verschiedene Personen.
  def shares_game_with?(other)
    _shares_game_with?(other)
  end

  # Einheitlicher Helper für License-History-Mutationen.
  # Garantiert, dass season_id, created_by und created_at immer vorhanden sind,
  # um History-Inkonsistenzen (Bonner-Vorfall-Klasse) zu vermeiden.
  def append_license_history(license, status:, user_id:, reason: nil)
    license['history'] ||= []
    license['history'] << {
      'license_status_id' => status,
      'created_at' => Time.current.iso8601,
      'created_by' => user_id,
      'reason' => reason
    }.compact
  end

  # --- Erst-/Zweitlizenz im Ligenwettbewerb GF-Erwachsene ---------------------
  #
  # Regeln, Paar und Abgleich: PlayerGfRoles (api#891). An der Lizenz stehen
  #   gf_role:         'erstlizenz' | 'zweitlizenz' | nicht gesetzt
  #   gf_role_history: [{ gf_role, source, created_by, created_at }]

  # Aktive Lizenz-Einträge desselben Ligenwettbewerbs GF-Erwachsene (gleiche
  # Saison, gleiches female-Flag), ohne den übergebenen Eintrag selbst und ohne
  # Kopien aus Vorrunden.
  def gf_competition_licenses(license, league)
    (licenses || []).select do |l|
      next false if l['id'] == license['id']
      next false unless l['season_id'].to_s == license['season_id'].to_s
      next false if gf_copy?(l)

      # Aktueller Status, Sperre eingeschlossen, und ueber den Zeitpunkt statt
      # als Text (#725).
      next false unless License::ACTIVE_STATUSES.include?(LicenseEffectiveStatus.current_status_id(l))

      other_league = gf_league_of(l)
      other_league.present? && other_league.gf_league_competition? && other_league.female == league.female
    end
  end

  # Fenster um deactivated_at, in dem ein valid_until noch zu dieser Deaktivierung
  # gehört. Bis api#472 schrieb deactivate! beides im selben Aufruf, wenige
  # Anweisungen auseinander; die Spanne deckt allein die Rundung der
  # JSONB-Serialisierung ab. Sie kann naturgemäß nicht unterscheiden, ob im selben
  # Moment auch ein Transfer lief – eine engere Schranke gibt es ohne eigenen Marker
  # am Eintrag nicht. Fuer neue Deaktivierungen ist beides gegenstandslos: sie
  # ruehren die Zugehoerigkeiten nicht an.
  DEACTIVATION_CLOSE_WINDOW = 1.second

  # Schlüssel im clubs-Eintrag, unter dem deactivate! bis api#472 die Befristung
  # sicherte, die es selbst überschrieb. Nur gesetzt, wenn es überhaupt eine gab, und
  # von reset_deactivation_side_effects! wieder entfernt – bei Profilen, die vor
  # seiner Einführung deaktiviert wurden, fehlt er, dort bleibt es beim bisherigen
  # Verhalten (Befristung entfällt). Neue Deaktivierungen schreiben ihn nicht mehr.
  VALID_BEFORE_DEACTIVATION = 'valid_before_deactivation'.freeze

  # Freigaben gelten bis zum Saisonwechsel (api#1062). Formal enden sie laut
  # SPO § 2 am 31.07., gespeichert wird deshalb weiter dieses Datum als
  # `valid_until`. Der Saisonwechsel wird aber von Hand ausgeführt, mal vor,
  # mal nach dem 31.07. Darum trägt die Freigabe zusätzlich ihre Saison und das
  # formale Ende:
  #
  #   - Solange ihre Saison noch läuft und `valid_until` unverändert das formale
  #     Ende ist, gilt sie auch über den 31.07. hinaus (siehe
  #     `effective_valid_until`).
  #   - Der Saisonwechsel beendet sie mit dem Zeitpunkt des Wechsels
  #     (ReleaseSeasonSwitch), auch wenn er vor dem 31.07. liegt.
  #   - Jedes vorzeitige Ende (Widerruf, Transfer, Deaktivierung) überschreibt
  #     `valid_until` und weicht damit vom formalen Ende ab. Die Verlängerung
  #     greift dann nicht mehr, ohne dass die schreibenden Stellen davon wissen
  #     müssen. Stellt eine Rücknahme der Deaktivierung das formale Ende wieder
  #     her, gilt die Freigabe wieder bis zum Wechsel.
  RELEASE_SEASON_KEY = 'release_season_id'.freeze
  RELEASE_FORMAL_END_KEY = 'formal_valid_until'.freeze

  # Das Ende, nach dem Leser eine Zugehörigkeit beurteilen: nil (= läuft), wenn
  # eine Freigabe bis zum Saisonwechsel weiterläuft, sonst `valid_until` wie
  # gespeichert. Für Einträge ohne Saisonbezug (Heimat, Altbestand) ändert sich
  # nichts.
  def self.effective_valid_until(entry)
    return nil unless entry.is_a?(Hash)

    valid_until = entry['valid_until'] || entry[:valid_until]
    return nil if valid_until.present? && runs_until_season_switch?(entry)

    valid_until
  end

  def self.runs_until_season_switch?(entry)
    return false unless entry.is_a?(Hash)

    season_id = entry[RELEASE_SEASON_KEY] || entry[RELEASE_SEASON_KEY.to_sym]
    formal = entry[RELEASE_FORMAL_END_KEY] || entry[RELEASE_FORMAL_END_KEY.to_sym]
    valid_until = entry['valid_until'] || entry[:valid_until]
    return false if season_id.blank? || formal.blank? || valid_until.blank?
    return false if season_id.to_i < Setting.current_season_id.to_i

    # Sekundengenau: Die JSONB-Serialisierung rundet auf Millisekunden, ein
    # vorzeitiges Ende in derselben Sekunde wie das formale gibt es nicht.
    _membership_time(valid_until).to_i == _membership_time(formal).to_i
  rescue ArgumentError, TypeError
    false
  end

  def self._membership_time(value)
    value.respond_to?(:to_time) && !value.is_a?(String) ? value.to_time : Time.zone.parse(value.to_s)
  end

  # Läuft die Zugehörigkeit jetzt noch? Kein Ende, ein Ende in der Zukunft oder
  # eine Freigabe, die bis zum Saisonwechsel weiterläuft. Unlesbare Daten gelten
  # als abgelaufen, wie in `valid_time?`.
  def self.membership_running?(entry, now = Time.now)
    return false unless entry.is_a?(Hash)

    valid_until = effective_valid_until(entry)
    return true if valid_until.blank?

    _membership_time(valid_until) > now
  rescue ArgumentError, TypeError
    false
  end

  # Auswählbare Deaktivierungsgründe. Einzige Quelle für die Oberfläche und für
  # die Whitelist in PlayersController#deactivate; freie Gründe kommen zusätzlich
  # als "Sonstiges: …" durch. "Wechsel ins Ausland" deckt den internationalen
  # Transfer ab: Der Transfer selbst läuft über FD und IFF außerhalb dieses
  # Systems, die Deaktivierung nimmt den Spieler danach aus der Vereinsliste.
  DEACTIVATION_REASONS = ['Vereinsaustritt', 'Karriereende', 'Temporäre Pause', 'Wechsel ins Ausland'].freeze

  # Gründe, die nur im Altbestand stehen: "Deaktiviert" schrieben frühere
  # Fassungen ohne Auswahl. reactivate! muss sie weiterhin erkennen, die
  # Oberfläche bietet sie nicht an.
  LEGACY_DEACTIVATION_REASONS = ['Deaktiviert'].freeze

  # Wahr, wenn das Ende dieser Vereinszugehörigkeit auf die Deaktivierung dieses
  # Profils zurückgeht. Trifft nur noch auf den Bestand zu: seit api#472 schliesst
  # `deactivate!` keine Zugehoerigkeit mehr.
  #
  # Der Stempel valid_set_by allein genügt als Merkmal nicht: den setzt jede Stelle,
  # die eine Zugehörigkeit schließt oder befristet anlegt (Vereinswechsel,
  # Zweitspielrecht anlegen und ablaufen lassen), nicht nur deactivate!. Deaktiviert
  # später dieselbe Person, zählte ein reiner valid_set_by-Vergleich eine längst
  # abgelaufene Zugehörigkeit als "durch die Deaktivierung geschlossen" – der Verein
  # bekäme das Profil in seine Liste und beim Reaktivieren eine unbefristete
  # Mitgliedschaft zurück, die er nie hatte. Daher zusätzlich das Zeitfenster.
  #
  # Beidseitig, nicht nur nach unten: ein Zweitspielrecht, das NACH der Deaktivierung
  # angelegt wird (TransferRequest, PlayersController#add_additional_club), trägt ein
  # valid_until in der Zukunft und gehört ebenso wenig zur Deaktivierung.
  #
  # Zugehörigkeiten, die ohne valid_set_by geschlossen wurden (Altdaten, Backfills),
  # erfüllen die Bedingung bewusst nicht: sie bleiben ausgeblendet, wie vorher auch.
  def membership_closed_by_deactivation?(membership)
    # Strukturell kaputter Eintrag (kein Objekt): Der Altbestand enthaelt clubs-Eintraege,
    # die kein Hash sind. Ohne diesen Riegel bricht schon der Lesezugriff darunter mit
    # NoMethodError ab, und zwar nicht nur im Wartungslauf (der faengt es je Profil ab),
    # sondern auch in `reactivate!` und `Club#players(include_deactivated: true)` – dort
    # als 500er. Denselben Riegel haben `LicenseAccessScope#player_in_team_clubs?` und
    # `PlayersController#membership_grants_access?`.
    return false unless membership.is_a?(Hash)
    return false if deactivated_at.blank? || membership['valid_until'].blank?
    return false unless membership['valid_set_by'].present? && membership['valid_set_by'] == deactivated_by

    membership['valid_until'].to_time.between?(deactivated_at - DEACTIVATION_CLOSE_WINDOW,
                                               deactivated_at + DEACTIVATION_CLOSE_WINDOW)
  end

  # Die Deaktivierung ist eine Kennzeichnung fuer die Vereins- und
  # Mannschaftsansichten, kein Eingriff in die Stammdaten. Sie haelt das Profil aus
  # der Spielerliste des Vereins heraus (`Club#players` filtert auf `Player.active`)
  # und damit aus der Auswahl beim Lizenzantrag. Mehr nicht: Vereinszugehoerigkeit
  # und Lizenzen bleiben, wie sie sind.
  #
  # Bis api#472 schloss sie zusaetzlich JEDE noch gueltige Zugehoerigkeit und setzte
  # alle laufenden Lizenzen (APPROVED/REQUESTED) auf DELETED. Damit war der
  # haeufigste Anlass der schaedlichste: Beim Grund "Vereinsaustritt" verlor die
  # Person ihren Heimatverein und fiel gleichzeitig aus jeder Suche, weil
  # `global_search` und `Admin::TransferRequestsController#search_player` auf
  # `Player.active` filterten. Der aufnehmende Verein fand sie nicht mehr, und weil
  # Transferantrag und Direktzuweisung einen gueltigen Heimatverein verlangen, gab
  # es keinen Weg zurueck ausser einer Reaktivierung durch die SBK. Auf Produktion
  # traf das am 25.07.2026 drei Profile eines Vereins innerhalb von sechs Minuten,
  # dazu weitere in anderen Vereinen.
  #
  # Die offene Zugehoerigkeit ist dabei nicht Kosmetik, sondern das Mittel: Sie ist
  # es, die das Profil transferierbar haelt.
  def deactivate!(user_id, reason: nil)
    self.deactivated_at = Time.current
    self.deactivated_by = user_id
    self.deactivation_reason = reason
    save!(validate: false)
  end

  # Nimmt die Deaktivierung samt ihrer Nebenwirkungen im Bestand zurueck: die von
  # ihr geschlossenen Zugehoerigkeiten gehen wieder auf, die von ihr geschriebenen
  # DELETED-Eintraege verschwinden aus dem Lizenz-Verlauf. Fuer alles, was seit
  # api#472 deaktiviert wurde, sind beide Schritte ein No-op, weil es diese
  # Nebenwirkungen nicht mehr gibt.
  def reactivate!
    # Vor dem Loeschen der Kennzeichnung: beide Schritte lesen `deactivated_at` und
    # `deactivated_by`.
    self.licenses ||= []
    pop_deactivation_license_entries!
    reopen_memberships_closed_by_deactivation!(persist: false)

    self.deactivated_at = nil
    self.deactivated_by = nil
    save!(validate: false)
  end

  def public_last_name_hidden?
    public_last_name_hidden_at.present?
  end

  # Nimmt den Namen dieses Profils aus der oeffentlichen Spiel- und
  # Statistikausgabe (DSGVO-Loeschantrag, siehe PublicPlayerNames). Der
  # Datensatz behaelt Namen und Geburtsdatum: Ohne sie waere dieselbe Person
  # jederzeit ein zweites Mal anlegbar, und Sperren wie Lizenzhistorie haengen
  # daran.
  #
  # `validate: false` wie bei #deactivate!: Altbestand erfuellt die heutigen
  # Validierungen nicht durchgaengig (etwa nation_id), und daran darf ein
  # Betroffenenantrag nicht scheitern.
  def hide_public_last_name!(user_id, reason: nil)
    self.public_last_name_hidden_at = Time.current
    self.public_last_name_hidden_by = user_id
    self.public_last_name_hidden_reason = reason.presence
    save!(validate: false)
    PublicPlayerNames.flush_for!(self)
  end

  # Umkehrbar, und das ist Absicht: Ein Widerruf oder eine Rueckkehr in den
  # Spielbetrieb laesst sich sonst nur ueber einen Datenlauf abbilden.
  #
  # Vermerk und setzendes Konto bleiben stehen. Sie beschreiben den Antrag, auf
  # den hin anonymisiert wurde, und der hat auch nach der Ruecknahme
  # stattgefunden: Nach Art. 5 Abs. 2 DSGVO muss der Verband belegen koennen,
  # dass und warum er einem Betroffenenantrag gefolgt ist. Sie zu ueberschreiben
  # hiesse, den Beleg mit der Ruecknahme zu loeschen. Sichtbar sind sie nur am
  # anonymisierten Profil, ein erneutes Setzen ueberschreibt sie mit dem neuen
  # Vorgang.
  def show_public_last_name!(_user_id)
    self.public_last_name_hidden_at = nil
    save!(validate: false)
    PublicPlayerNames.flush_for!(self)
  end

  # Oeffnet die Vereinszugehoerigkeiten, die eine Deaktivierung vor api#472
  # geschlossen hat. Fuer alles, was danach deaktiviert wurde, ein No-op:
  # `membership_closed_by_deactivation?` verlangt Stempel UND Zeitfenster der
  # Deaktivierung, und geschlossen wird seither keine Zugehoerigkeit mehr.
  #
  # Laesst Kennzeichnung und Lizenzen unangetastet, und das ist der Punkt: Dass der
  # Verein das Profil aus seiner Liste genommen hat, ist seine Entscheidung, und die
  # damals ungueltig gesetzten Lizenzen bleiben ungueltig. Zurueckzunehmen ist
  # allein die geschlossene Zugehoerigkeit, denn sie hat das Profil untransferierbar
  # gemacht. So heilt `rake players:reopen_memberships_after_deactivation` den
  # Bestand.
  #
  # `persist: false` ueberlaesst das Speichern dem Aufrufer (`reactivate!` raeumt im
  # selben Schreibvorgang auch die Kennzeichnung ab).
  #
  # Rueckgabe: ob eine Zugehoerigkeit geoeffnet wurde.
  def reopen_memberships_closed_by_deactivation!(persist: true)
    self.clubs ||= []

    targets = memberships_reopenable
    targets.each { |c| restore_membership_validity(c) }

    save!(validate: false) if persist && targets.any?
    targets.any?
  end

  # Die Zugehoerigkeiten, die `reopen_memberships_closed_by_deactivation!` oeffnen wuerde.
  # Eigene Methode, damit der Wartungslauf im Dry-Run genau das zaehlt, was er spaeter auch
  # tut, statt der blossen Kandidaten.
  #
  # Der frühere reine valid_set_by-Vergleich öffnete auch ein Zweitspielrecht wieder, das
  # lange vor der Deaktivierung abgelaufen war; dagegen steht das Zeitfenster in
  # `membership_closed_by_deactivation?`.
  #
  # Ein Heimatverein kommt zusaetzlich nur infrage, solange keiner offen ist. Das
  # Erkennungsmerkmal (valid_set_by == deactivated_by, valid_until im Sekundenfenster um
  # deactivated_at) trifft naemlich auch eine Zugehoerigkeit, die dieselbe Person
  # unmittelbar zuvor per Transfer regulaer geschlossen hat. Ohne den Riegel haette das
  # Profil danach zwei offene Heimatvereine – und die beiden Leser widersprechen sich:
  # `Player#home_club` nimmt den letzten Treffer (Neuverein),
  # `Admin::TransferRequestsController` bestimmt `former_club_id` als ersten (Altverein).
  # Ein Transferantrag ginge dann an den falschen abgebenden Verein zur Genehmigung.
  #
  # Ob das Oeffnen den Eintrag wirklich unbefristet macht, haengt am gesicherten
  # VALID_BEFORE_DEACTIVATION. Hier wird bewusst vom unguenstigsten Fall ausgegangen und
  # jeder wiederhergestellte Heimatverein als offen gewertet: lieber eine Zugehoerigkeit
  # zu wenig oeffnen als einen widerspruechlichen Zustand herstellen.
  def memberships_reopenable
    entries = Array(clubs)
    open_home_club = entries.any? { |c| c.is_a?(Hash) && c['home_club'] && c['valid_until'].blank? }

    entries.select do |c|
      next false unless membership_closed_by_deactivation?(c)
      next false if c['home_club'] && open_home_club

      open_home_club ||= c['home_club'].present?
      true
    end
  end

  # Einheitlicher Einstieg für alle Sperren (#508, Geltungsbereich aus #604).
  #
  # `scope_kind` entscheidet, wie weit die Sperre reicht:
  #   all         – der ganze Spieler; setzt ALLE aktiven Lizenzen auf
  #                 "gesperrt" und blockiert neue Lizenzanträge.
  #   team        – eine einzelne Team-Lizenz; setzt diese auf "gesperrt".
  #   competition – Altersklasse + Feldgröße + Wettbewerbsgruppen der
  #                 übergebenen Liga.
  #   league      – nur diese eine Liga.
  #
  # Ohne Angabe ergibt sich der Bereich wie vor #604 aus der team_id, damit
  # bestehende Aufrufe unverändert gelten.
  #
  # **Der Status landet nur bei `all` und `team` in der Lizenzhistorie.** Eine
  # Mannschaft hängt über Team#cup_leagues auch an ihren Pokalligen, dieselbe
  # Lizenz steht also in der Lizenzliste der Liga UND in der des Pokals. Ein
  # einzelner Statuswert kann eine auf einen Wettbewerb begrenzte Sperre
  # deshalb nicht abbilden – er wäre in einer der beiden Listen falsch. Für
  # `competition` und `league` bleibt die Lizenz auf ihrem Status, und der
  # Sperrzustand wird je Liga aus `player_suspensions` dazugelesen (#605). Der
  # Vorgang selbst ist dort ohnehin vollständig dokumentiert.
  # `scope` fasst den Geltungsbereich zusammen: { kind:, league:,
  # competition_groups: }. Als ein Argument, weil die drei Angaben nur
  # zusammen einen Sinn ergeben -- eine Wettbewerbssperre ohne Liga hat keinen
  # Schluessel, eine Ligasperre keine Gruppen.
  def suspend!(user_id:, team_id: nil, scope: {}, valid_from: Date.current,
               valid_until: nil, games_total: nil, reason: nil)
    scope_kind = scope[:kind].presence ||
                 (team_id.present? ? PlayerSuspension::SCOPE_TEAM : PlayerSuspension::SCOPE_ALL)
    league = scope[:league]
    suspension = nil

    ActiveRecord::Base.transaction do
      lock! if persisted?
      self.licenses ||= []
      affected = write_suspended_status!(scope_kind, team_id, reason, user_id)

      suspension = suspensions.create!(
        scope_kind:,
        team_id: (team_id if scope_kind == PlayerSuspension::SCOPE_TEAM),
        league_id: league&.id,
        season_id: league&.season_id,
        age_group: (league&.effective_age_group if scope_kind == PlayerSuspension::SCOPE_COMPETITION),
        field_size: (league&.effective_field_size if scope_kind == PlayerSuspension::SCOPE_COMPETITION),
        game_operation_id: suspension_game_operation_id(scope_kind, league, scope[:all_game_operations]),
        competition_groups: suspension_groups(scope_kind, scope[:competition_groups]),
        valid_from:,
        valid_until:,
        games_total:,
        reason:,
        affected_licenses: affected,
        created_by: user_id
      )

      save!(validate: false)
    end

    suspension
  end

  # Hebt eine Sperre auf: reaktiviert die betroffenen Lizenzen auf ihren vorherigen Status.
  def lift_suspension!(suspension, user_id:, reason: 'Sperre aufgehoben')
    return if suspension.lifted_at.present?

    ActiveRecord::Base.transaction do
      lock! if persisted?
      self.licenses ||= []

      Array(suspension.affected_licenses).each do |entry|
        next if entry['license_id'].blank?

        license = licenses.find { |l| l['id'] == entry['license_id'] }
        next unless license

        # Aktueller Status, weil genau der oberste Sperr-Eintrag gesucht ist,
        # ueber dieselbe Regel wie alle Leser: Zeitpunkt statt Text (#725).
        last_status_id = LicenseEffectiveStatus.current_status_id(license)
        # Nur reaktivieren, wenn die Lizenz seit der Sperre nicht manuell anders gesetzt wurde.
        next unless last_status_id == License::SUSPENDED

        restored = {
          'license_status_id' => entry['previous_status_id'].to_i,
          'reason' => reason,
          'created_by' => user_id,
          'created_at' => Time.now
        }
        # War die Lizenz vor der Sperre `beantragt`, entsteht hier ein
        # `beantragt`-Eintrag mit aktuellem Zeitstempel, obwohl niemand neu
        # beantragt hat – die Sperre ist bloß abgelaufen. Ohne Markierung
        # begänne damit eine neue Karenzzeit, und der Verein könnte die Lizenz
        # samt Sperrhistorie ersatzlos löschen. Siehe
        # License.grace_period_anchor.
        if restored['license_status_id'] == License::REQUESTED
          restored[License::REVOKED_REJECTION_KEY] = true
        end
        license['history'] << restored
      end

      suspension.update!(lifted_at: Time.current, lifted_by: user_id)
      save!(validate: false)
    end
  end

  # Lazy-Ablauf: hebt fällige Sperren dieses Spielers auf (auch ohne Cron korrekt).
  #
  # Fällig ist eine Sperre mit abgelaufenem Enddatum – und eine über Spiele, bei
  # der die Spiele abgesessen sind. Letzteres hebt normalerweise schon
  # PlayerSuspension#count_game! auf; hier bleibt es als Netz, falls das
  # Aufheben dort an einem Fehler vorbeigelaufen ist.
  def expire_due_suspensions!(date: Date.current, user_id: nil)
    due = suspensions.due(date).to_a +
          suspensions.active.games_based.to_a.select(&:served_out?)

    due.uniq.each do |suspension|
      reason = suspension.served_out? ? 'Sperre abgesessen' : 'Sperre abgelaufen'
      lift_suspension!(suspension, user_id: user_id || suspension.created_by, reason:)
    end
  end

  # Greift eine Beantragungssperre (Geltungsbereich "alles") zu diesem Datum?
  def application_blocked?(date: Date.current)
    expire_due_suspensions!(date:)
    suspensions.active.player_wide.covering(date).exists?
  end

  # Aktive Sperren, die an diesem Tag laufen.
  def active_suspensions(date: Date.current)
    suspensions.active.covering(date).to_a
  end

  # Die Sperre, die einer Lizenz für dieses Team entgegensteht – oder nil.
  # Verhindert, dass eine gesperrte Lizenz durch einen Neuantrag umgangen wird.
  def suspension_for_team(team_id, date: Date.current)
    expire_due_suspensions!(date:)
    team = Team.includes(:league).find_by(id: team_id)

    active_suspensions(date:).find do |suspension|
      if team.present?
        suspension.covers_team?(team)
      else
        suspension.team_id.to_i == team_id.to_i
      end
    end
  end

  def suspended_for_team?(team_id, date: Date.current)
    suspension_for_team(team_id, date:).present?
  end

  # Reaktivierung einer Lizenz „ungültig wg. Transfer".
  #
  # Der Fall: Transfer von A nach B, danach Freigabe von B zurueck an A (oder
  # an einen Verein C, fuer den schon vor dem Transfer eine Freigabe galt). Die
  # Freigabe lebt nicht von selbst wieder auf, der neue Stammverein muss sie
  # erteilen. Beantragt der Verein danach fuer dieselbe Mannschaft in
  # derselben Saison, ist das keine neue Lizenz, sondern die Reaktivierung der
  # alten: Der Antrag haengt an deren Eintrag an (PlayersController#
  # request_license), der Verband genehmigt wie jeden Antrag, und es bleibt
  # bei einem Eintrag. Die Gebuehrenrechnung zaehlt je Eintrag, die
  # Reaktivierung ist damit kostenfrei (Daniel, 25.09.2026).

  # Die Transferlizenz dieser Mannschaft in dieser Saison, die ein neuer
  # Antrag reaktiviert -- oder nil.
  def reactivatable_license_for(team_id, season_id)
    candidates = Array(licenses).select do |l|
      l.is_a?(Hash) && l['team_id'].to_i == team_id.to_i && l['season_id'].to_s == season_id.to_s &&
        License.current_status_id(l) == License::TRANSFER
    end
    candidates.max_by { |l| last_change_sort_key(l) }
  end

  # Ist der Spieler nach dem Transfer wieder in den Verein der Mannschaft
  # (oder einen Verein ihrer Spielgemeinschaft) gekommen?
  #
  # Die Mitgliedschaft muss NACH dem Transfer entstanden sein. Player#transfer
  # schliesst die alte mit `valid_until = Time.now`, und die tagesgenaue
  # Ablaufregel (valid_clubs, ebenso LicenseAccessScope#membership_current?)
  # liest sie bis Mitternacht noch als gueltig. Ohne diese Schranke liesse
  # sich die Lizenz am Tag des Wechsels sofort wieder beantragen, und der
  # Spieler hielte Lizenzen in beiden Vereinen.
  def returned_after_transfer?(transfer_license, team)
    # Der Transfer selbst, nicht ein zurueckgezogener Reaktivierungsantrag:
    # Der setzt ebenfalls TRANSFER, aendert an der Mitgliedschaft aber nichts.
    transfer_at = Array(transfer_license['history'])
                  .select { |h| h['license_status_id'].to_i == License::TRANSFER && !h[License::REACTIVATION_WITHDRAWN_KEY] }
                  .filter_map { |h| LicenseEffectiveStatus.parse_time(h['created_at']) }
                  .max
    return false unless transfer_at

    team_club_ids = team.all_club_ids.compact.map(&:to_i)
    valid_clubs(Date.current).any? do |c|
      next false unless team_club_ids.include?(c['club_id'].to_i)

      joined_at = LicenseEffectiveStatus.parse_time(c['created_at'])
      joined_at.present? && joined_at > transfer_at
    end
  end

  # Haengt den Antrag an die Transferlizenz an (mutiert nur, speichert nicht).
  #
  # Die Erst-/Zweitlizenz-Zuordnung faellt dabei weg: Sie stammt aus der Zeit
  # vor dem Transfer, und inzwischen hat der Spieler beim anderen Verein meist
  # eine Lizenz im selben Wettbewerb, oft als Erstlizenz. Der Verband legt sie
  # bei der Genehmigung fest wie bei jeder neuen Lizenz; stehen gelassen,
  # stuenden zwei Erstlizenzen nebeneinander. Das Gueltigkeitsdatum geht aus
  # demselben Grund wie beim Zuruecksetzen: Es gehoert zur frueheren Erteilung.
  def request_reactivation!(license, user_id, guardian_email: nil, minor_consent_at: nil)
    assign_gf_role(license, nil, user_id, 'reactivation') if license['gf_role'].present?
    license['valid_until'] = nil
    license['guardian_email'] = guardian_email if guardian_email
    license['minor_consent_at'] = minor_consent_at if minor_consent_at
    (license['history'] ||= []) << {
      'license_status_id' => License::REQUESTED,
      'reason' => 'Reaktivierung nach Transfer (kostenfrei)',
      'created_by' => user_id,
      'created_at' => Time.current.iso8601(3),
      License::REACTIVATION_KEY => true
    }
  end

  # Nimmt den Reaktivierungsantrag zurueck: wieder „ungültig wg. Transfer".
  # Nicht loeschen wie einen frischen Antrag in der Karenzzeit, denn der
  # Eintrag ist die frueher erteilte Lizenz; und nicht `zurueckgezogen`, denn
  # dann liesse sie sich nicht erneut reaktivieren.
  def withdraw_reactivation!(license, user_id)
    (license['history'] ||= []) << {
      'license_status_id' => License::TRANSFER,
      'reason' => 'Reaktivierung zurückgezogen',
      'created_by' => user_id,
      'created_at' => Time.current.iso8601(3),
      License::REACTIVATION_WITHDRAWN_KEY => true
    }
  end

  # Die Lizenzen der Saison fuer die Gebuehrenrechnung.
  #
  # Traegt eine Mannschaft neben einer Transferlizenz weitere Eintraege, ist
  # das der Neuantrag nach Transfer und Freigabe zurueck aus der Zeit vor der
  # Reaktivierung per Antrag (1.122.1 bis api#760). Gleiche Saison und
  # Mannschaft nach einem Transfer ist dieselbe Lizenz und kostenfrei, die
  # Mannschaft zaehlt also einmal. Stehen bleibt der Eintrag, der die
  # Spielberechtigung traegt (beantragt oder erteilt), sonst die
  # Transferlizenz: Die war erteilt, ein abgelehnter oder zurueckgezogener
  # Neuantrag nie. Mannschaften ohne Transferlizenz bleiben unberuehrt, und
  # eine Transferlizenz ohne weiteren Eintrag bleibt berechnet: Wer mitten in
  # der Saison wegwechselt, hatte die Lizenz beim alten Verein trotzdem.
  #
  # Kostenfrei abgelehnte Antraege (License.free_rejection?) fallen vorher
  # heraus: Sie stehen nur noch zur Nachvollziehbarkeit in der History.
  #
  # `extra_licenses` sind Lizenzen zusammengefuehrter Dubletten, die beim
  # Zusammenfuehren nicht auf dieses Profil gekommen sind (siehe
  # LicenseFeeCalculation.merged_duplicate_licenses). Sie zaehlen wie eigene.
  #
  # `exempt_team_ids`: Mannschaften kostenfreier Ligen (#1005). Ihre Lizenzen
  # fallen heraus und koennen so weder Haupt- noch Zusatzlizenz werden; die
  # Abrechnung fuehrt sie gesondert (fee_exempt_license_hashes).
  def billable_licenses(season_id, extra_licenses: [], exempt_team_ids: nil)
    # Kopien aus Vorrunden sind dieselbe Lizenz in der Fortführung und werden
    # nicht abgerechnet (api#891 Abschnitt 7).
    all = current_licenses(season_id)&.reject { |l| License.free_rejection?(l) || l[License::COPIED_FROM_KEY].present? }
    all = (all || []) + extra_licenses if extra_licenses.present?
    all = all&.reject { |l| exempt_team_ids.include?(l['team_id'].to_i) } if exempt_team_ids.present?
    return all if all.blank?

    all.group_by { |l| l['team_id'].to_i }.values.flat_map do |group|
      transfers = group.select { |l| License.current_status_id(l) == License::TRANSFER }
      next group if transfers.empty? || group.size == 1

      kept = group.find { |l| License::ACTIVE_STATUSES.include?(LicenseEffectiveStatus.base_status_id(l)) } ||
             transfers.max_by { |l| last_change_sort_key(l) }
      [kept]
    end
  end

  # Die Lizenz dieses Teams in dieser Saison – ohne Statusfilter.
  #
  # Ein Spieler kann fuer dieselbe Mannschaft mehrere Lizenzen tragen: Der
  # Transfer setzt die alte auf „ungültig wg. Transfer", und kehrt er per
  # Freigabe zurueck, beantragt der Verein eine neue daneben (angehaengt, die
  # alte steht also vorn). Massgeblich ist dann die aktive, gemessen am
  # Basisstatus, damit eine gesperrte erteilte Lizenz als aktiv zaehlt. Ohne
  # aktive gilt die zuletzt geaenderte, damit etwa eine abgelehnte
  # Neubeantragung mit ihrem Knopf „erneut beantragen" sichtbar bleibt.
  #
  # Vorher kam die erste im Array zurueck, also die alte Transferlizenz, und
  # die neue fehlte in Antragsmaske, Spielbericht, Spielsekretariat,
  # Lizenzliste der Liga und beim Abzaehlen einer Sperre.
  def license_for_team(team_id, season_id: nil)
    pick_team_license(team_license_candidates(team_id, season_id))
  end

  # Alle Lizenzen des Spielers fuer diese Mannschaft, nicht nur die eine aus
  # license_for_team. Die steht vorn, dahinter die uebrigen, die zuletzt
  # geaenderte zuerst. Fuer die Verbandsuebersicht, die jede beantragte Lizenz
  # als eigene Zeile zeigt (#787).
  def licenses_for_team(team_id, season_id: nil)
    candidates = team_license_candidates(team_id, season_id)
    primary = pick_team_license(candidates)
    return [] unless primary

    rest = candidates.reject { |l| l.equal?(primary) }.sort_by { |l| last_change_sort_key(l) }.reverse
    [primary, *rest]
  end

  # Wäre der Spieler für dieses Team spielberechtigt, wenn es keine Sperre gäbe?
  # Grundlage für das Abzählen einer Sperre über X Spiele.
  def eligible_for_team?(team_id, season_id: nil)
    LicenseEffectiveStatus.eligible?(license_for_team(team_id, season_id:))
  end

  def self.find_by_team_id(team_id)
    # alternative for array: extr_licenses->>'team_id' IN ('#{team_ids.join '\', \''

    # Player.find_by_sql(
    #   [
    #     "SELECT *, extr_license
    #     FROM
    #       (SELECT *, jsonb_array_elements(licenses) as extr_license
    #       FROM players) as subqry
    #     WHERE
    #       extr_license->>'team_id' = '?'
    #     ORDER BY last_name, first_name", id
    #   ]
    # )

    # Das `?` steht hier INNERHALB eines SQL-Stringliterals ('?') und ueberlebt nur,
    # weil find_by_sql ueber sanitize_sql_array laeuft — das ersetzt weiterhin
    # textuell. Wer diese Methode auf `where` umstellt (naheliegend, find_by_team_ids
    # daneben tut es schon), bekommt ab Rails 7.2 einen echten Bind-Parameter: Der
    # Arel-Visitor zerlegt auch innerhalb von Quotes, und die Abfrage scheitert mit
    # "bind message supplies 1 parameters, but prepared statement requires 0".
    # Das trifft die oeffentlichen Lizenzlisten und das Sekretariat, siehe die
    # Aufrufer in public_license_list_controller, public_secretary_controller,
    # leagues_controller, teams_controller, League und Team.
    Player.find_by_sql [
      "select *, extr_license from (SELECT *, jsonb_array_elements(licenses) as extr_license FROM players ) as subqry WHERE extr_license->>'team_id' ='?' ORDER BY extr_license->>'team_id', last_name, first_name", team_id
    ]
  end

  # Batch-Variante von find_by_team_id: lädt die Spieler für mehrere Teams in
  # EINER Query statt einer pro Team (vermeidet die N+1 in League#licenses, die
  # über alle Teams einer Liga schleift – und in admin/licenses_controller pro
  # Liga erneut). Liefert ein Hash { team_id(int) => [Player, …] }; jeder Key
  # ist vorbelegt (leeres Array, falls kein Spieler). Pro (Spieler, Team) ein
  # Eintrag – Duplikate werden, anders als bei jsonb_array_elements, vermieden
  # (Aufrufer wie leagues_controller#preround_players riefen dafür bisher
  # .uniq(&:id) auf).
  def self.find_by_team_ids(team_ids)
    ids = Array(team_ids).map(&:to_i).uniq
    result = ids.index_with { [] }
    return result if ids.empty?

    players = Player.where(
      "EXISTS (SELECT 1 FROM jsonb_array_elements(licenses) AS l " \
      "WHERE (l->>'team_id')::int = ANY (ARRAY[?]::int[]))", ids
    ).order(:last_name, :first_name)

    id_set = ids.to_set
    players.each do |player|
      (player.licenses || []).map { |l| l['team_id'].to_i }.uniq.each do |t_id|
        result[t_id] << player if id_set.include?(t_id)
      end
    end
    result
  end

  def self.admin_user_players(user, club_id)
    club_object = Club.find(club_id)

    # wenn admin oder sbk global: füge alle hinzu
    ph = user.permission_hash
    # Rollen additiv: die frühere elsif-Kette ließ die Admin-/SBK-Rolle gewinnen
    # und sperrte den Nutzer damit aus seinem eigenen Verein aus, sobald dieser
    # außerhalb der Verbands-Berechtigung liegt.
    club = if ph[:admin]&.include?(0) || ph[:sbk]&.include?(0)
             club_object
           else
             go_ids = []
             go_ids << ph[:admin] if ph[:admin].present?
             go_ids << ph[:sbk] if ph[:sbk].present?

             # Zustaendiger Spielbetrieb oder Vereins-Freigabe – gemeinsame Regel mit
             # ClubsController#can_read_admin_club? und Club.admin_user_clubs.
             #
             # Vorher: Intersection mit dem GESAMTEN game_operations_hash, also
             # auch mit bloßen Gast-Einträgen aus dem Altdaten-Import 2010–2014.
             # Damit konnte ein Landesverband die Spielerprofile fremder Vereine
             # auflisten, ohne dass es jemand erteilt hätte (auf Produktion
             # 2.513 Profile in einem einzigen Fall). Gleichzeitig fehlte die
             # Freigabe: Ein freigegebener Verein war über admin/clubs/:id
             # lesbar, seine Spielerliste antwortete aber leer.
             in_go = club_object.readable_by_game_operations?(go_ids.flatten)
             is_vm = ph[:vm].present? && ph[:vm].include?(club_id)

             club_object if in_go || is_vm
           end

    return unless club

    result = club.full_hash
    result[:players] = club.players.map(&:meta_hash)

    # this was the all club index code:
    # clubs = []

    # GameOperation.find(go_ids).each do |go|
    #   clubs << go.clubs
    # end

    # clubs << Club.find(ph[:vm]) if ph[:vm]&.present?

    # clubs = clubs.flatten.uniq

    # clubs.each do |c|
    #   item = c.full_hash
    #   item[:players] = c.players
    #   result << item
    # end

    result
  end

  def fix_player_licenses!
    team_ids = []
    licenses.reject! do |l|
      doublication = team_ids.include?(l['team_id'])
      team_ids << l['team_id']

      # filter licenses from current season
      doublication && Setting.current_min_team <= l['team_id']
    end

    save!
  end

  def delete_license!(team_id)
    licenses.reject! do |l|
      l['team_id'] == team_id
    end

    save!
  end

  # Schliesst jede noch gueltige Vereinszugehoerigkeit und setzt alle laufenden
  # Lizenzen (APPROVED/REQUESTED) auf DELETED. Ausschliesslich fuer `merge_into!`:
  # Die Dublette ist inhaltlich leer, ihre Eintraege liegen am Master.
  #
  # Bis api#472 stand dieser Rumpf in `deactivate!` und traf damit auch jede
  # Deaktivierung durch einen Verein — siehe die Begruendung dort. Speichert nicht;
  # `merge_into!` schreibt das Profil ohnehin.
  def _void_memberships_and_licenses!(user_id, reason:)
    self.clubs ||= []
    self.licenses ||= []

    clubs.map! do |c|
      ende = self.class.effective_valid_until(c)
      if ende.nil? || ende.to_time > Time.now
        # Befristete Zugehörigkeiten (Zweitspielrecht) verlieren durch das Vorziehen
        # ihr Enddatum. Vorher festhalten, damit reset_deactivation_side_effects! sie
        # mit der ursprünglichen Befristung zurückgeben kann statt unbefristet.
        #
        # Der else-Zweig ist kein Beiwerk: die Sicherung muss immer den Stand DIESES
        # Vorgangs abbilden. Eine ältere, nicht abgeräumte Sicherung würde die
        # Rücknahme sonst auf eine Zugehörigkeit legen, die unbefristet war – genau
        # die Verfälschung, die sie verhindern soll.
        if c['valid_until'].present?
          c[VALID_BEFORE_DEACTIVATION] = { 'valid_until' => c['valid_until'],
                                           'valid_set_by' => c['valid_set_by'] }
        else
          c.delete(VALID_BEFORE_DEACTIVATION)
        end
        c['valid_until'] = Time.now
        c['valid_set_by'] = user_id
      end
      c
    end

    licenses.each do |license|
      # Basis-Status: Auch eine gesperrte Lizenz der Dublette wird geloescht,
      # sonst holte lift_suspension! sie spaeter auf `erteilt` zurueck.
      next unless License::ACTIVE_STATUSES.include?(LicenseEffectiveStatus.base_status_id(license))

      license['history'] << {
        'license_status_id' => License::DELETED,
        'reason' => reason,
        'created_by' => user_id,
        'created_at' => Time.now
      }
    end
  end

  # Loescht die Deaktivierungs-Kennzeichnung ohne zu speichern; der Aufrufer schreibt
  # das Profil ohnehin.
  #
  # Aufgerufen von jedem Weg, der eine neue Vereinszugehoerigkeit anlegt: Wer gerade
  # aufgenommen wird, ist in diesem Verein aktiv, und die Kennzeichnung des
  # abgebenden Vereins wuerde die Spielerliste des aufnehmenden leer aussehen lassen.
  # Der Fall ist erst seit api#472 erreichbar — vorher lehnten Transferantrag und
  # Direktzuweisung ein deaktiviertes Profil ab.
  #
  # `deactivation_reason` bleibt stehen, wie schon bei `reactivate!`: der Grund ist
  # Historie, die Kennzeichnung ist der Zustand.
  def clear_deactivation
    # Eine zusammengefuehrte Dublette bleibt gekennzeichnet (api#486): Sie ist
    # nur deshalb deaktiviert, weil merge_into! sie ersetzt hat, und genau darauf
    # verlaesst sich der Merge -- ohne die Kennzeichnung stuende sie wieder als
    # aktives Mitglied in der Vereinsspielerliste und in der Auswahl beim
    # Lizenzantrag, neben dem fuehrenden Profil. PlayersController#reactivate
    # lehnt sie aus demselben Grund ausdruecklich ab.
    #
    # Der Aufruf tut hier still nichts, wie bei einem nicht deaktivierten Profil:
    # Die Aufnahme selbst abzulehnen waere die deutlichere Aussage, wuerde aber
    # das Verhalten der drei Aufnahmewege aendern, und ueber die Oberfläche ist
    # der Fall nicht erreichbar (die Spielersuche filtert merged_into_id).
    return false if merged_into_id.present?
    return false if deactivated_at.blank?

    self.deactivated_at = nil
    self.deactivated_by = nil
    true
  end

  # Die Heimat-Zugehoerigkeiten, die heute noch laufen -- die eine Definition von "offen"
  # fuer alle, die sie brauchen (Merge, Wartungslauf, Berichte).
  #
  # `valid_until.blank?` allein waere zu eng: `home_club_hash` laesst auch ein Ende in der
  # ZUKUNFT als laufend gelten. Zwei so gelagerte Eintraege sind fuer den Leser zwei offene
  # Heimatvereine, waeren aber an einer blank?-Pruefung vorbeigelaufen -- genau der
  # Widerspruch, den es hier zu beseitigen gilt, haette in dieser Form ueberlebt.
  #
  # Eigene Auswertung statt `home_club_hash`, weil der Merge auf einem noch nicht
  # gespeicherten Array arbeitet und nicht auf `self.clubs`.
  def self.open_home_club_entries(entries)
    Array(entries).select do |c|
      next false unless c.is_a?(Hash)
      next false unless ActiveModel::Type::Boolean.new.cast(c['home_club'])

      c['valid_until'].blank? || _ende_in_der_zukunft?(c['valid_until'])
    end
  end

  def self._ende_in_der_zukunft?(valid_until)
    Date.parse(valid_until.to_s) >= Date.current
  rescue ArgumentError, TypeError
    # Unlesbares Altdatum: nicht als laufend werten. Sonst wuerde der Merge einen Eintrag
    # schliessen, den kein Leser ohnehin als Heimat anerkennt.
    false
  end

  def open_home_club_entries
    self.class.open_home_club_entries(clubs)
  end

  # Sortierschlüssel der Lizenzlisten: Nachname vor Vorname. Am Spieltisch wird
  # nach dem Nachnamen gesucht, so wie auf jeder Mannschaftsaufstellung.
  #
  # transliterate, nicht nur downcase: Sonst landet „Öztürk" hinter
  # „Zimmermann", weil Ö in der Zeichenreihenfolge über Z liegt – und genau in
  # einer alphabetischen Liste fällt ein falsch einsortierter Name auf.
  #
  # Die id hält die Reihenfolge stabil: sort_by ist es nicht, und zwei
  # Namensgleiche einer Mannschaft sprängen sonst zwischen zwei Abrufen hin und
  # her – die Sekretariatsseite wird am Tisch immer wieder neu geladen.
  def license_list_sort_key
    [I18n.transliterate(last_name.to_s).downcase,
     I18n.transliterate(first_name.to_s).downcase,
     id.to_i]
  end

  private

  # Alle Lizenzen fuer diese Mannschaft, eingegrenzt auf die Saison. Eine
  # Lizenz ohne Saisonangabe zaehlt dazu (Altbestand).
  def team_license_candidates(team_id, season_id)
    Array(licenses).select do |l|
      next false unless l.is_a?(Hash) && l['team_id'].to_i == team_id.to_i
      next true if season_id.blank?

      lic_season = l['season_id'] || l.dig('league', 'season_id')
      lic_season.nil? || lic_season.to_s == season_id.to_s
    end
  end

  # Die aktive Lizenz (Basisstatus erteilt oder beantragt), sonst die zuletzt
  # geaenderte. Siehe license_for_team.
  def pick_team_license(candidates)
    candidates.find { |l| License::ACTIVE_STATUSES.include?(LicenseEffectiveStatus.base_status_id(l)) } ||
      candidates.max_by { |l| last_change_sort_key(l) }
  end

  # Lizenz ohne jeden Verlaufseintrag sortiert vor jede mit Eintrag.
  def last_change_sort_key(license)
    entry = LicenseEffectiveStatus.current_entry(license)
    entry ? LicenseEffectiveStatus.sort_key(entry) : [-1, 0, '']
  end

  # Setzt die betroffenen Lizenzen auf "gesperrt" und liefert die Liste, aus der
  # lift_suspension! den vorherigen Status zurückholt.
  #
  # Nur fuer die Geltungsbereiche `all` und `team`: Beide sind in jedem
  # Wettbewerb dieser Lizenz eindeutig. Eine auf einen Wettbewerb begrenzte
  # Sperre laesst den Status stehen, siehe suspend!.
  def write_suspended_status!(scope_kind, team_id, reason, user_id)
    return [] unless [PlayerSuspension::SCOPE_ALL, PlayerSuspension::SCOPE_TEAM].include?(scope_kind)

    affected = []
    licenses.each do |license|
      next if scope_kind == PlayerSuspension::SCOPE_TEAM && license['team_id'].to_i != team_id.to_i

      # Altdaten-Lizenzen können `_id` statt `id` oder gar keine id haben — vor dem
      # Speichern stabilisieren, damit lift_suspension! exakt dieselbe Lizenz findet.
      license['id'] ||= license.delete('_id') || Digest::UUID.uuid_v4

      # Aktueller Status statt Basisstatus: Mit dem Basisstatus galte eine schon
      # gesperrte Lizenz als erteilt. Sie bekaeme einen zweiten, gestapelten
      # Sperr-Eintrag mit `previous_status_id` erteilt, und das Aufheben der
      # ersten Sperre stellte `erteilt` her, waehrend die zweite noch laeuft.
      last_status_id = LicenseEffectiveStatus.current_status_id(license)
      next unless License::ACTIVE_STATUSES.include?(last_status_id)

      license['history'] << {
        'license_status_id' => License::SUSPENDED,
        'reason' => reason.presence || 'Spielersperre',
        'created_by' => user_id,
        'created_at' => Time.now
      }
      affected << { 'license_id' => license['id'], 'previous_status_id' => last_status_id }
    end
    affected
  end

  # Spielbetriebs-Grenze einer Wettbewerbssperre.
  #
  # Standard ist der Spielbetrieb der Liga, aus der die Sperre stammt: Die SBK
  # hat ihre Weisungsbefugnis nur dort, und Bundesliga und Regionalliga liegen
  # im selben Wettbewerb ("Herren Grossfeld, Ligaspielbetrieb"), aber in
  # verschiedenen Spielbetrieben. `nil` heisst "alle Spielbetriebe" und ist der
  # Bundesadministration vorbehalten; der Controller entscheidet, wer das darf.
  def suspension_game_operation_id(scope_kind, league, all_game_operations)
    return nil unless scope_kind == PlayerSuspension::SCOPE_COMPETITION
    return nil if all_game_operations

    league&.game_operation_id
  end

  # Wettbewerbsgruppen nur beim Wettbewerbs-Geltungsbereich.
  #
  # `nil` heißt "nicht angegeben" und ergibt die Vorbelegung (Ligaspielbetrieb
  # und DM/Endrunde, nicht der Pokal). Eine leere Liste heißt dagegen
  # "ausdrücklich alles abgewählt" und läuft in die Validierung. Die beiden
  # Fälle auseinanderzuhalten ist der Punkt: Fiele die leere Auswahl auf die
  # Vorbelegung zurück, würde genau das gesperrt, was gerade abgewählt wurde.
  def suspension_groups(scope_kind, groups)
    return [] unless scope_kind == PlayerSuspension::SCOPE_COMPETITION

    PlayerSuspension.effective_competition_groups(groups)
  end

  # Entfernt die DELETED-Eintraege, die `deactivate!` bis api#472 an jede laufende
  # Lizenz gehaengt hat. Erkennungsmerkmal ist das Tripel aus Status, Grund und
  # verfuegender Person: nur der oberste Eintrag, nur DELETED, nur mit einem Grund aus
  # der Auswahl (oder einem freien "Sonstiges: …") und nur von derselben Person, die
  # deaktiviert hat. Eine regulaere Loeschung durch die SBK traegt einen anderen Grund
  # und bleibt damit stehen.
  def pop_deactivation_license_entries!
    system_reasons = DEACTIVATION_REASONS + LEGACY_DEACTIVATION_REASONS
    popped = false

    licenses.each do |license|
      last = license['history']&.last
      next unless last &&
                  last['license_status_id'].to_i == License::DELETED &&
                  (system_reasons.include?(last['reason']) || last['reason']&.start_with?('Sonstiges: ')) &&
                  last['created_by'] == deactivated_by

      license['history'].pop
      popped = true
    end

    popped
  end

  # Nimmt einer Zugehörigkeit das von deactivate! gesetzte Ende wieder ab: entweder
  # zurück auf die ursprüngliche Befristung oder, wenn es keine gab, wieder unbefristet.
  #
  # Ohne den gesicherten Wert entfällt die Befristung – so verhielt es sich für alle
  # Profile, die vor der Einführung von VALID_BEFORE_DEACTIVATION deaktiviert wurden.
  def restore_membership_validity(membership)
    previous = membership.delete(VALID_BEFORE_DEACTIVATION)

    if previous.is_a?(Hash) && previous['valid_until'].present?
      membership['valid_until'] = previous['valid_until']
      if previous['valid_set_by'].present?
        membership['valid_set_by'] = previous['valid_set_by']
      else
        membership.delete('valid_set_by')
      end
    else
      membership.delete('valid_until')
      membership.delete('valid_set_by')
    end
  end

  # true, wenn die Zugehoerigkeit am Stichtag abgelaufen war.
  #
  # Ein unlesbares Datum aus dem Altbestand ("unbekannt", "0000-00-00") war bisher kein
  # Sonderfall: Date.parse brach ab, und jeder Leser darueber endete im 500er.
  #
  # Solche Eintraege gelten jetzt als abgelaufen — dieselbe Richtung wie
  # `LicenseAccessScope#membership_current?`, und die vorsichtige: Ein kaputtes Datum
  # darf keine Zustaendigkeit begruenden. Wuerde es als laufend gelten, machte es den
  # Verein ueber `home_club_entry` zum Heimatverein und damit dessen SBK zustaendig
  # (`sbk_can_access_player?`, `sbk_may_move_player?`) und zum abgebenden Verein eines
  # Transferantrags. Aus einem lauten 500er wuerde eine stille Falschzustaendigkeit.
  #
  # Gemeldet wird der Fall trotzdem, sonst verschwindet er ganz: einmal pro Tag und
  # Spieler, wie es `report_license_data_defect` haelt.
  def valid_time?(time, deadline)
    # blank?, nicht nil?: Ein leeres valid_until heisst im Bestand "kein Ende" und wird
    # von jedem Geschwistercode so gelesen (membership_current?, MembershipCloser, dem
    # Legacy-Backfill). Mit nil? galte es als unlesbar und damit als abgelaufen -- das
    # Profil haette keinen Heimatverein mehr und taeglich eine Sentry-Meldung.
    return false if time.blank?

    Date.parse(time.to_s) < deadline
  rescue ArgumentError, TypeError => e
    # Date::Error erbt von ArgumentError und ist damit mitgefangen.
    report_membership_date_defect(time, e)
    true
  end

  def report_membership_date_defect(time, error)
    # `sbk_can_undo_deactivation?` schickt eine bewusst id-lose Kopie (`player.dup`) durch
    # diesen Pfad. Ohne den Riegel kollabierte der Cache-Key auf einen globalen und
    # drosselte danach alle Faelle, und die Meldung nennte keinen Spieler.
    return if id.nil?
    return unless Rails.cache.write("player_membership_date_defect/#{id}", true,
                                    unless_exist: true, expires_in: 1.day)

    message = "Spieler##{id}: valid_until ist unlesbar (#{time.inspect}), " \
              "Zugehoerigkeit gilt als abgelaufen — #{error.class}"
    Rails.logger.error(message)
    Sentry.capture_message(message) if defined?(Sentry)
  end

  def select_license(licenses)
    # Der aktuelle Eintrag, Sperre eingeschlossen: Die Anzeige soll zeigen,
    # was zuletzt gesetzt wurde. Der juengste und nicht der letzte, siehe
    # LicenseEffectiveStatus (#725).
    licenses.map! do |license|
      last_status = LicenseEffectiveStatus.current_entry(license)
      last_status ? license.merge(last_status) : license
    end

    # Höchste Liga (kleinstes 'sorting') = Hauptlizenz (Anzeige-Konzept, nicht
    # die manuelle Erst-/Zweitlizenz-Zuordnung gf_role); bei gleicher Ligastufe
    # die zeitlich früher genehmigte Lizenz.
    sorted = licenses.sort_by { |x| [x['sorting'], License.approval_time(x)] }
    sorted.first
  end

  def other_licenses(licenses)
    selected = select_license(licenses)

    licenses.reject { |l| l['id'] == selected['id'] }
  end

  private

  # `is_a?(String)` und nicht `present?`: Ein Name aus ausschließlich
  # Leerzeichen ist nicht `present?` und bliebe damit genau in dem Zustand
  # stehen, der am dringendsten normalisiert werden muss — unsichtbar gefüllt,
  # über keinen Namen findbar.
  def strip_names
    self.first_name = first_name.strip if first_name.is_a?(String)
    self.last_name = last_name.strip if last_name.is_a?(String)
  end

  def nation_id_is_positive
    errors.add(:nation_id, 'muss größer als 0 sein') unless nation_id.to_i > 0
  end

  # Clubs des Secondary auf den Master übernehmen: alle Master-Einträge behalten,
  # vom Secondary nur ergänzen, was nicht bereits durch denselben aktiven Club
  # abgedeckt ist. deep_dup entkoppelt die Hashes von der Secondary.
  #
  # Ablage-Zugehoerigkeiten der Dublette bleiben dabei zurueck (siehe `Club.ablage_ids`).
  # Vor dem Merge war der Transfer in eine Ablage der Behelf, um ein doppelt angelegtes
  # Profil aus dem Weg zu raeumen; der Eintrag markiert also genau das Profil, das hier
  # aufgeloest wird. Ihn mitzunehmen dreht die Aussage um und macht die Ablage zum
  # aktuellen Verein des echten Profils. Auf Produktion war das am 26.08.2026 bei acht
  # Merge-Zielen so, darunter Spieler 4876 mit 148 Spielen und Lizenz in S17.
  def _merge_clubs(secondary_clubs, master_clubs, user_id = nil, merged_licenses = nil, release_club_ids: Set.new)
    ablage_ids   = Club.ablage_ids.to_set
    master_clubs = (master_clubs || []).map(&:deep_dup)
    secondary_clubs = (secondary_clubs || []).map(&:deep_dup).reject do |c|
      c.is_a?(Hash) && ablage_ids.include?(c['club_id'].to_i)
    end

    master_active_club_ids = master_clubs
                             .select { |c| c['valid_until'].nil? }
                             .map { |c| c['club_id'] }
                             .to_set
    additional = secondary_clubs.reject do |c|
      c['valid_until'].nil? && master_active_club_ids.include?(c['club_id'])
    end

    # club_id als zweiter Schluessel: sort_by ist in Ruby nicht als stabil zugesichert, und
    # Eintraege ohne created_at (Altdaten-Import) teilen sich denselben Schluessel. Ohne
    # Tiebreaker haenge die Auswahl an der Implementierung.
    sortiert = (master_clubs + additional).sort_by { |c| [c['created_at'].to_s, c['club_id'].to_i] }
    _close_surplus_home_clubs(sortiert, user_id, ablage_ids, Club.widerspruch_ids.to_set,
                              merged_licenses, release_club_ids:)
  end

  # Vereine, an die fuer eines der beiden Profile eine genehmigte Freigabe der laufenden
  # Saison besteht (#919, Beleg aus dem Antrag). Gelesen werden die Antraege BEIDER
  # Profile: `_repoint_player_associations` haengt die der Dublette erst nach
  # `_merge_clubs` um, und haengt der Antrag noch an der Dublette, fehlt am Master
  # auch der `clubs`-Eintrag.
  #
  # Ein genehmigter Antrag allein ist kein verlaesslicher Beleg: Folgte spaeter ein
  # regulaerer Transfer zu demselben Verein, bleibt die Freigabe auf `approved` stehen,
  # obwohl der Verein inzwischen der echte Heimatverein ist (Bestandspruefung vom
  # 16.11.2026: vier solche Faelle). Solche Vereine fallen heraus.
  #
  # Verglichen wird der VOLLZUG des Transfers mit der Erteilung der Freigabe, nicht das
  # Anlagedatum der Antraege: Ein geplanter Transfer kann vor der Freigabe beantragt und
  # erst Wochen danach vollzogen werden. `lv_approved_at` taugt beim Transfer nicht, weil
  # `execute_transfer!` es bei einem geplanten Antrag auf der Genehmigung stehen laesst;
  # `updated_at` traegt den Moment, in dem der Status auf `approved` ging (oder spaeter).
  def _approved_release_club_ids(master)
    player_ids = [id, master.id]
    scope = TransferRequest.where(player_id: player_ids, status: 'approved')
    releases = scope.where(request_type: 'release', season_id: Setting.current_season_id.to_i)
                    .pluck(:requesting_club_id, Arel.sql('COALESCE(lv_approved_at, created_at)'))
    return Set.new if releases.empty?

    transfers = scope.where(request_type: 'transfer').pluck(:requesting_club_id, :updated_at)
    superseded = releases.select do |club_id, released_at|
      transfers.any? { |target, transferred_at| target == club_id && transferred_at >= released_at }
    end
    (releases - superseded).to_set(&:first)
  end

  # Nach dem Zusammenfuehren darf hoechstens ein Heimatverein offen sein -- und mindestens
  # einer. Zur zweiten Haelfte siehe `_laufende_heimat_eintraege`.
  #
  # Die Entdoppelung darueber greift nur bei DEMSELBEN Verein. Zwei verschiedene offene
  # Heimatvereine -- einer vom Master, einer von der Dublette -- ueberlebten beide, und
  # danach widersprachen sich die Leser: `home_club` nimmt den letzten, der Transferantrag
  # bestimmte den abgebenden Verein als ersten. Stand 18.08.2026 trugen 239 der 1231
  # Merge-Ziele auf Produktion diesen Zustand, also fast jedes fuenfte.
  #
  # Entschieden wird in zwei Schritten: erst der Beleg, dann das Datum.
  #
  # Belegt ist der Verein, bei dem zuletzt eine Lizenz ERTEILT wurde. Steht er unter den
  # Kandidaten, gewinnt er. Ein Datum sagt nur, wann ein Eintrag angelegt wurde, eine
  # erteilte Lizenz dagegen, dass die Person fuer diesen Verein tatsaechlich spielberechtigt
  # war. Die Fehlanlage einer Dublette traegt regelmaessig das juengere Datum und nie eine
  # Lizenz, weil sie genau deshalb angelegt wurde, weil das echte Profil nicht gefunden
  # wurde. Ohne den Beleg gewann sie. Auf Produktion war das am 27.08.2026 bei 161 der 1238
  # Merge-Ziele die Lage, dass der offene Heimatverein aus der Dublette stammt; in 126
  # Faellen bestaetigt die Lizenz genau diesen Verein, in 9 den des Masters. Die Regel
  # entscheidet also nicht "Master schlaegt Dublette" -- das waere in 126 Faellen falsch --
  # sondern "Beleg schlaegt Datum".
  #
  # Der Datenlauf vom 27.08.2026 (`players:fix_merge_ablage`) hat denselben Gedanken von
  # Hand angewandt, aber breiter: Er kannte vier Belegarten (Zugehoerigkeit bis zum Parken,
  # regulaeres Ende, juengste je erteilte Lizenz, `former_club_id` des Transfers) und
  # liess bei Widerspruch zwischen ihnen den Fall aus der Liste heraus, damit ein Mensch
  # ihn entscheidet -- 13 der 87 Faelle gingen so an die Handpruefung. Hier steht nur die
  # erteilte Lizenz, und wo sie fehlt, entscheidet das Datum weiter, statt anzuhalten. Das
  # ist eine bewusste Verengung: Eine Zusammenlegung laeuft im Dialog oder im Sammellauf
  # und hat niemanden, den sie fragen koennte. Wo der Beleg mehrdeutig ist, faellt sie
  # deshalb auf das Verhalten von vorher zurueck und nicht auf eine zweitbeste Vermutung.
  #
  # Fehlt der Beleg oder nennt er einen dritten Verein, bleibt es beim zuletzt begonnenen
  # Eintrag: Der Merge fuehrt zwei Aufzeichnungen derselben Person zusammen, und aktuell ist
  # dann die juengere Zugehoerigkeit. Eintraege ohne `created_at` (Altdaten-Import)
  # sortieren dabei nach vorn und verlieren gegen einen datierten -- gewollt, denn ein
  # undatierter Eintrag stammt aus einem Bestand, der vor allem Datierten liegt.
  #
  # Das Datum entscheidet erst innerhalb einer Vorrangstufe. Drei Stufen, von oben:
  #
  #   1. Widerspruch nach Art. 21 DSGVO ("Ablage Sperrung"). Er gewinnt gegen alles. Wuerde
  #      hier das Datum entscheiden, hoebe eine Zusammenlegung den Widerspruch auf, sobald
  #      der Eintrag der aeltere von zwei offenen ist: Die Person stuende als Mitglied eines
  #      echten Vereins in dessen Spielerliste und waere transferierbar. Der aeltere ist
  #      dabei der wahrscheinlichere Fall, denn ein nach dem Widerspruch neu angelegtes
  #      Zweitprofil traegt den juengeren Eintrag.
  #   2. Echter Verein. Der Beleg wirkt nur innerhalb dieser Stufe: Er sagt, welcher von
  #      mehreren echten Vereinen der richtige ist, und darf keine Ablage und keinen
  #      Widerspruch aushebeln. Eine erteilte Lizenz kann es zu einer Ablage ohnehin nicht
  #      geben, wohl aber zu dem echten Verein, aus dem heraus jemand widersprochen hat.
  #   3. Behelfs-Ablage. Sie verliert gegen jeden echten Verein, unabhaengig vom Datum:
  #      Das Parken in der Ablage geschah spaeter als der Eintritt in den echten Verein, das
  #      Datum liesse sie also regelmaessig gewinnen. Genau so von Hand entschieden im
  #      Datenlauf vom 18.08.2026 (`players:close_surplus_home_clubs`, "Ablage-Regel").
  #
  # `ablage_ids` und `widerspruch_ids` werden uebergeben und nicht hier geholt: Der einzige
  # Aufrufer kennt sie schon, und ein Default wuerde die Abfragen im Sammel-Merge je
  # Zusammenlegung ein zweites Mal machen. Der Beleg wird aus demselben Grund erst NACH dem
  # Riegel unten aufgeloest und nicht vom Aufrufer mitgegeben: Die weit ueberwiegende
  # Zusammenlegung hat gar keine zwei offenen Heimatvereine, und die Team-Abfrage waere dort
  # eine Abfrage je Merge fuer nichts.
  #
  # Innerhalb der Stufe "echter Verein" geht dem Lizenzbeleg noch die Freigabe vor (#919):
  # Ein Verein, an den eine laufende Freigabe besteht, ist nicht der Heimatverein -- eine
  # Freigabe geht immer an einen fremden Verein. Typischer Fall: Verein B legt die Person
  # als Dublette neu an, bekommt eine Lizenz, und der Heimatverein A erteilt danach die
  # Freigabe an B. Die Lizenz bei B ist dann die juengste Erteilung und belegt doch nur
  # die Spielberechtigung ueber die Freigabe. Ohne diese Regel wurde B Heimatverein und A
  # geschlossen. Belegt wird die Freigabe durch einen heute laufenden `clubs`-Eintrag mit
  # `home_club: false` (aus beiden Profilen) oder durch einen genehmigten Antrag
  # (`release_club_ids`, siehe `_approved_release_club_ids`). Bleibt danach genau ein
  # Kandidat, gewinnt er; bleibt keiner, gilt das Verhalten von vorher.
  def _close_surplus_home_clubs(entries, user_id, ablage_ids, widerspruch_ids, merged_licenses = nil,
                                release_club_ids: Set.new)
    offen = self.class.open_home_club_entries(entries)
    return entries if offen.size < 2

    laufend = _laufende_heimat_eintraege(offen)
    return entries if laufend.size < 2

    widerspruch = laufend.select { |c| widerspruch_ids.include?(c['club_id'].to_i) }
    echte = laufend.reject do |c|
      ablage_ids.include?(c['club_id'].to_i) || widerspruch_ids.include?(c['club_id'].to_i)
    end
    kandidaten = widerspruch.presence || echte.presence || laufend
    # Die Freigabe-Regel wirkt wie der Lizenzbeleg nur in der Stufe "echter Verein".
    if widerspruch.empty? && echte.present?
      # Erst hier aufgeloest (Aufrufer reicht ein Lambda): Die weit ueberwiegende
      # Zusammenlegung kommt gar nicht bis hierher und braucht die Abfragen nicht.
      antraege = release_club_ids.respond_to?(:call) ? release_club_ids.call : release_club_ids
      kandidaten, durch_freigabe = _ohne_freigabe_vereine(kandidaten, entries, antraege)
    end

    belegt = durch_freigabe ? nil : _belegter_eintrag(kandidaten, _last_approved_license_club_id(merged_licenses))
    # equal? statt Array-Differenz: Zwei Eintraege desselben Vereins koennen als Hash
    # gleich sein, und dann wuerde `-` beide entfernen.
    behalten = belegt || kandidaten.last
    # Am geschlossenen Eintrag steht seit jeher, WER ihn geschlossen hat. Am behaltenen
    # stand bisher nichts, und damit war einer Zusammenlegung hinterher nicht anzusehen,
    # nach welcher Regel ihr Verein feststand. Genau diese Frage stand am Anfang dieser
    # Aenderung (Spieler 4876) und war nur ueber die Rekonstruktion aus der Dublette zu
    # beantworten. Der Vermerk ist reine Nachvollziehbarkeit, kein Leser wertet ihn aus.
    behalten[HOME_CLUB_DECIDED_BY] =
      if durch_freigabe then DECIDED_BY_RELEASE
      elsif belegt then DECIDED_BY_LICENSE
      else DECIDED_BY_DATE
      end

    laufend.each do |c|
      next if c.equal?(behalten)

      c['valid_until']  = Time.now
      c['valid_set_by'] = user_id if user_id
    end
    entries
  end

  # Die Eintraege aus `offen`, die WIRKLICH noch laufen -- ohne die, die heute schon
  # beendet wurden.
  #
  # `open_home_club_entries` vergleicht tagesgenau und zaehlt einen heute geschlossenen
  # Eintrag bis Mitternacht weiter als offen. Fuer den Leser ist das richtig: Wer heute den
  # Verein gewechselt hat, soll heute nicht aus jeder Vereinsliste fallen, und
  # `home_club_entry` raeumt dem laufenden Eintrag ohnehin den Vorrang ein. Fuer das
  # SCHLIESSEN ist es falsch, in beide Richtungen:
  #
  #   1. Der heute beendete Eintrag kann als der behaltene gewaehlt werden -- ueber den
  #      Lizenzbeleg sogar bevorzugt, denn die Lizenzen liegen beim bisherigen Verein und
  #      die des neuen ist am Tag des Wechsels erst beantragt. Geschlossen wird dann der
  #      frische Eintrag, der behaltene bleibt geschlossen, und das Profil steht ganz ohne
  #      Heimatverein da: in keiner Vereinsliste, nicht lizenzierbar, nicht transferierbar.
  #      Genau so geschehen am 09.09.2026 bei Spieler 1047 -- Transfer um 11:30, Merge um
  #      11:37, danach null offene Zugehoerigkeiten.
  #   2. Wird er geschlossen, ueberschreibt `valid_until = Time.now` den Zeitpunkt, den der
  #      Transfer gesetzt hat. Der Vorgang von 11:30 truege dann 11:37, und die
  #      Zusammenlegung haette den Transfer nachtraeglich umdatiert.
  #
  # Bleibt danach hoechstens ein laufender Eintrag uebrig, ist nichts zu tun: Der Merge
  # soll den ueberzaehligen offenen Heimatverein beseitigen und nicht einen beenden, der
  # heute ohnehin schon beendet wurde. Dass `open_home_club_entries` bis Mitternacht zwei
  # Eintraege meldet, bleibt dabei so -- es ist derselbe Zustand, den der Transfer allein
  # auch hinterlaesst, und `home_club_entry` loest ihn richtig auf.
  #
  # Der Datenlauf vom 18.08.2026 (`players:close_surplus_home_clubs`) hat dieselbe
  # Unterscheidung von Hand getroffen und 21 Faelle mit einem frischen Wechsel aus der
  # Liste genommen. Hier steht sie jetzt im Code.
  def _laufende_heimat_eintraege(offen)
    offen.reject { |c| _endet_bis_zum_stichtag?(c['valid_until'], Date.current) }
  end

  # Der Eintrag des belegten Vereins unter den Kandidaten, oder nil, wenn es keinen Beleg
  # gibt oder er einen Verein nennt, der gar nicht zur Auswahl steht (der Normalfall
  # "Wechsel nach der letzten Lizenz").
  #
  # `.last` und nicht `.first`: Fuehren mehrere offene Eintraege zu demselben belegten
  # Verein, entscheidet unter ihnen wieder das Datum wie im Rest der Methode.
  # Endet die Zugehoerigkeit spaetestens am Stichtag? Ein Ende in der Zukunft laeuft heute
  # noch und zaehlt deshalb nicht dazu, ein unlesbares Datum ebenso wenig: `valid_time?`
  # meldet es bereits nach Sentry, und hier eine zweite Auslegung dafuer zu erfinden wuerde
  # den Eintrag stillschweigend entwerten.
  def _endet_bis_zum_stichtag?(valid_until, deadline)
    return false if valid_until.blank?

    Date.parse(valid_until.to_s) <= deadline.to_date
  rescue ArgumentError, TypeError
    false
  end

  # Die Kandidaten ohne die Vereine mit laufender Freigabe, und ob das allein entschieden
  # hat (genau einer bleibt). Bleibt keiner -- Freigaben an alle --, bleibt die Auswahl
  # unveraendert und es gilt das Verhalten von vorher.
  #
  # Ein genehmigter Antrag zaehlt nicht, wenn sein Freigabe-Eintrag in `clubs` schon
  # abgelaufen ist: Der Eintrag ist der massgebliche Beleg, der Antrag nur Ersatz, wo der
  # Eintrag fehlt. Sonst wirkte eine am 15.07. ausgelaufene Freigabe bis zur Umstellung
  # der Saison weiter.
  def _ohne_freigabe_vereine(kandidaten, entries, release_club_ids)
    antraege = release_club_ids.to_set(&:to_i) - _abgelaufene_freigabe_club_ids(entries)
    freigegeben = _freigabe_club_ids(entries) | antraege
    uebrig = kandidaten.reject { |c| freigegeben.include?(c['club_id'].to_i) }
    return [kandidaten, false] if uebrig.empty? || uebrig.size == kandidaten.size

    [uebrig, uebrig.size == 1]
  end

  # Vereine mit einer heute laufenden Freigabe: `clubs`-Eintrag mit ausdruecklichem
  # `home_club: false`, ohne Ende oder mit Ende heute oder spaeter. Eine abgelaufene
  # Freigabe belegt nichts mehr.
  def _freigabe_club_ids(entries)
    Array(entries).filter_map do |c|
      next unless c.is_a?(Hash) && c.key?('home_club')
      next unless ActiveModel::Type::Boolean.new.cast(c['home_club']) == false

      ende = self.class.effective_valid_until(c)
      next unless ende.blank? || self.class._ende_in_der_zukunft?(ende)

      c['club_id'].to_i
    end.to_set
  end

  # Vereine, fuer die es nur abgelaufene Freigabe-Eintraege gibt (keinen laufenden).
  def _abgelaufene_freigabe_club_ids(entries)
    freigaben = Array(entries).select do |c|
      c.is_a?(Hash) && c.key?('home_club') && ActiveModel::Type::Boolean.new.cast(c['home_club']) == false
    end
    freigaben.map { |c| c['club_id'].to_i }.to_set - _freigabe_club_ids(entries)
  end

  def _belegter_eintrag(kandidaten, beleg_club_id)
    return nil if beleg_club_id.nil?

    kandidaten.select { |c| c['club_id'].to_i == beleg_club_id.to_i }.last
  end

  # Der Verein, bei dem zuletzt eine Lizenz ERTEILT wurde, oder nil, wenn sich das nicht
  # zweifelsfrei sagen laesst.
  #
  # nil heisst also nicht nur "keine erteilte Lizenz im Bestand", sondern jeder Zweifel:
  # ein Erteilungszeitpunkt, der sich nicht lesen laesst, zwei Erteilungen bei
  # verschiedenen Vereinen im selben Augenblick, eine Kennung, die keine Zahl ist, ein
  # geloeschtes Team, ein Team ohne Verein. In all diesen Faellen faellt die Auswahl auf
  # die Datumsregel zurueck, also auf genau das Verhalten von vor dieser Aenderung. Das ist
  # die einzige Richtung, in die der Zweifel aufgeloest werden darf: Ein Beleg, der sich
  # irrt, benennt mit voller Bestimmtheit den falschen Verein, und niemand sieht es.
  #
  # Massgeblich ist der Zeitpunkt der Erteilung, nicht der heutige Status der Lizenz. Eine
  # spaeter wegen eines Transfers ungueltig gewordene Lizenz belegt weiterhin, dass die
  # Person damals fuer diesen Verein spielberechtigt war, und genau darum geht es hier.
  #
  # Verglichen wird ueber geparste Zeitpunkte statt ueber die Zeichenkette: Die
  # Verlaufseintraege tragen ihren jeweiligen UTC-Offset, sodass "…T23:59:00.000+02:00"
  # lexikalisch VOR "…T18:25:00.000+00:00" liegt, obwohl es der spaetere Zeitpunkt ist.
  #
  # Ein Erteilungszeitpunkt, der sich nicht lesen laesst, macht den GESAMTEN Beleg
  # unbrauchbar, statt nur diesen einen Eintrag zu ueberspringen. Ueberspringen waere
  # gefaehrlicher als es aussieht: Ist ausgerechnet die juengste Erteilung unlesbar, ruecht
  # eine aeltere an ihre Stelle und die Regel benennt den Verein, den die Person verlassen
  # hat. Fehlt der Zeitstempel ganz, gilt dasselbe -- und das ist keine Theorie, der
  # Altdaten-Import baut die Historie mit `compact` und laesst `created_at` weg, wenn die
  # Quelle keinen Zeitpunkt hatte (siehe `LegacyImport::Transformer` und
  # `License.grace_period_anchor`).
  def _last_approved_license_club_id(licenses)
    belege = []

    Array(licenses).each do |license|
      next unless license.is_a?(Hash)

      Array(license['history']).each do |eintrag|
        next unless eintrag.is_a?(Hash) && eintrag['license_status_id'].to_i == License::APPROVED

        zeit = _parse_zeitpunkt(eintrag['created_at'])
        return nil if zeit.nil?

        belege << [zeit, Integer(license['team_id'].to_s, exception: false)]
      end
    end
    return nil if belege.empty?

    _eindeutiger_club(belege)
  end

  # Der Verein der juengsten Erteilung -- aber nur, wenn er eindeutig ist.
  #
  # `Integer(..., exception: false)` statt `to_i`: `to_i` macht aus einer Kennung wie
  # "980190968abc" klaglos eine gueltige Zahl und schlaegt damit bei einem beschaedigten
  # Wert auf ein echtes, fremdes Team durch. Die Kennung liegt in JSONB und ist nicht
  # typgarantiert, "42" ist Bestand, "42abc" waere ein Fund.
  def _eindeutiger_club(belege)
    juengste = belege.max_by(&:first).first
    team_ids = belege.select { |zeit, _| zeit == juengste }.map(&:last).uniq
    return nil if team_ids.any?(&:nil?)

    gefunden = Team.where(id: team_ids).pluck(:id, :club_id).to_h
    clubs = team_ids.map { |id| gefunden[id] }
    # Ein geloeschtes Team oder eines ohne Verein laesst sich nicht zuordnen, und zwei
    # Erteilungen in derselben Sekunde bei verschiedenen Vereinen sind kein Beleg, sondern
    # ein Gleichstand. Sammelimporte teilen sich regelmaessig einen Zeitstempel.
    return nil if clubs.any?(&:nil?) || clubs.uniq.size != 1

    clubs.first
  end

  # Der Zeitstempel eines Verlaufseintrags, oder nil, wenn er sich nicht einordnen laesst.
  # Der Formatriegel und seine Begruendung stehen in LicenseEffectiveStatus.parse_time.
  def _parse_zeitpunkt(wert)
    LicenseEffectiveStatus.parse_time(wert)
  end

  # Lizenzen zusammenführen: bei gleichem team_id UND season_id die History-Arrays
  # mergen (dedupliziert), sonst als eigenständige Lizenz anhängen. Unterschiedliche
  # Saisons desselben Teams bleiben getrennte Einträge.
  # Lizenz-ID der Dublette → ID der Master-Lizenz, in der sie aufgeht (gleiches
  # Team, gleiche Saison; siehe _merge_licenses).
  def _merged_license_id_map(secondary_licenses, master_licenses)
    (secondary_licenses || []).each_with_object({}) do |lic, map|
      existing = (master_licenses || []).find do |l|
        l['team_id'].to_s == lic['team_id'].to_s && l['season_id'].to_s == lic['season_id'].to_s
      end
      sid = self.class.license_entry_id(lic)
      mid = existing && self.class.license_entry_id(existing)
      map[sid.to_s] = mid.to_s if sid && mid
    end
  end

  # Paare der Erst-/Zweitlizenz wandern mit (#1061), damit Tausche und
  # Korrekturen weiter zählen und sich über einen Merge nicht zurücksetzen
  # lassen. Hat der Master im selben Wettbewerb schon ein aktives Paar, wird das
  # der Dublette aufgelöst (zählt weiter als Kombination der Saison).
  def _move_gf_pairs!(master, id_map, user_id)
    GfLicensePair.where(player_id: id).find_each do |pair|
      if pair.active? && GfLicensePair.active_for(master.id, pair.season_id, pair.female)
        pair.dissolve!('merge', by: user_id)
      end
      pair.update!(player_id: master.id,
                   erst_license_id: id_map.fetch(pair.erst_license_id, pair.erst_license_id),
                   zweit_license_id: id_map.fetch(pair.zweit_license_id, pair.zweit_license_id))
    end
  end

  # Zweitlizenz- und Tauschanträge (#1063) ziehen mit, die Lizenz-IDs wie bei
  # den Paaren umgeschrieben. Hat der Master im selben Wettbewerb schon einen
  # offenen Antrag derselben Art, endet der der Dublette (Review 23.12.2026).
  def _move_gf_license_requests!(master, id_map, user_id)
    GfLicenseRequest.where(player_id: id).find_each do |request|
      if request.open? &&
         GfLicenseRequest.open.exists?(player_id: master.id, kind: request.kind, season_id: request.season_id,
                                       female: request.female)
        request.close!('withdrawn', by: user_id, reason: 'Profile zusammengeführt')
        closed = true
      end
      # Geht die neue Lizenz in einer Lizenz des Masters auf, gehört deren
      # Verlauf beiden Profilen: dann nicht zurückziehen.
      own_license = !id_map.key?(request.license_id.to_s)
      request.update!(player_id: master.id,
                      license_id: id_map.fetch(request.license_id, request.license_id),
                      existing_license_id: id_map.fetch(request.existing_license_id, request.existing_license_id))
      if closed && own_license
        master.gf_end_request_license!(request, user_id)
      elsif closed
        master.gf_drop_request_marker!(request)
      end
    end
  end

  # Kopien der Dublette verweisen auf ihre Quelle; geht die in einer Lizenz des
  # Masters auf, zeigt der Verweis auf diese (sonst endete die Kopie beim
  # nächsten Speichern als „Quelle fehlt“, Review 23.12.2026).
  def _remap_copy_sources!(merged, id_map)
    Array(merged).each do |lic|
      source = lic.is_a?(Hash) && lic[License::COPIED_FROM_KEY]
      lic[License::COPIED_FROM_KEY] = id_map[source.to_s] if source && id_map[source.to_s]
    end
  end

  # Ein Zweitlizenz-Antrag endet ohne Entscheidung (Merge, Unmerge): Die neue
  # Lizenz endet, sonst bliebe sie „beantragt“ und ließe sich ohne
  # Zustimmungen erteilen. Kostenfrei (Festlegung 23.12.2026): Die Bereinigung
  # durch den Admin löst keine Gebühr aus. Eine nie erteilte Lizenz der
  # laufenden Saison wird kostenfrei abgelehnt, ein nicht versandter
  # Express-Zuschlag entfällt. Nur, wenn die Lizenz noch auf diesen Antrag
  # verweist und kein anderer offener Antrag an ihr hängt.
  #
  # `require_marker: false` beim Trennen eines Antrags über beide Profile: Der
  # Verweis stand an der Kopie im Master, die Lizenz der Dublette kommt ohne
  # ihn zurück.
  def gf_end_request_license!(request, user_id, require_marker: true)
    return unless request.second_license?
    return if GfLicenseRequest.open.where(player_id: id, license_id: request.license_id.to_s).exists?

    license = license_by_id(request.license_id)
    return unless license && gf_base_status(license) == License::REQUESTED
    return if require_marker && license[GfLicenseRequest::LICENSE_KEY].to_s != request.id.to_s

    license.delete(GfLicenseRequest::LICENSE_KEY)
    free = License.free_rejectable?(license)
    entry = { 'license_status_id' => free ? License::DENIED : License::WITHDRAWN, 'created_by' => user_id,
              'created_at' => Time.current.iso8601, 'reason' => request.decision_reason }
    entry[License::FREE_REJECTION_KEY] = true if free
    if license['express'].present? && !request.data['express_notified']
      license['express'] = false
      entry[License::EXPRESS_WAIVED_KEY] = true
    end
    (license['history'] ||= []) << entry
    save!(validate: false)
  end
  public :gf_end_request_license!

  # Verweis auf einen beendeten Antrag entfernen (die Lizenz der Dublette ging
  # in einer Lizenz des Masters auf, _merge_license_extras! hat ihn übernommen).
  def gf_drop_request_marker!(request)
    license = license_by_id(request.license_id)
    return unless license && license[GfLicenseRequest::LICENSE_KEY].to_s == request.id.to_s

    license.delete(GfLicenseRequest::LICENSE_KEY)
    save!(validate: false)
  end
  public :gf_drop_request_marker!

  def _merge_licenses(secondary_licenses, master_licenses)
    result = (master_licenses || []).map(&:deep_dup)

    (secondary_licenses || []).map(&:deep_dup).each do |lic|
      existing = result.find do |l|
        l['team_id'].to_s == lic['team_id'].to_s && l['season_id'].to_s == lic['season_id'].to_s
      end
      if existing
        # Sortiert wird ueber LicenseEffectiveStatus.sort_key, also nach geparstem
        # Zeitpunkt und erst bei Gleichstand nach der Zeichenkette -- derselbe
        # Schluessel, mit dem die Leser den juengsten Eintrag bestimmen. Genau hier treffen die Verlaufseintraege zweier Profile aufeinander,
        # und damit die Stelle im Bestand, an der verschiedene UTC-Offsets am
        # wahrscheinlichsten sind: "…T23:59+02:00" steht lexikalisch VOR "…T22:25+00:00" und
        # ist doch der spaetere Zeitpunkt. Da der geltende Lizenzstatus ueberall als der
        # LETZTE Eintrag gelesen wird, koennte eine geloeschte Lizenz sonst aus der
        # Zusammenlegung wieder als erteilt hervorgehen. Ein unlesbarer Zeitstempel sortiert
        # nach vorn, wie vorher auch.
        existing['history'] = ((existing['history'] || []) + (lic['history'] || []))
                              .uniq { |h| [h['created_at'].to_s, h['license_status_id'].to_s] }
                              .sort_by { |h| LicenseEffectiveStatus.sort_key(h) }
        _merge_license_extras!(existing, lic)
      else
        if result.any? { |l| self.class.license_entry_id(l) && self.class.license_entry_id(l) == self.class.license_entry_id(lic) }
          # Gleiche ID, anderes Team (api#1065): Der Master hätte danach zwei Lizenzen
          # mit derselben ID, und Kopien, Paare und die Rückabwicklung des Merges
          # zeigten auf die falsche. Kommt im Bestand nicht vor; lieber verweigern.
          raise ArgumentError, "Lizenz-ID #{self.class.license_entry_id(lic).to_s[0, 8]} steht an beiden Profilen " \
                               'in verschiedenen Teams; bitte vor dem Zusammenführen prüfen'
        end
        result << lic
      end
    end

    result
  end

  # Bei gleichem Team und gleicher Saison übernahm `_merge_licenses` früher nur den
  # Statusverlauf. Erst-/Zweitlizenz-Rolle, ihr Verlauf (auch Tauscheinträge),
  # Gültigkeit und Express-Kennzeichen der Dublette gingen verloren (api#1065).
  # Über einen Merge ließe sich so der Tauschzähler aus #891 zurücksetzen.
  def _merge_license_extras!(existing, lic)
    history = Array(existing['gf_role_history']) + Array(lic['gf_role_history'])
    if history.any?
      existing['gf_role_history'] = history.uniq { |h| [h['created_at'].to_s, h['gf_role'].to_s, h['source'].to_s] }
                                           .sort_by { |h| h['created_at'].to_s }
    end
    existing['gf_role'] = lic['gf_role'] if existing['gf_role'].blank? && lic['gf_role'].present?
    if lic['valid_until'].present? && (existing['valid_until'].blank? || lic['valid_until'].to_s > existing['valid_until'].to_s)
      existing['valid_until'] = lic['valid_until']
    end
    existing['express'] = lic['express'] if existing['express'].blank? && lic['express'].present?
    # Antragsverweis (#1063): Ein mitgezogener offener Antrag zeigt nach dem
    # Umschreiben auf diese Lizenz; ohne Verweis gälte sie als spielberechtigt.
    key = GfLicenseRequest::LICENSE_KEY
    existing[key] = lic[key] if existing[key].blank? && lic[key].present?
  end

  # Referenzen in Spielen (players, starting_players, awards – Hash- und
  # Legacy-Array-Format) von der Secondary auf den Master umschreiben.
  # Events referenzieren Spieler über die Trikotnummer und werden durch das
  # Umschreiben von players automatisch korrekt aufgelöst.
  def _rewrite_player_game_references(master_id)
    secondary_id = id

    Game.referencing_player(secondary_id).find_each do |game|
      changed = false

      %w[home guest].each do |side|
        game.players&.dig(side)&.each do |p|
          next unless p['player_id'] == secondary_id

          p['player_id'] = master_id
          changed = true
        end
      end

      changed = _rewrite_position_map(game.starting_players, secondary_id, master_id) || changed
      changed = _rewrite_position_map(game.awards, secondary_id, master_id) || changed

      game.save!(validate: false) if changed
    end
  end

  # starting_players/awards liegen entweder als {"home" => {"goal" => id, ...}}
  # (Normalformat) oder als {"home" => [{"player_id" => id, ...}]} (Legacy) vor.
  def _rewrite_position_map(container, old_id, new_id)
    return false if container.blank?

    changed = false
    %w[home guest].each do |side|
      entry = container[side]
      next if entry.blank?

      if entry.is_a?(Hash)
        entry.each do |key, value|
          next unless value == old_id

          entry[key] = new_id
          changed = true
        end
      elsif entry.is_a?(Array)
        entry.each do |e|
          next unless e.is_a?(Hash) && e['player_id'] == old_id

          e['player_id'] = new_id
          changed = true
        end
      end
    end
    changed
  end

  def _blank_security_id?(value)
    value.blank? || value == PLACEHOLDER_SECURITY_ID
  end

  # Kommen self und master gemeinsam in mindestens einer Aufstellung vor? Dann
  # würde ein Merge einen doppelten player_id-Eintrag im selben Spiel erzeugen.
  def _shares_game_with?(master)
    shared = Game.referencing_player(id).to_a & Game.referencing_player(master.id).to_a
    shared.any? { |game| game.player_in_lineup?(id) && game.player_in_lineup?(master.id) }
  end

  # Alle Kind-Datensätze mit player_id-Fremdschlüssel auf den Master umhängen.
  # Gibt die Verknüpfungen zurück, die wegen Unique-Index-Kollision am Secondary
  # verbleiben mussten (aktiver Transfer-Antrag, identisches Lizenzdokument).
  def _repoint_player_associations(master_id)
    secondary_id = id

    Transfer.where(player_id: secondary_id).update_all(player_id: master_id)
    PlayerChangeRequest.where(player_id: secondary_id).update_all(player_id: master_id)
    PlayerSuspension.where(player_id: secondary_id).update_all(player_id: master_id)

    _repoint_transfer_requests(secondary_id, master_id) +
      _repoint_license_documents(secondary_id, master_id)
  end

  ACTIVE_TRANSFER_REQUEST_STATUSES = %w[pending_club pending_player pending_lv scheduled].freeze

  # Zwei partielle Unique-Indizes, nicht mehr einer: höchstens ein aktiver
  # TRANSFER pro Spieler, und höchstens eine aktive FREIGABE pro Spieler und
  # Zielverein. Beide Regeln werden hier nachgebildet, weil ein Verstoß am
  # `update_columns` in eine RecordNotUnique und damit mitten in den Merge
  # liefe.
  #
  # Freigaben auf verschiedene Vereine wandern deshalb alle mit; vor der
  # Aufteilung der Indizes blieb ab dem zweiten aktiven Antrag jeder weitere am
  # Secondary hängen, auch wenn er mit dem des Masters nie kollidiert hätte.
  def _repoint_transfer_requests(secondary_id, master_id)
    scope = TransferRequest.where(player_id: secondary_id)
    scope.where.not(status: ACTIVE_TRANSFER_REQUEST_STATUSES).update_all(player_id: master_id)

    master_active = TransferRequest.where(player_id: master_id,
                                          status: ACTIVE_TRANSFER_REQUEST_STATUSES)
    master_has_active_transfer = master_active.where(request_type: 'transfer').exists?
    master_release_club_ids = master_active.where(request_type: 'release')
                                           .pluck(:requesting_club_id).to_set

    skipped = []
    scope.where(status: ACTIVE_TRANSFER_REQUEST_STATUSES).find_each do |tr|
      if tr.request_type == 'release'
        if master_release_club_ids.include?(tr.requesting_club_id)
          Rails.logger.warn(
            "merge_into!: aktiver Freigabe-Antrag ##{tr.id} bleibt bei Spieler ##{secondary_id} " \
            "(Master ##{master_id} hat bereits einen aktiven Freigabe-Antrag auf Verein " \
            "##{tr.requesting_club_id})"
          )
          skipped << { type: 'transfer_request', id: tr.id }
          next
        end

        tr.update_columns(player_id: master_id)
        master_release_club_ids << tr.requesting_club_id
        next
      end

      if master_has_active_transfer
        Rails.logger.warn(
          "merge_into!: aktiver Transfer-Antrag ##{tr.id} bleibt bei Spieler ##{secondary_id} " \
          "(Master ##{master_id} hat bereits einen aktiven Transfer-Antrag)"
        )
        skipped << { type: 'transfer_request', id: tr.id }
        next
      end

      tr.update_columns(player_id: master_id)
      master_has_active_transfer = true
    end
    skipped
  end

  def _repoint_license_documents(secondary_id, master_id)
    # Nur aktive Zeilen kollidieren: Der Eindeutigkeits-Index gilt seit der
    # Archivierung nur noch fuer sie.
    existing = LicenseDocument.active.where(player_id: master_id)
                              .pluck(:license_id, :document_type).to_set
    skipped = []
    LicenseDocument.where(player_id: secondary_id).find_each do |doc|
      key = [doc.license_id, doc.document_type]
      if doc.archived_at.nil? && existing.include?(key)
        Rails.logger.warn(
          "merge_into!: Lizenzdokument ##{doc.id} bleibt bei Spieler ##{secondary_id} " \
          "(Master ##{master_id} hat ein identisches Dokument)"
        )
        skipped << { type: 'license_document', id: doc.id }
        next
      end

      doc.update_columns(player_id: master_id)
      existing << key if doc.archived_at.nil?
    end
    skipped
  end
end
