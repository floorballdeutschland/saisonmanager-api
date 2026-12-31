class Team < ApplicationRecord
  belongs_to :league
  belongs_to :club
  # Vorrundenteam einer eigenen Fortführungs-Mannschaft (api#1065). Gesetzt von der
  # SBK in der Ligamaske; LeaguePrerounds#preround_team_matches zieht es der
  # Heuristik über Verein, Name und Kürzel vor.
  belongs_to :preround_team, class_name: 'Team', optional: true

  validates :name, presence: true
  validate :syndicate_partners_need_flag

  # Zugehörigkeit zu Liga, Pokal, Verein und Vorrunde ist nachvollziehbar
  # (api#891): Sie entscheidet über Wettbewerb und Rolle der Lizenzen.
  has_paper_trail only: %w[name league_id club_id cup_leagues syndicate syndicate_clubs preround_team_id]
  after_update_commit :reconcile_gf_roles_after_change

  # Vier Zeichen wie beim Verein, plus Leerzeichen und römische Nummer für die
  # weiteren Mannschaften ("BW96 III"). Auf Produktion tragen 104 der 502
  # Mannschaften der laufenden Saison bereits ein Leerzeichen im Kürzel.
  #
  # Acht und nicht sieben, weil die dritte Mannschaft drei Zeichen für die
  # Nummer braucht. Bei sieben wäre "BW96 III" auf "BW96 II" gekappt worden und
  # hätte auf der Anzeigetafel wie die zweite Mannschaft geheißen – genau die
  # Verwechslung, die diese Änderung beseitigt.
  SHORT_NAME_MAX = 8

  # `if:` statt unbedingt: Bestandswerte sind länger als die neue Grenze, und
  # eine unbedingte Prüfung hätte jedes Speichern dieser Mannschaft blockiert –
  # auch dort, wo das Kürzel gar nicht vorkommt. Ein Teammanager, der nur die
  # Feedback-Kontaktadresse setzt (UserRefereeFeedbackSettingsController), wäre
  # an einer Meldung über das Kürzel hängengeblieben, das er selbst nicht
  # bearbeiten kann. Bei einer neu angelegten Mannschaft gilt das Kürzel als
  # geändert, die Prüfung greift also. Die Liga-Kopie übernimmt überlange
  # Altkürzel deshalb nicht (LeaguesController#copyable_team_short_name),
  # sonst rollte eine einzige solche Mannschaft die ganze Kopie zurück.
  validates :short_name, length: { maximum: SHORT_NAME_MAX },
                         allow_blank: true, if: :short_name_changed?

  # Siehe Game: Einladungen zum Schiri-Feedback dürfen ihr Spiel bzw. ihre
  # Mannschaft nicht überleben (gültiger Token plus Mailadresse).
  has_many :referee_feedback_invitations, dependent: :destroy
  has_many :referee_feedback_dismissals, dependent: :delete_all

  has_one_attached :logo

  # Mannschaften eines Vereins: als führender Verein oder als Partner einer
  # Spielgemeinschaft. Partner zählen nur bei gesetztem `syndicate`, dieselbe
  # Lesart wie Team#all_club_ids (api#891 Abschnitt 4).
  scope :by_club_id, lambda { |cid|
    where(club_id: cid).or(Team.where('teams.syndicate AND ? = ANY (teams.syndicate_clubs)', cid))
  }
  # "Aktuelle Saison" = Teams, deren Liga in der aktuellen Saison (season_id) liegt.
  # Subquery statt joins, damit nachgelagerte .where(id:/club_id:) eindeutig bleiben.
  # (Früher: league_id >= Setting.current_min_league — eine reine ID-Schwelle, die
  # frisch importierte Alt-Saisons mit hohen league_ids fälschlich als aktuell
  # einstufte; season_id ist die korrekte Abgrenzung.)
  scope :current_season, -> { where(league_id: League.current_season.select(:id)) }

  def tasks
    Task.where('home_team = ? OR guest_team = ?', id, id)
  end

  def all_league_ids
    [cup_leagues, league_id].compact.flatten
  end

  def leagues
    League.where(id: all_league_ids)
  end

  # Die Ligen dieser Mannschaft, die zur Saison ihrer Hauptliga gehören.
  #
  # `cup_leagues` ist ein Integer-Array ohne Fremdschlüssel und ohne
  # Saisonbindung: Der Eintrag bleibt stehen, bis ihn jemand entfernt, auch wenn
  # der Wettbewerb längst gespielt ist. Eine solche Altliga darf für einen Antrag
  # der laufenden Saison keine Regeln setzen, weder die Zustimmungspflicht noch
  # Pflichtdokumente. Die Lizenz wird ohnehin mit der Saison der Hauptliga
  # gestempelt (PlayersController#request_license).
  #
  # `season_id` ist eine Textspalte, deshalb per String vergleichen und nicht per
  # Range: numerisch gedacht wäre `'2'` kleiner als `'18'`, als Text ist es größer.
  #
  # Ohne lesbare Saison an der Hauptliga bleibt nur sie selbst übrig: Der
  # Vergleich hätte dann keinen Anker, aber die Hauptliga ist unstrittig zuständig.
  # `season_id` trägt zwar `validates presence`, die Spalte ist aber nullable und
  # Altdaten-Importe sind hier historisch der Grund für solche Werte.
  def season_leagues
    return [] if league.nil?

    season = league.season_id
    return [league] if season.blank?

    leagues.to_a.select { |l| l.season_id.to_s == season.to_s }
  end

  # Die Liga, die die Elternzustimmung verlangt – oder nil, wenn keine sie
  # verlangt. Deshalb reicht ein Ja/Nein nicht: Antragsformular und Art.-13-Mail
  # müssen dieselbe Liga benennen, sonst liest die gesetzliche Vertretung im
  # Formular von der einen und in der Mail von der anderen.
  #
  # Die Hauptliga zuerst und ohne Umweg über den Saisonfilter: Sie ist der
  # Regelfall, und ihre Zuständigkeit darf nicht an einem Feld hängen, das mit der
  # Zustimmung nichts zu tun hat. Trägt sie das Flag, ist die Frage entschieden.
  #
  # Erst danach die Pokal-Ligen derselben Saison. Ohne den Vorrang der Hauptliga
  # entschied der default_scope von League (season_id, game_operation_id,
  # order_key), und der stellt Pokal-Ligen fremder Verbände je nach
  # game_operation_id vor die eigene Hauptliga.
  #
  # `detect` statt eines sortierten Durchlaufs: `Array#sort_by` ist in MRI nicht
  # stabil und wirft ab acht gleichrangigen Elementen die Reihenfolge
  # durcheinander. Ausgerechnet in einer Methode, die Bestimmtheit herstellen
  # soll, waere das die falsche Grundlage.
  def parental_consent_league
    return nil if league.nil?
    return league if league.parental_consent_required

    season_leagues.detect(&:parental_consent_required)
  end

  # Die Liga, wegen der eine Expresslizenz beantragt werden kann – oder nil, wenn
  # keine sie erlaubt. Gleiche Ausgangslage wie bei parental_consent_league
  # (siehe oben), nur mit schwererer Folge: Diese Liga bestimmt, welche SBK die
  # Benachrichtigung erhält und welcher Verband damit die Zusatzkosten der
  # Expresslizenz nach Gebührenordnung stellt.
  #
  # Zwei Filter, und der erste ist der wichtigere:
  #
  # 1. Nur Ligen der Saison der Hauptliga. `League#express_license_window_open?`
  #    prüft `(erster Spieltag - heute) <= 3` ohne Untergrenze, eine Liga ist nach
  #    ihrem ersten Spieltag also dauerhaft "offen". Ein liegengebliebener Eintrag
  #    in `cup_leagues` aus einer vergangenen Saison erfüllt die Bedingung damit
  #    immer, während die Hauptliga der laufenden Saison bis drei Tage vor ihrem
  #    ersten Spieltag zu ist – genau in der Zeit, in der die Vereine lizenzieren.
  #    Ohne diesen Filter zöge der Alt-Eintrag den Antrag an einen Verband, mit
  #    dem die Mannschaft in dieser Saison nichts zu tun hat. Die Lizenz selbst
  #    wird ohnehin mit der Saison der Hauptliga gestempelt
  #    (PlayersController#request_license), eine andere Saison hat hier also
  #    nichts zu entscheiden. Ohne Hauptliga fehlt der Anker und es wird nichts
  #    gewählt.
  #
  # 2. Innerhalb der Saison hat die Hauptliga Vorrang. Ohne ihn entschiede der
  #    default_scope von League (`season_id, game_operation_id, order_key`), und
  #    der stellt bei gleicher Saison Pokal-Ligen fremder Verbände je nach
  #    `game_operation_id` vor die eigene Hauptliga.
  #
  # Zwei `detect` statt einer Sortierung, gleiche Begründung wie oben bei
  # parental_consent_league.
  #
  # `season_id` ist eine Textspalte, deshalb per String vergleichen und nicht per
  # Range: numerisch gedacht wäre `'2'` kleiner als `'18'`, als Text ist es größer.
  #
  # Kein `today:`-Parameter, obwohl League#express_license_possible? einen hat: Er
  # hätte hier keinen Aufrufer und keinen Test, und eine ungenutzte Signatur weckt
  # den Eindruck, das Datum wäre an dieser Stelle eine Entscheidung. Wer die
  # Fenstergrenzen prüfen will, tut das an League, wo sie berechnet werden.
  def express_license_league
    season = league&.season_id
    return nil if season.blank?

    candidates = leagues.to_a.select { |l| l.season_id.to_s == season.to_s }
    candidates.detect { |l| l.id == league_id && l.express_license_possible? } ||
      candidates.detect(&:express_license_possible?)
  end

  def licenses
    Player.find_by_team_id(id)
  end

  # Mannschaft der Hauptrunde (api#891): Eine eigene Mannschaft einer
  # Fortführung führt über ihr Vorrundenteam (gespeichert, sonst Heuristik,
  # #1065) zurück, rekursiv bei mehrstufigen Fortführungen (#1079). Eine
  # Mannschaft, die selbst weiterspielt (über cup_leagues), ist ihre eigene
  # Hauptrunde. Ohne Vorrundenteam (neu eingestiegen) ebenso.
  def main_round_team
    preround_chain.last
  end

  # Die Kette bis zur Hauptrunde (#1079), beginnend mit dieser Mannschaft: je
  # Stufe der unmittelbare Vorgänger, gespeichert vor Heuristik. Zyklen enden.
  def preround_chain
    preround_chain_steps.map(&:first)
  end

  # Wie preround_chain, je Stufe mit der Art der Zuordnung: nil für diese
  # Mannschaft, sonst :stored oder :heuristic.
  def preround_chain_steps
    steps = [[self, nil]]
    loop do
      pre, kind = steps.last.first.immediate_preround_step
      break if pre.nil? || steps.any? { |t, _| t.id == pre.id }

      steps << [pre, kind]
    end
    steps
  end

  # Unmittelbarer Vorgänger in der Fortführung und wie er feststeht:
  # [Team, :stored | :heuristic] oder [nil, nil].
  def immediate_preround_step
    return [nil, nil] if id.nil? || without_preround?

    lg = league
    return [nil, nil] if lg.nil? || lg.preround_league_ids.empty?
    return [preround_team, :stored] if preround_team

    pre = lg.preround_team_matches(current_teams: [self])[id]
    pre.nil? || pre.id == id ? [nil, nil] : [pre, :heuristic]
  end

  # Von der SBK als „neu, ohne Vorrunde“ gekennzeichnet (#1079): Das
  # Vorrundenteam zeigt auf die Mannschaft selbst. Sie ist ihre eigene
  # Hauptrunde, die Heuristik schlägt nichts vor.
  def without_preround?
    preround_team_id.present? && preround_team_id == id
  end

  # Hauptliga oder Pokalligen geändert: Rollen der Lizenzen neu abgleichen
  # (api#891 Abschnitt 2), ohne Mails.
  def reconcile_gf_roles_after_change
    return unless saved_changes.keys.intersect?(%w[league_id cup_leagues])

    GfRoleReconciliation.reconcile_team_ids!([id], reason: "team #{id}")
  end

  # Die Kette über gespeicherte Vorrundenteams (#1065), beginnend mit dieser
  # Mannschaft. Ohne Heuristik: Antrag in einer Fortführung und Sperren auf
  # Kopien (api#891 Abschnitt 7) folgen nur der festgelegten Zuordnung.
  def stored_preround_chain
    chain = [self]
    while (pre = chain.last.preround_team) && chain.none? { |t| t.id == pre.id }
      chain << pre
    end
    chain
  end

  # Mannschaft der Hauptrunde nach der gespeicherten Zuordnung.
  def stored_main_round_team
    stored_preround_chain.last
  end

  # Hauptliga der Hauptrunde: Liga-Kennung, Ligaklasse und Zuständigkeit
  # hängen an ihr (api#891 Abschnitt 6 und 8).
  def main_round_league
    main_round_team.league
  end

  # Die Vereine der Mannschaft: führender Verein und, bei einer
  # Spielgemeinschaft, ihre Partner. Die eine Lesart für Lizenzantrag,
  # Transfer, Freigabe und Vereinsansichten (api#891 Abschnitt 4).
  def all_club_ids
    ids = [club_id]
    ids += syndicate_clubs if syndicate && syndicate_clubs

    ids.uniq
  end

  def all_clubs
    Club.where(id: all_club_ids)
  end

  def self.teams_by_season(season_id)
    League.where(season_id:).map(&:teams).flatten.uniq
  end

  def logo_url
    # Proxy- statt Redirect-Route: stabile URL, die der Browser behalten kann.
    # Ausfuehrliche Begruendung in app/models/concerns/league_logo.rb.
    Rails.application.routes.url_helpers.rails_storage_proxy_path(logo, only_path: true) if logo.attached?
  end

  def logo_small_url
    return nil unless logo.attached?

    # Wie logo_url die Proxy-Route, hier fuer die Variante: Der Direct-Helfer
    # rails_representation_path folgt ActiveStorage.resolve_model_to_route
    # (Standard :rails_storage_redirect) und erzeugt damit
    # representations/redirect -- dasselbe Zwei-Sprung-Muster mit
    # Fuenf-Minuten-Frist wie bei den grossen Logos.
    #
    # Diese kleinen Wappen sind die zahlenmaessig wichtigeren: Spielpaarungen,
    # Begegnungen, naechste Spiele, Spielhistorie und die Ranglistentabelle
    # rendern durchweg *_small_logo. Ein Spielplan mit zwoelf Begegnungen
    # zieht vierundzwanzig davon und nur eine Handvoll grosser.
    Rails.application.routes.url_helpers.rails_storage_proxy_path(
      logo.variant(resize_to_fit: [100, 100]),
      only_path: true
    )
  end

  def logo_url_fallback
    return logo_url if logo_url.present?

    club&.logo_url
  end

  def logo_small_url_fallback
    return logo_small_url if logo_small_url.present?

    club&.logo_small_url
  end

  # Der Streamschlüssel ist ein Geheimnis: Wer ihn hat, sendet auf den
  # Verbandskanal. Er darf nicht über eine pauschale Serialisierung nach außen
  # gelangen -- ein `render json: team` irgendwo im Verwaltungsbereich reicht,
  # und er steht in einer Antwort, die auch ein Vereinsmanager sieht. Deshalb
  # fliegt er hier grundsätzlich aus as_json/to_json; die gepflegten Hashes
  # (#full_hash, #ticker_hash) zählen ihre Felder ohnehin einzeln auf und führen
  # ihn nicht. Wer ihn ausliefern darf, liest ihn ausdrücklich über #stream_key.
  # Vorbild ist Game#serializable_hash für die Schiedsrichternotiz.
  STREAM_KEY_ATTRIBUTES = %w[stream_key].freeze

  def serializable_hash(options = nil)
    options = (options || {}).dup
    options[:except] = Array(options[:except]) + STREAM_KEY_ATTRIBUTES unless options[:only]
    super(options)
  end

  def full_hash(with_contact_person = false)
    h = {
      id:,
      name:,
      short_name:,
      logo: logo_url,
      league_id:,
      cup_leagues:,
      club_id:,
      league_name: league&.name,
      league_short_name: league&.short_name,
      game_operation_id: league&.game_operation&.id,
      game_operation_name: league&.game_operation&.name,
      game_operation_short_name: league&.game_operation&.short_name,
      game_operation_slug: league&.game_operation&.slug,
      syndicate:,
      syndicate_clubs:,
      logo_url: logo_url_fallback,
      logo_small: logo_small_url_fallback
    }

    if with_contact_person
      h[:contact_email] = contact_email
      h[:contact_person] = contact_person
    end

    h
  end

  def licenses(full_license_hash = true, only_current_licenses = true, player_hash_type = :full)
    team_item = full_hash
    team_players = Player.find_by_team_id id

    team_item[:players] = []
    team_players.each do |player|
      player_item = player.some_hash(player_hash_type, full_license_hash, only_current_licenses)

      license = player.licenses.select { |l| l['team_id'].to_i == id }.first
      # license bzw. dessen history kann fehlen/leer sein (z. B. Preround-Kopie
      # ohne "beantragt"-Eintrag oder kein Team-Match) – dann bleiben die
      # Status-Felder nil statt die Team-Lizenzliste abzubrechen.
      history = license&.dig('history') || []

      # Anzeige: der juengste Eintrag, Sperre eingeschlossen (#725).
      last_status = LicenseEffectiveStatus.current_entry(license)
      last_status_id = last_status&.dig('license_status_id')
      last_status_code = last_status_id && License::NAMES[last_status_id.to_i]

      approved_at = (last_status['created_at'].to_datetime if last_status_id == 1)
      requests = history.select { |lh| lh['license_status_id'] == 2 }
      requested_at = requests.max_by { |h| LicenseEffectiveStatus.sort_key(h) }&.dig('created_at')&.to_datetime

      player_item[:team_license] = {
        license:,
        last_status:,
        last_status_id:,
        last_status_code:,
        approved_at:,
        requested_at:
      }

      team_item[:players] << player_item
    end

    team_item
  end

  # {
  #     shortName: String, // Kürzel, das wir verwenden, wenn kein Logo hinterlegt ist
  #     name: String,
  #     logoUrl: String
  #   }
  def ticker_hash
    {
      shortName: ticker_short_name,
      name:,
      logoUrl: logo_url
    }
  end

  # Kürzel für Ticker und Livestream-Overlay, in dieser Reihenfolge:
  # Mannschaft, sonst Verein, sonst Name.
  #
  # Der Verein als Zwischenstufe, weil 449 Mannschaften gar kein eigenes Kürzel
  # tragen; für die stand bisher der abgeschnittene Name auf der Anzeigetafel.
  # Der Name bleibt letzte Rettung: teams.short_name ist nullable, und ohne
  # Wert starb `slice` mit NoMethodError und riss die ganze Ticker-Antwort mit
  # (die v1-Route liefert alle Spiele einer Liga auf einmal, eine Mannschaft
  # ohne Kürzel machte also die komplette Anzeigetafel unbrauchbar).
  #
  # `.split(' ').first` ist bewusst entfallen: Es warf die römische Nummer weg,
  # "ETV II" wurde zu "ETV". Die zweite Mannschaft war damit auf der
  # Anzeigetafel nicht von der ersten zu unterscheiden.
  def ticker_short_name
    roh = short_name.presence || club&.short_name.presence || name
    roh.to_s.strip.slice(0, SHORT_NAME_MAX).strip
  end

  def user_permissions(user)
    perm = []

    go = league&.game_operation_id

    # we calculate the intersection between this and the users permissions
    #  e.g. [0,1] & [0] => [0]
    #  if we have a non empty array, the permission is present.
    global_or_go = go.present? ? [0, go] : [0]

    admin = user.permission_hash[:admin].present? && (global_or_go & user.permission_hash[:admin]).present?
    sbk = user.permission_hash[:sbk].present? && (global_or_go & user.permission_hash[:sbk]).present?

    # Der Verein der Mannschaft, im Spielverbund jeder beteiligte: `all_club_ids`
    # statt `club_id`. Dass damit jeder Verbund-Verein das gemeinsame Logo
    # setzen und auch überschreiben kann, ist gewollt – ein Verbund tritt als
    # eine Mannschaft an, und wer sie gemeinsam stellt, pflegt auch ihr Zeichen.
    vm = user.permission_hash[:vm].present? && user.permission_hash[:vm].intersect?(all_club_ids)

    # # edit league
    perm << :update_team if admin || sbk
    perm << :delete_team if admin || sbk

    # Beide bewusst getrennt von :update_team: Daran hängen Liga-Zuordnung,
    # Pokal-Ligen und der Verein, also der Spielbetrieb, und der bleibt beim
    # Verband. Wie die Mannschaft heißt und welches Zeichen sie trägt, ist
    # dagegen Vereinssache, wie beim Verein selbst (:update_own_club in
    # Club#user_permissions); der Verband darf beides weiterhin ebenfalls
    # pflegen.
    #
    # Für den Verein zusätzlich am Spielkalender: siehe #club_may_edit_info?.
    #
    # Kein eigenes Recht zum Entfernen des Logos: Wer ein abweichendes Logo
    # setzen darf, darf es auch zurücknehmen. Danach greift wieder das
    # Vereinslogo (#logo_url_fallback), ein Zustand ohne Zeichen entsteht dabei
    # nicht.
    vm_info = vm && club_may_edit_info?

    perm << :update_team_logo if admin || sbk || vm_info
    perm << :update_team_info if admin || sbk || vm_info

    perm
  end

  # Darf der Verein Name, Kürzel und Logo dieser Mannschaft ändern?
  #
  # Nur in der laufenden Saison. Die Maske listet ohnehin nur diese Mannschaften
  # (`Team.current_season`), der Endpunkt darf sich darauf aber nicht verlassen:
  # Ohne diese Prüfung benennt ein Verein über einen direkten Aufruf seine
  # Mannschaften vergangener Saisons um, und damit ändern sich rückwirkend
  # öffentlich archivierte Tabellen, Spielpläne und Spielberichte. Der Verband
  # behält den Zugriff über `:update_team`, denn eine Berichtigung im Archiv ist
  # seine Aufgabe.
  #
  # Innerhalb der Saison bis zum ersten Spieltag immer: Bis dahin steht kein
  # Ergebnis und kein Spielbericht unter dem alten Namen, und die Meldung ist
  # ohnehin noch in Bewegung. Danach entscheidet der Schalter des zuständigen
  # Landesverbands (`team_info_editable_during_season`, Standard an). Für
  # Verband und SBK gilt die Frist nicht, sie müssen eine Mannschaft auch mitten
  # in der Saison berichtigen können.
  #
  # Der Spieltag selbst zählt schon dazu: An dem Tag trägt die Mannschaft ihren
  # Namen auf Anzeigetafel, Spielbericht und Stream, und genau dort fällt eine
  # Änderung am spätesten auf. Gerechnet wird der Tag in `Europe/Berlin` und
  # nicht in der Serverzeitzone: Der Server läuft auf UTC, zwischen Mitternacht
  # und zwei Uhr deutscher Zeit wäre sonst noch der Vortag maßgeblich.
  #
  # Maßgeblich ist die Hauptliga, auch wenn die Mannschaft zusätzlich im Pokal
  # eines anderen Verbands antritt: Dort ist sie Gast, gemeldet ist sie hier.
  # Ohne Landesverband bleibt es innerhalb der Saison erlaubt. Die bundesweiten
  # Spielbetriebe tragen keinen (`game_operations.state_association_id` ist dort
  # NULL), für sie gibt es die Einstellung also nicht; das ist bei jedem
  # Schalter aus diesem Block so.
  #
  # Memoisiert, weil die Vereinsliste den Wert je Mannschaft zweimal braucht
  # (einmal über #user_permissions, einmal als Sperrbegründung) und beide
  # Zweige je eine Abfrage kosten: den Verbund über `settings_source` und die
  # Spieltage über `first_game_day_date`.
  def club_may_edit_info?(today: nil)
    berlin_today = Time.find_zone('Europe/Berlin').today
    today ||= berlin_today
    return @club_may_edit_info if today == berlin_today && defined?(@club_may_edit_info)

    # Eine Mannschaft ohne Liga hat weder Saison noch Spielplan. Sie steht nicht
    # in der Vereinsliste, und ihr Speichern liefe an `belongs_to :league`
    # ohnehin in eine Meldung, mit der ein Verein nichts anfangen kann.
    result =
      if league.nil? || league.season_id.to_s != Setting.current_season_id.to_s
        false
      else
        sa = league.state_association
        if sa.nil? || sa.effective_team_info_editable_during_season.present?
          true
        else
          # Erst hier den Spielplan lesen: Im Regelfall (Schalter an) spart das
          # die Abfrage ganz.
          first_day = league.first_game_day_date
          first_day.nil? || first_day > today
        end
      end

    @club_may_edit_info = result if today == berlin_today
    result
  end

  def self.add_teams_to_cup!(team_ids, cup_id)
    teams = Team.find(team_ids)

    teams.each do |team|
      team.cup_leagues ||= []
      team.cup_leagues << cup_id
      team.save
    end
  end

  def add_logo(force = false)
    return if !force && logo.attached?

    dir = Dir["tmp/logoteams/#{id}*.png"]
    return unless dir.present?

    path = dir.first
    filename = path.split('/').last

    logo.attach(io: File.open(path), filename:, content_type: 'image/png')
  end

  def self.add_logos
    teams = Team.all
    teams.each do |team|
      team.add_logo
    end
  end

  private

  # Ein fremder Verein in `syndicate_clubs` nur bei einer Spielgemeinschaft
  # (api#891 Abschnitt 4). Sonst lasen Lizenzantrag und Transfer dieselbe
  # Mannschaft verschieden.
  def syndicate_partners_need_flag
    return if syndicate
    return unless will_save_change_to_syndicate_clubs? || will_save_change_to_syndicate?

    fremde = Array(syndicate_clubs).map(&:to_i) - [club_id.to_i]
    return if fremde.empty?

    errors.add(:syndicate_clubs, 'nur für Spielgemeinschaften (Kennzeichen „Spielgemeinschaft“ setzen)')
  end
end
