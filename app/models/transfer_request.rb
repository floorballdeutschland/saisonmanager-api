class TransferRequest < ApplicationRecord
  STATUSES = %w[pending_club pending_player pending_lv scheduled approved
                rejected_by_club rejected_by_player rejected_by_lv revoked withdrawn expired].freeze

  # Die beiden Antragsarten. Validiert und nicht bloss dokumentiert, seit die
  # Eindeutigkeit am Spaltenwert haengt: Die partiellen Unique-Indizes greifen
  # nur bei genau diesen Literalen (siehe
  # 20260902100000_split_transfer_request_active_index). Ein dritter Wert --
  # 'Release' aus einem kuenftigen Import genuegte -- faellt aus BEIDEN
  # Indizes und aus `blocked_request_types` heraus und liesse damit beliebig
  # viele laufende Antraege je Spieler zu.
  REQUEST_TYPES = %w[transfer release].freeze

  # Offene Anträge ohne vollständige Genehmigung werden nach dieser Frist
  # automatisch annulliert (siehe rake transfers:expire / Status "expired").
  # Vorgabe 14 Tage, gepflegt in den Fristen (api#1062).
  def self.expire_after
    Setting.deadline_duration('transfer_request_expiry_days')
  end

  # Transfersperrfrist: Nach einem erfolgreich abgeschlossenen Transfer kann für
  # den Spieler für diesen Zeitraum (ab Abschlusszeitpunkt) kein neuer
  # Transferantrag gestellt werden. Freigaben (request_type "release") lösen die
  # Sperre nicht aus. Vorgabe 4 Wochen, gepflegt in den Fristen (api#1062).
  def self.lock_period
    Setting.deadline_duration('transfer_lock_weeks')
  end

  # Die Konten, die an einem Antrag gehandelt haben können. Auswahl und
  # Reihenfolge spiegeln die Statusmaschine.
  #
  # Nicht darin, weil es dazu kein Konto gibt: der Fristablauf (#expire!, läuft
  # aus rake transfers:expire) und die Bestätigung oder Ablehnung durch die
  # Person selbst (tokenbasiert, ohne Anmeldung). Die Beendigung durch eine
  # Vereinsdeaktivierung dagegen HAT ein Konto und schreibt es seit dieser
  # Änderung nach withdrawn_by (siehe end_for_deactivated_club).
  ACTOR_COLUMNS = %i[created_by approved_by_club_user_id approved_by_lv_user_id
                     rejected_by revoked_by withdrawn_by player_confirmation_resent_by].freeze

  # Alte Klartextspalte des Bestaetigungslinks. Steht nur noch fuer den Code,
  # der waehrend eines Deploys bis zum Neustart weiterlaeuft, und ist geleert
  # (20261204100000_digest_player_confirmation_token). Entfaellt mit einem
  # spaeteren Release.
  self.ignored_columns += %w[player_confirmation_token]

  belongs_to :player
  belongs_to :requesting_club, class_name: 'Club'
  belongs_to :former_club, class_name: 'Club'

  validates :status, inclusion: { in: STATUSES }
  validates :request_type, inclusion: { in: REQUEST_TYPES }
  validates :rejection_reason, presence: true, if: -> { status.in?(%w[rejected_by_club rejected_by_lv]) }
  validates :revocation_reason, presence: true, if: -> { status == 'revoked' }

  before_create :issue_player_confirmation_token!

  # Klartext des Bestaetigungslinks der Person. Nur im Speicher und nur fuer
  # den Mailversand: In der Datenbank steht allein der SHA-256-Digest
  # (`player_confirmation_token_digest`), wie bei allen anderen Tokens im
  # Projekt. Wer die Datenbank lesen kann, kann damit nicht zustimmen.
  attr_reader :player_confirmation_token

  def self.player_confirmation_token_digest_for(token)
    Digest::SHA256.hexdigest(token)
  end

  # Ein leeres oder fehlendes Token findet nie etwas. Ohne die Pruefung traefe
  # die Suche nach `nil` jeden beendeten Antrag, dessen Digest geleert wurde.
  def self.find_by_player_confirmation_token(token)
    return nil unless token.is_a?(String) && token.present?

    find_by(player_confirmation_token_digest: player_confirmation_token_digest_for(token))
  end

  # Rechnet Klartext-Tokens in Digests um und leert die alte Spalte. Fuer die
  # Nachzuegler, die der alte Code zwischen Migration und Neustart noch
  # anlegt; die Migration selbst erledigt den Bestand. Idempotent, liefert die
  # Zahl der umgerechneten Antraege. SQL statt Ruby, weil das Modell die Spalte
  # ignoriert.
  def self.digest_legacy_confirmation_tokens!
    transaction do
      digested = connection.update(<<~SQL.squish)
        UPDATE transfer_requests
        SET player_confirmation_token_digest = encode(sha256(convert_to(player_confirmation_token, 'UTF8')), 'hex')
        WHERE player_confirmation_token <> '' AND player_confirmation_token_digest IS NULL
      SQL
      connection.update('UPDATE transfer_requests SET player_confirmation_token = NULL ' \
                        'WHERE player_confirmation_token IS NOT NULL')
      digested
    end
  end

  # Link auf die Bestaetigungsseite im Frontend. Die Seite zeigt, worum es
  # geht, und entscheidet erst auf Klick (POST), damit ein vorab abrufender
  # Mail-Scanner nichts ausloest.
  def self.player_confirmation_url(token, decision)
    "#{FrontendUrl.base}/transfer-bestaetigung?#{{ token:, decision: }.to_query}"
  end

  # Erzeugt einen neuen Bestaetigungslink und gibt den Klartext zurueck. Ein
  # vorher ausgegebener Link wird damit ungueltig: Sein Klartext ist nirgends
  # mehr bekannt, eine zweite Mail mit demselben Link ist also nicht moeglich.
  # Bei einem gespeicherten Antrag per update_columns, damit der Aufruf aus dem
  # Mailer weder Validierungen noch updated_at beruehrt.
  def issue_player_confirmation_token!
    raw = SecureRandom.urlsafe_base64(32)
    digest = self.class.player_confirmation_token_digest_for(raw)
    if persisted?
      update_columns(player_confirmation_token_digest: digest)
    else
      self.player_confirmation_token_digest = digest
    end
    @player_confirmation_token = raw
  end

  # Die Status, in denen ein Vorgang noch etwas von jemandem will. `scheduled`
  # gehoert dazu: vollstaendig genehmigt, aber erst mit dem Wirksamkeitsdatum
  # vollzogen -- und `expirable` faengt ihn ausdruecklich NICHT ab. Als
  # Konstante, weil der Saisonfilter der Listen sie ebenfalls braucht: Ein
  # offener Vorgang darf nie hinter einem Filter verschwinden.
  ACTIVE_STATUSES = %w[pending_club pending_player pending_lv scheduled].freeze

  scope :active, -> { where(status: ACTIVE_STATUSES) }
  # Nach Antragsart getrennt, weil die Eindeutigkeitsregeln auseinanderlaufen:
  # je Spieler hoechstens ein laufender Transfer, je Spieler und Zielverein
  # hoechstens eine laufende Freigabe. Mehrere Freigaben auf verschiedene
  # Vereine sind der Regelfall -- ein Spieler kann fuer mehr als einen Verein
  # eine Freigabe brauchen (siehe die beiden partiellen Unique-Indizes
  # index_transfer_requests_on_player_id_active_transfer/_release).
  scope :active_transfers, -> { active.where(request_type: 'transfer') }
  scope :active_releases, -> { active.where(request_type: 'release') }
  # Noch nicht abgeschlossene Anträge (Genehmigungen unvollständig), die die
  # Frist überschritten haben. "scheduled" ist bereits vollständig genehmigt und
  # wartet nur auf das Wirksamkeitsdatum – wird daher NICHT annulliert.
  scope :expirable, lambda {
    where(status: %w[pending_club pending_player pending_lv])
      .where('created_at < ?', TransferRequest.expire_after.ago)
  }
  # Der Kalendertag, an dem ein Wunschdatum erreicht ist: deutsche Zeit, nicht
  # die UTC-Zone des Servers. Sonst gilt zwischen Mitternacht und 2 Uhr noch
  # der Vortag, und die Maske (lokales Datum), der Controller und der Job
  # waeren sich uneins, ob "heute" sofort oder geplant heisst.
  def self.today
    Time.find_zone!('Europe/Berlin').today
  end

  # Formales Ende einer Freigabe ohne Saisonbezug: der 31.07. (Fristen, #1062)
  # der laufenden Saison; liegt er schon zurück oder fehlt das Saisonjahr, der
  # nächste. Nur noch Rückfall, wenn die Saison nicht lesbar ist
  # (secondary_club_validity).
  def self.secondary_club_valid_until
    heute = today
    date = Setting.deadline_in_season('secondary_club_valid_until', Setting.current_season_id)
    if date.nil? || date < heute
      date = Setting.deadline_date('secondary_club_valid_until', heute.year)
      date = date.next_year if date < heute
    end
    Setting.berlin_zone.local(date.year, date.month, date.day).end_of_day
  end

  # Frühester Vollzug nach § 7.24.a LZO (api#891 Abschnitt 5): Ein Transfer,
  # der ab Beginn der Transferperiode bis zum Vortag des Vollzugstermins
  # beantragt wurde (Vorgabe 01.05.–31.07.), wird frühestens zum Vollzugstermin
  # (Vorgabe 01.08.) wirksam. Maßgeblich ist der Antragszeitpunkt in deutscher Zeit, die Termine
  # kommen aus den Fristen (#1062). nil, wenn die Regel nicht greift (Antrag
  # außerhalb des Fensters, Freigabe).
  #
  # Gilt nicht für die Direktzuweisung: Sie ist der Weg für Sonderfälle und legt
  # ihren Vorgang selbst an, ohne diese Methode zu fragen.
  # Antragsfenster dazu: vom Beginn der Transferperiode bis zum Vortag des
  # frühesten Vollzugs (Staging-Test 24.12.2026: eigene Termine dafür wiederholten
  # nur diese beiden Werte). Fallen beide auf denselben Tag, gibt es kein Fenster.
  def self.season_start_window?(date)
    from = Setting.deadline('transfer_period_start')
    effective = Setting.deadline('transfer_effective_date')
    return false if from == effective

    month, day = effective.split('-').map(&:to_i)
    # 2025 ist kein Schaltjahr: Der Vortag des 01.03. ist der 28.02.
    to = (Date.new(2025, month, day) - 1).strftime('%m-%d')
    Setting.month_day_in_window?(date.strftime('%m-%d'), from, to)
  end

  def earliest_effective_date
    return nil unless request_type == 'transfer'

    requested_on = Setting.berlin_date(created_at || Time.current)
    return nil unless TransferRequest.season_start_window?(requested_on)

    date = Setting.deadline_date('transfer_effective_date', requested_on.year)
    date = date.next_year if date <= requested_on
    date
  end

  # Vollzugsdatum bei der Genehmigung: das spätere aus Wunschdatum und dem
  # frühesten Vollzug nach § 7.24.a. nil (= sofort), wenn es heute oder früher
  # liegt.
  def binding_effective_date(today = TransferRequest.today)
    date = [effective_date, earliest_effective_date].compact.max
    return nil if date.nil? || date <= today

    date
  end

  # Die Schlüssel, die eine neue Freigabe trägt: Saison, formales Ende
  # (31.07. dieser Saison) und `valid_until`. Sie gilt bis zum Saisonwechsel
  # (siehe Player::RELEASE_SEASON_KEY, ReleaseSeasonSwitch).
  #
  # Die Saison ist die beim Antrag laufende (`season_id` des Antrags), bei der
  # direkten Zuweisung die laufende (Festlegung 23.12.2026). Maßgeblich ist der
  # von Hand ausgeführte Wechsel, nicht der Kalendertag: Eine im August vor dem
  # Wechsel beantragte Freigabe gehört zur alten Saison und endet mit dem
  # Wechsel, auch wenn ihr formales Ende schon zurückliegt. Ist die Saison
  # nicht lesbar, bleibt es beim reinen Datum (secondary_club_valid_until).
  def self.secondary_club_validity(season_id: Setting.current_season_id)
    date = season_id.present? && Setting.deadline_in_season('secondary_club_valid_until', season_id)
    return { 'valid_until' => secondary_club_valid_until } unless date

    valid_until = Setting.berlin_zone.local(date.year, date.month, date.day).end_of_day
    { 'valid_until' => valid_until, Player::RELEASE_SEASON_KEY => season_id.to_i,
      Player::RELEASE_FORMAL_END_KEY => valid_until }
  end

  # Endet eine jetzt erteilte Freigabe mit dem nächsten Saisonwechsel, bevor
  # die neue Saison begonnen hat? So, wenn das formale Ende der laufenden
  # Saison schon zurückliegt (Wechsel nach dem 31.07.). Für den Hinweis an
  # Verein und LV.
  def self.release_ends_with_season_switch?
    date = Setting.deadline_in_season('secondary_club_valid_until', Setting.current_season_id)
    date.present? && date < today
  end

  # Geplante Transfers, deren Wunschdatum erreicht ist (rake
  # transfers:execute_scheduled).
  scope :due_for_execution, lambda { |date|
    where(status: 'scheduled', request_type: 'transfer').where('effective_date <= ?', date)
  }
  scope :pending_for_club, ->(club_id) { where(former_club_id: club_id, status: 'pending_club') }
  scope :pending_for_lv, lambda { |go_ids|
    club_ids = go_ids.include?(0) ? Club.pluck(:id) : Club.home_clubs_of(go_ids).pluck(:id)
    where(former_club_id: club_ids, status: 'pending_lv')
  }
  scope :for_requesting_club, ->(club_id) { where(requesting_club_id: club_id) }
  scope :for_former_club, ->(club_id) { where(former_club_id: club_id) }

  # Beendet die laufenden Antraege AUF einen Verein, der gerade deaktiviert
  # wurde, und liefert sie zurueck (der Aufrufer verschickt die Mails, siehe
  # Club#deactivate!).
  #
  # api#528: Ohne diesen Schritt bleibt ein Antrag auf einen aufgeloesten Verein
  # stehen und ist unerfuellbar, denn seit api#512 weist der Transferprozess
  # einen deaktivierten aufnehmenden Verein an jedem Schritt ab. Schlimmer noch:
  # `active` deckt genau diese vier Status ab und wird in #create geprueft -- ein
  # gestrandeter Antrag blockierte damit JEDEN neuen Antrag desselben Spielers,
  # auch auf einen ganz anderen Verein. Seit der Aufteilung des Unique-Index
  # sperrt er nur noch die eigene Antragsart (Transfers untereinander, Freigaben
  # je Zielverein) -- ein gestrandeter Antrag bleibt aber auch dann eine Sperre,
  # die niemand aufloest.
  #
  # Antraege AUS dem Verein bleiben unberuehrt, ein aufgeloester Verein gibt
  # seine Spieler ja gerade ab. Freigaben laufen mit: Sie legen ueber
  # `add_secondary_club_membership!` ebenfalls eine Mitgliedschaft im
  # aufnehmenden Verein an und sind genauso unerfuellbar.
  #
  # Status `withdrawn` wie bei #cancel und #withdraw, statt eines eigenen: Der
  # Antrag ist annulliert, und die vier laufenden Status sind dieselben.
  #
  # Das ist damit der dritte Weg in den Status `withdrawn` neben #withdraw und
  # #cancel. user_id ist das Konto, das den Verein deaktiviert hat: Es war hier
  # bisher nicht bekannt, obwohl Club#deactivate! es kennt und nach
  # clubs.deactivated_by schreibt -- ohne Konto und Zeitpunkt waere ein so
  # beendeter Vorgang in der Chronik der einzige ohne jeden Abschlussschritt.
  # Pflichtargument und kein Vorgabewert, damit ein kuenftiger Aufrufer nicht
  # still wieder den Zustand herstellt, den das gerade beseitigt.
  def self.end_for_deactivated_club(club_id, user_id)
    active.where(requesting_club_id: club_id).to_a.select do |tr|
      transaction do
        tr.lock!
        # Innerhalb der Sperre erneut lesen, wie in #expire!: Eine
        # zwischenzeitliche Genehmigung darf nicht ueberschrieben werden.
        next false unless tr.status.in?(%w[pending_club pending_player pending_lv scheduled])

        tr.update!(status: 'withdrawn', withdrawn_by: user_id, withdrawn_at: Time.current,
                   player_confirmation_token_digest: nil)
      end
    end
  end

  # Annulliert einen noch offenen Antrag automatisch (Fristablauf).
  # Sperrt und prüft den Status erneut innerhalb der Transaktion, damit eine
  # zwischenzeitliche Genehmigung (execute_transfer!/approve_lv) nicht
  # überschrieben wird (gleiches Muster wie execute_transfer!/revoke_release!).
  def expire!
    TransferRequest.transaction do
      lock!
      return unless status.in?(%w[pending_club pending_player pending_lv])

      update!(status: 'expired', player_confirmation_token_digest: nil)
    end
  end

  def actor_user_ids
    ACTOR_COLUMNS.map { |column| self[column] }.compact.uniq
  end

  # Namen der beteiligten Konten für mehrere Anträge in einer Abfrage. Die
  # Übersicht rendert sonst je Antrag eine eigene User-Abfrage, und die Liste
  # wächst mit jeder Saison.
  #
  # fullname und nicht full_with_username: Diese Ansicht steht auch den
  # Vereinsmanagern beider beteiligter Vereine offen (siehe transfer_visible?),
  # angemeldet wird sich in diesem Projekt allein über den Benutzernamen, und
  # für die Frage "wer war das" trägt der Name zusammen mit der mitgelieferten
  # Konto-ID die Aussage bereits.
  def self.actor_names_for(records)
    ids = Array(records).flat_map(&:actor_user_ids).uniq
    return {} if ids.empty?

    # strip.presence, weil fullname bei einem Konto ohne Vor- und Nachnamen ein
    # blosses Leerzeichen liefert und nicht nil -- User validiert die beiden
    # Felder nicht. Ungefiltert waere das in der Chronik ein "gueltiger" Name,
    # der nichts aussagt und zugleich den Rueckfall auf die Konto-ID verdeckt.
    User.where(id: ids).index_by(&:id).transform_values { |u| u.fullname.strip.presence }
  end

  # actors: vorab aufgelöste Namen (siehe actor_names_for). Ohne die Option löst
  # der Antrag sie für sich allein auf – richtig, aber eine Abfrage je Datensatz,
  # deshalb reicht die Übersicht die gemeinsame Auflösung durch.
  #
  # Ausgegeben werden Konto-ID *und* Name: Der Name ist die Anzeige, die ID
  # bleibt die belastbare Angabe, wenn ein Konto zwischenzeitlich umbenannt oder
  # gelöscht wurde. Ein nicht mehr auffindbares Konto liefert einen leeren
  # Namen, die ID steht weiterhin.
  def as_json(options = nil)
    actors = (options.is_a?(Hash) && options[:actors]) || TransferRequest.actor_names_for([self])

    {
      id:,
      status:,
      request_type:,
      direct:,
      season_id:,
      rejection_reason:,
      revocation_reason:,
      effective_date: effective_date&.iso8601,
      created_at: created_at&.iso8601,
      created_by:,
      created_by_name: actors[created_by],
      club_approved_at: club_approved_at&.iso8601,
      approved_by_club_user_id:,
      approved_by_club_user_name: actors[approved_by_club_user_id],
      player_approved_at: player_approved_at&.iso8601,
      player_rejected_at: player_rejected_at&.iso8601,
      lv_approved_at: lv_approved_at&.iso8601,
      player_confirmation_resent_at: player_confirmation_resent_at&.iso8601,
      player_confirmation_resent_by_name: actors[player_confirmation_resent_by],
      # Bis wann die Person zustimmen kann (Ablauf ueber transfers:expire).
      player_confirmation_expires_at: created_at && (created_at + TransferRequest.expire_after).iso8601,
      approved_by_lv_user_id:,
      approved_by_lv_user_name: actors[approved_by_lv_user_id],
      rejected_at: rejected_at&.iso8601,
      rejected_by:,
      rejected_by_name: actors[rejected_by],
      revoked_at: revoked_at&.iso8601,
      revoked_by:,
      revoked_by_name: actors[revoked_by],
      withdrawn_at: withdrawn_at&.iso8601,
      withdrawn_by:,
      withdrawn_by_name: actors[withdrawn_by],
      player: player_hash,
      requesting_club: club_hash(requesting_club),
      former_club: club_hash(former_club),
      ends_with_season_switch: ends_with_season_switch?
    }
  end

  # Offener Freigabeantrag, dessen Freigabe mit dem nächsten Saisonwechsel
  # endet, ohne dass die neue Saison begonnen hat (Wechsel nach dem 31.07.,
  # Festlegung 23.12.2026). Hinweis an Verein und LV.
  def ends_with_season_switch?
    request_type == 'release' && status.in?(%w[pending_club pending_player pending_lv]) &&
      season_id.to_i == Setting.current_season_id.to_i && TransferRequest.release_ends_with_season_switch?
  end

  def execute_transfer!(user_id = nil)
    raise ActiveRecord::RecordInvalid, self unless status.in?(%w[pending_lv scheduled])

    secondary_club_ids = nil
    annulled_releases = []

    TransferRequest.transaction do
      player.lock!
      lock!
      raise ActiveRecord::RecordInvalid, self unless status.in?(%w[pending_lv scheduled])

      normalize_player_collections!

      secondary_club_ids = player.clubs.select do |c|
        c['home_club'] == false && c['valid_until'].nil?
      end.map { |c| c['club_id'] }

      invalidate_licenses!
      player.transfer(requesting_club_id, user_id || approved_by_lv_user_id)
      annulled_releases = annul_pending_releases!(user_id || approved_by_lv_user_id)
      update!(
        status: 'approved',
        approved_by_lv_user_id: approved_by_lv_user_id || user_id,
        lv_approved_at: lv_approved_at || Time.current,
        player_confirmation_token_digest: nil
      )
    end

    Rails.cache.delete('transfers')
    send_completion_emails(secondary_club_ids)
    annulled_releases.each do |release|
      TransferRequestMailer.deliver_to_all_audiences(:release_annulled_by_transfer, release, self)
    end
  end

  def execute_release!(user_id)
    raise ActiveRecord::RecordInvalid, self unless status == 'pending_lv'
    raise ActiveRecord::RecordInvalid, self unless request_type == 'release'

    TransferRequest.transaction do
      player.lock!
      lock!
      raise ActiveRecord::RecordInvalid, self unless status == 'pending_lv'

      normalize_player_collections!
      add_secondary_club_membership!(user_id)
      update!(
        status: 'approved',
        approved_by_lv_user_id: user_id,
        lv_approved_at: Time.current,
        player_confirmation_token_digest: nil
      )
    end

    Rails.cache.delete('transfers')
    TransferRequestMailer.deliver_to_all_audiences(:transfer_completed, self)
  end

  def revoke_release!(user_id, reason)
    raise ActiveRecord::RecordInvalid, self unless status == 'approved'
    raise ActiveRecord::RecordInvalid, self unless request_type == 'release'

    TransferRequest.transaction do
      player.lock!
      lock!
      raise ActiveRecord::RecordInvalid, self unless status == 'approved'

      normalize_player_collections!
      invalidate_release_licenses!(user_id)
      expire_secondary_club_membership!(user_id)
      update!(
        status: 'revoked',
        revoked_by: user_id,
        revoked_at: Time.current,
        revocation_reason: reason,
        player_confirmation_token_digest: nil
      )
    end

    Rails.cache.delete('transfers')

    # Nach dem Commit, nicht in der Transaktion. Bis hierher erfuhr die
    # aufnehmende Seite von einem Widerruf ueber keinen Kanal; der Verein setzt
    # den Spieler unter Umstaenden gerade ein. Die Uebersicht zeigt widerrufene
    # Vorgaenge inzwischen, aber sie haengt am Saisonfilter -- ein Widerruf zu
    # einer Freigabe der Vorsaison steht in keiner der beiden Listen.
    TransferRequestMailer.deliver_to_all_audiences(:release_revoked, self)
  end

  # Anschrift und Kontakt beider Vereine, fuer die Transferrechnung (#641).
  #
  # Die Rechnung stellt der abgebende Landesverband an den aufnehmenden Verein.
  # Er braucht dessen ladungsfaehige Anschrift, und der aufnehmende Verein
  # braucht die Gegenseite, um die Rechnung einzuordnen. Beide Seiten deshalb,
  # nicht nur eine.
  #
  # Erst am vollzogenen Vorgang: Vorher gibt es keine Rechnung. `scheduled` ist
  # zwar vollstaendig genehmigt, aber noch nicht vollzogen; abgelehnte,
  # widerrufene und abgelaufene Antraege fallen ebenfalls heraus.
  #
  # NUR Transfers. `approved` ist nicht der Abschluss des Transfers, sondern der
  # beider Antragsarten -- `execute_release!` und
  # `PlayerReleaseRecording#record_direct_release!` schreiben ihn ebenso, und
  # zwei der drei Wege dorthin sind Freigaben. Fuer eine Freigabe stimmen aber
  # weder der Anlass (sie loest keine Transferrechnung aus) noch die
  # Beschriftung: `requesting_club` ist dort der Zweitverein und `former_club`
  # der Stammverein, nicht aufnehmender und abgebender Verein. Soll die Ansicht
  # spaeter auch Freigaben tragen, gehoeren die Beschriftungen mit umgestellt.
  #
  # Bewusst NICHT in `as_json`: Denselben Hash rendert auch die Antragsliste,
  # und die zieht ueber jeden Vorgang, den ein Konto sehen darf. Anschriften
  # gehoeren in den einzelnen Vorgang, den jemand geoeffnet hat.
  def club_address_hashes
    return nil unless status == 'approved' && request_type == 'transfer'

    {
      requesting_club: requesting_club.address_hash,
      former_club: former_club.address_hash
    }
  end

  private

  # Ein Vereinswechsel schliesst JEDE bestehende Zugehoerigkeit, auch die
  # Zweitspielrechte (siehe Player#transfer). Ein noch laufender Freigabeantrag
  # geht damit ins Leere: Genehmigt wuerde er vom alten Heimatverein und dessen
  # Landesverband -- also von einer Stelle, die den Spieler nicht mehr hat --
  # und traege eine Zugehoerigkeit ein, ueber die nun der neue Heimatverein zu
  # entscheiden haette. Deshalb enden die offenen Freigaben mit dem Vollzug.
  #
  # Status `withdrawn` wie bei #cancel, #withdraw und
  # .end_for_deactivated_club: Der Antrag ist annulliert, nicht abgelehnt.
  #
  # Innerhalb der Transaktion von #execute_transfer! und deshalb ohne eigene:
  # Die Zeilen werden einzeln gesperrt und ihr Status danach erneut gelesen,
  # damit eine parallel durchlaufende Genehmigung (#execute_release!) nicht
  # ueberschrieben wird. Beide Wege sperren zuerst die Spielerzeile, sie koennen
  # sich also nicht ueberholen.
  #
  # Rueckgabe sind die tatsaechlich beendeten Antraege -- die Mails verschickt
  # der Aufrufer nach dem Commit.
  def annul_pending_releases!(user_id)
    TransferRequest.active_releases.where(player_id:).where.not(id:).to_a.select do |release|
      release.lock!
      next false unless release.status.in?(%w[pending_club pending_player pending_lv scheduled])

      release.update!(status: 'withdrawn', withdrawn_by: user_id, withdrawn_at: Time.current,
                      player_confirmation_token_digest: nil)
    end
  end

  def add_secondary_club_membership!(user_id)
    already_member = player.clubs.any? do |c|
      c['club_id'] == requesting_club_id &&
        !c['home_club'] &&
        Player.membership_running?(c)
    end
    return if already_member

    player.clubs << {
      'club_id' => requesting_club_id,
      'home_club' => false,
      'created_by' => user_id,
      'valid_set_by' => user_id,
      'created_at' => Time.now
    }.merge(TransferRequest.secondary_club_validity(season_id: season_id || Setting.current_season_id))
    # Wer eine Freigabe erhaelt, spielt im aufnehmenden Verein – siehe
    # Player#clear_deactivation.
    player.clear_deactivation
    player.save!(validate: false)
  end

  def expire_secondary_club_membership!(user_id)
    player.clubs.map! do |c|
      if c['club_id'] == requesting_club_id && !c['home_club'] &&
         Player.membership_running?(c)
        c['valid_until'] = Time.now
        c['valid_set_by'] = user_id
      end
      c
    end
    player.save!(validate: false)
  end

  def invalidate_release_licenses!(user_id)
    team_ids = Team.where(club_id: requesting_club_id).pluck(:id).to_set
    # Spielgemeinschaft (api#891 Abschnitt 4): Ist der Stammverein an der
    # Mannschaft beteiligt, braucht die Lizenz keine Freigabe und bleibt.
    home_club_id = player.home_club_entry&.dig('club_id')&.to_i
    sg_team_ids = Team.where(id: team_ids.to_a)
                      .select { |t| home_club_id && t.all_club_ids.include?(home_club_id) }
                      .map(&:id).to_set

    player.licenses.each do |license|
      next unless team_ids.include?(license['team_id'].to_i)
      next if sg_team_ids.include?(license['team_id'].to_i)

      # Basis- statt aktueller Status: Eine gesperrte Lizenz wird genauso
      # zurueckgezogen. Bliebe sie stehen, holte lift_suspension! sie nach
      # Ablauf der Sperre auf `erteilt` zurueck, fuer einen Verein, dessen
      # Freigabe es nicht mehr gibt. Der Rueckzug danach verhindert das, weil
      # lift_suspension! nur auf einen obersten Sperr-Eintrag reagiert.
      next unless License::ACTIVE_STATUSES.include?(LicenseEffectiveStatus.base_status_id(license))

      license['history'] << {
        'license_status_id' => License::WITHDRAWN,
        'reason' => 'Freigabe zurueckgezogen',
        'created_by' => user_id,
        'created_at' => Time.now
      }
    end
    player.save!(validate: false)
  end

  # players.clubs und players.licenses tragen zwar den Spalten-Default [], ein
  # Teil des Altbestands steht dort aber auf NULL: Der Default greift nur, wenn
  # ein Insert die Spalte auslaesst, gegen ein ausdruecklich geschriebenes NULL
  # hilft er nicht. Woher diese Zeilen stammen, ist nicht mehr rekonstruierbar
  # -- im Repo schreibt sie kein Weg, auch der Altdaten-Import nicht
  # (LegacyImport::Transformer#player_attrs setzt beide Spalten gar nicht erst).
  # Auf Produktion sind es 234 von 31.600 Profilen, alle in `licenses`; in
  # `clubs` kein einziges.
  #
  # Player#full_hash faengt den Fall fuer `licenses` laengst ab (dort kippte er
  # die Spieler-Detailansicht, Sentry SAISONMANAGER-19), die Vollzugswege hier
  # nicht: Die Direktzuweisung eines lizenzlosen Spielers brach mit
  # `undefined method 'each' for nil:NilClass` ab (SAISONMANAGER-56). Der
  # Vollzug laeuft in einer Transaktion, es blieb also nichts halb geschrieben
  # -- und weil der Datenstand damit unveraendert blieb, endete auch jeder neue
  # Versuch genauso.
  #
  # Ungeprueft gelesen wird an sechs Stellen: invalidate_licenses!,
  # invalidate_release_licenses!, add_secondary_club_membership!,
  # expire_secondary_club_membership!, im `player.clubs.select` von
  # execute_transfer! und in Player#transfer.
  #
  # Gesetzt statt beim Lesen ersetzt, und zwar wegen genau einer dieser
  # Stellen: add_secondary_club_membership! haengt mit `player.clubs << ...`
  # an das Attribut selbst an. Ein `(player.clubs || []) << ...` schriebe in
  # ein Wegwerf-Array, `save!` meldete Erfolg, und die Freigabe waere still
  # wirkungslos. Den lesenden each/map!-Wegen genuegte ein Fallback -- ein
  # einmal normalisiertes Attribut erspart ihn an jeder einzelnen Stelle.
  #
  # Speichert selbst nicht: Die drei Aufrufer schreiben das Profil ohnehin und
  # raeumen den NULL-Wert dabei mit ab. Ein kuenftiger vierter Aufrufer ohne
  # eigenen Schreibvorgang muss das mitbedenken.
  def normalize_player_collections!
    player.clubs ||= []
    player.licenses ||= []
  end

  def invalidate_licenses!
    # Lizenzen für Mannschaften, an denen der neue Stammverein beteiligt ist,
    # bleiben gültig: als führender Verein oder als Partner einer
    # Spielgemeinschaft (Team#all_club_ids, api#891 Abschnitt 4).
    requesting_team_ids = Team.by_club_id(requesting_club_id).pluck(:id).to_set
    # Nur nicht abgeschlossene Saisons (api#891): Lizenzen vergangener Saisons
    # bleiben, wie sie sind.
    current_season = Setting.current_season_id.to_i

    player.licenses.each do |license|
      next if requesting_team_ids.include?(license['team_id'].to_i)
      next if license['season_id'].present? && license['season_id'].to_i < current_season

      # Basis-Status aus demselben Grund wie in invalidate_release_licenses!.
      next unless License::ACTIVE_STATUSES.include?(LicenseEffectiveStatus.base_status_id(license))

      license['history'] << {
        'license_status_id' => License::TRANSFER,
        'reason' => 'Transfer',
        'created_by' => nil,
        'created_at' => Time.now
      }
    end
    player.save!(validate: false)
  end

  # Der aufnehmende Landesverband bekommt bewusst KEINE eigene Abschlussmail
  # mehr. Sie forderte nichts von ihm -- der Vollzug ist entschieden, wenn sie
  # ankommt -- und stand damit als Pflichtlektuere in einem Postfach, in dem
  # jede weitere Zeile die handlungsbeduerftigen Nachrichten verdeckt. Was er
  # daraus wissen wollte, steht jetzt in seiner Uebersicht „Eingehende
  # Transfers & Freigaben", die er ansieht, wenn er es braucht.
  #
  # Die Abschlussmail an die abgebende Seite bleibt: Dort sitzt die
  # Zustaendigkeit, und sie loest die Transferrechnung aus.
  def send_completion_emails(secondary_club_ids)
    TransferRequestMailer.deliver_to_all_audiences(:transfer_completed, self)

    secondary_club_ids.each do |club_id|
      club = Club.find_by(id: club_id)
      next if club&.notification_emails.blank?

      TransferRequestMailer.secondary_club_notification(self, club).deliver_later
    end
  end

  def player_hash
    {
      id: player.id,
      first_name: player.first_name,
      last_name: player.last_name,
      birthdate: player.birthdate
    }
  end

  # `state_association_short_name` ist das Kuerzel des im Verein EINGETRAGENEN
  # Landesverbands (clubs.state_association_id), nicht das des Spielverbunds:
  # Genehmigt wird zwar von der Wurzel des Verbandsbaums
  # (Club#responsible_state_association), abgerechnet aber beim eingetragenen
  # Verband -- und die Ausfuhr der Vorgaenge ist die Datei, aus der die
  # Landesverbaende die Transfergebuehr stellen.
  #
  # Ohne Rueckfall auf den Verbandsnamen: `short_name` ist ein optionales Feld
  # der Verbandsmaske, und eine Spalte, die mal ein Kuerzel und mal einen
  # ausgeschriebenen Namen traegt, laesst sich nicht auswerten. Fehlt das
  # Kuerzel -- oder hat der Verein gar keinen Landesverband --, bleibt der Wert
  # leer und wird in der Verbandsmaske nachgetragen.
  def club_hash(club)
    { id: club.id, name: club.name, state_association_short_name: club.state_association&.short_name }
  end
end
