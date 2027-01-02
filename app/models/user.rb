class User < ApplicationRecord
  include UserTracker

  LANGUAGES = %w[de en].freeze

  # Benutzernamen werden kleinschreibungsneutral geführt: Der Login vergleicht
  # gegen LOWER(user_name) (siehe self.login), daher darf ein Name sowohl in
  # Groß- als auch Kleinschreibung eingegeben werden. Erlaubt sind Buchstaben
  # (A–Z, a–z), Ziffern, Punkt, Bindestrich und Unterstrich; Empfehlung bleibt
  # vorname.nachname. Umlaute/ß und sonstige Sonderzeichen sind nicht erlaubt.
  # Bestandsnamen werden nicht umgeschrieben; die Format-Prüfung greift nur
  # beim Setzen oder Ändern des Namens.
  USER_NAME_FORMAT = /\A[a-zA-Z0-9._-]+\z/

  # Schiedsrichter-Selfservice-Rolle. Sie hängt am verknüpften Referee und ist
  # bewusst mit keiner anderen Rolle kombinierbar (siehe
  # referee_role_not_combined).
  REFEREE_ROLE_ID = 6

  # Kursleitung eines Schiedsrichterkurses. Ohne Verbandsscope: Die Rechte
  # ergeben sich allein aus der Zuordnung zu Kursen (RefereeCourseLead). Als
  # einzige Rolle mit der Schiedsrichter-Rolle kombinierbar, weil viele
  # Kursleitungen selbst pfeifen.
  COURSE_LEAD_ROLE_ID = 8

  # Welche Rollen ein Konto anderen Konten zuweisen darf, je eigener Rolle.
  # Quelle für die Rollenprüfung im Admin::UsersController und für die Auswahl
  # in der Benutzermaske (permissions_items). Die Admin-Rolle (1) darf nur Admin
  # selbst vergeben; SBK und RSK bleiben auf ihre eigene Ebene und darunter
  # beschränkt (der Verbund-Scope wird zusätzlich im Controller geprüft, ein
  # national gescoptes FD-Konto ist dort global).
  #
  # Ausnahme: Der VM-Zweig in Admin::UsersController#create prüft absichtlich
  # weiter selbst auf 4/5, weil er die Berechtigung vereinsgebunden und ohne
  # Verbund baut. Eine Rolle mit Verbund-Scope darf dort nicht durchlaufen, sie
  # landete sonst ohne game_operation_id und damit global im Konto.
  ASSIGNABLE_ROLE_IDS = {
    admin: [1, 2, 3, 4, 5, 6, 7, 8],
    sbk: [2, 3, 4, 5, 7],
    rsk: [3, 7],
    vm: [4, 5]
  }.freeze

  has_secure_password
  before_validation :normalize_user_name
  validates :user_name, presence: true
  # Eindeutigkeit kleinschreibungsneutral prüfen, aber nur wenn der Name gesetzt
  # oder geändert wird. Sonst würde ein routinemäßiger Save (z. B. last_login_at
  # beim Login) an einer kleinschreibungsneutralen Alt-Dublette scheitern und
  # das betroffene Konto aussperren.
  validates :user_name,
            uniqueness: { case_sensitive: false },
            if: -> { user_name_changed? }
  # Format nur prüfen, wenn der Name gesetzt oder geändert wird. So kann kein
  # Bestandskonto mit Altnamen beim routinemäßigen Speichern (z. B.
  # last_login_at beim Login) an der Validierung scheitern und ausgesperrt
  # werden.
  validates :user_name,
            format: {
              with: USER_NAME_FORMAT,
              message: 'darf nur Buchstaben, Ziffern, Punkt, Bindestrich und Unterstrich enthalten (keine Umlaute, kein ß)'
            },
            if: -> { user_name.present? && user_name_changed? }
  validates :language, inclusion: { in: LANGUAGES }
  # Nur bei geänderten Rollen prüfen: Bestandskonten, die die Regel verletzen,
  # sollen sich weiter einloggen können (der Login speichert last_login_at) und
  # per Rollen-Entzug reparierbar bleiben.
  validate :referee_role_not_combined, if: -> { permissions_changed? }

  belongs_to :referee, optional: true
  # Schiedsrichterkurse: Kursleitungen fallen mit dem Konto weg, Kurse und
  # Anmeldungen bleiben und verlieren nur den Verweis.
  has_many :referee_course_leads, dependent: :destroy
  has_many :referee_course_registrations, dependent: :nullify
  has_many :created_referee_courses, class_name: 'RefereeCourse', foreign_key: :created_by_user_id,
                                     inverse_of: :created_by_user, dependent: :nullify
  has_many :club_confirmed_referee_course_registrations, class_name: 'RefereeCourseRegistration',
                                                         foreign_key: :club_confirmed_by_user_id,
                                                         inverse_of: :club_confirmed_by_user, dependent: :nullify
  has_many :registered_referee_course_registrations, class_name: 'RefereeCourseRegistration',
                                                     foreign_key: :registered_by_user_id,
                                                     inverse_of: :registered_by_user, dependent: :nullify

  scope :not_archived, -> { where(archived_at: nil) }

  def archived?
    archived_at.present?
  end

  # Archivierte Konten können sich nicht mehr einloggen (Prüfung in
  # ApplicationController#current_user bzw. SessionsController#login).
  def archive!(user_id)
    update!(archived_at: Time.current, archived_by: user_id)
  end

  def unarchive!
    update!(archived_at: nil, archived_by: nil)
  end

  def login_hash
    perms = permissions_items
    {
      id:,
      email:,
      pending_email: email_change_pending? ? pending_email : nil,
      username: user_name,
      name: fullname,
      # Einzelfelder zusätzlich zum zusammengesetzten name, damit der
      # Self-Service unter „Mein Konto" das Formular vorbelegen kann.
      first_name:,
      last_name:,
      permissions: perms,
      club_ids:,
      referee_id: referee_id,
      language:,
      receive_info_mails:,
      # Info-Mail-Opt-out ist NUR für Teammanager wählbar (nicht für VM o. a.).
      can_manage_mail_preferences: permission_hash[:tm].present?,
      login_blocked_message: login_blocked_message(perms)
    }
  end

  # Grund der TM-Sperre im Klartext, sonst nil. Die Sperre selbst wird nicht hier
  # entschieden, sondern in permissions_items (dort hängt sie an mehreren Rollen);
  # eine zweite Ableitung würde davon abdriften.
  #
  # Drei Ursachen, drei Texte. Ohne jede Zuordnung verwies der frühere
  # Einheitstext auf die Saison und schickte die Fehlersuche in die falsche
  # Richtung; zeigen die IDs auf gelöschte Teams, stimmt er ebenso nicht.
  # perms spart die zweite (teure) Auswertung, wenn der Aufrufer sie schon hat.
  def login_blocked_message(perms = permissions_items)
    return nil unless perms[:login_blocked]

    if teams.blank?
      'Deinem Konto ist kein Team zugewiesen. Bitte wende dich an den Vereinsmanager deines Vereins.'
    elsif !Team.where(id: teams).exists?
      'Die zugewiesenen Teams existieren nicht mehr. Bitte wende dich an den Vereinsmanager deines Vereins.'
    else
      'Keine Teams in der aktuellen Saison.'
    end
  end

  def fullname
    [first_name, last_name].join ' '
  end

  def full_with_username
    "#{fullname} (#{user_name})"
  end

  # Fehler, bei denen die Gegenstelle nicht erreichbar war oder die Zustellung
  # abgebrochen ist. Nur diese werden abgefangen: Sie gehen niemanden ausser
  # dem Aufrufer etwas an, treffen alle Nutzer gleichermassen zufaellig und
  # koennen beim naechsten Versuch klappen.
  #
  # Alles andere bleibt bewusst ein Serverfehler. Der Mailtext wird nicht aus
  # einer Datei gerendert, sondern von TemplatedMailer aus der Tabelle
  # email_templates geholt, die Admins unter /verwaltung/email-vorlagen
  # bearbeiten – und zwar erst innerhalb von deliver_now. Eine dort eingetragene
  # kaputte Absenderadresse oder ein defekter Platzhalter wuerde als
  # StandardError hier landen und den Passwort-Reset systemweit und dauerhaft
  # stumm ausser Betrieb setzen. Solche Fehler muessen laut auffallen.
  #
  # Die drei Net-Timeouts stehen einzeln in der Liste: Sie erben nicht von
  # IOError, sondern von Timeout::Error und darueber von RuntimeError. Ueber
  # IOError waeren sie nicht abgedeckt, und Timeout::Error als Ganzes zu fangen
  # waere zu weit gegriffen.
  #
  # Net::SMTPError ist ein Modul, kein Klasse; rescue prueft mit ===, das
  # funktioniert fuer Module genauso.
  #
  # Versand ueber Microsoft Graph (api#771): Alle Graph-Fehler stehen in der
  # Liste, auch GraphMail::PermanentError (abgelaufenes Secret, fehlende
  # Rechte, falscher Absender). Das ist ein Konfigurationsfehler, der laut
  # auffallen muss, aber das tut er schon: Die Delivery Method meldet ihn
  # selbst an Sentry, bevor sie ihn wirft. Durchgereicht haette er zwei
  # Nachteile: „Passwort vergessen“ antwortete mit einem Serverfehler, und
  # zwar nur bei existierenden Benutzernamen. Solange das Secret abgelaufen
  # ist, liesse sich so von aussen pruefen, welche Benutzernamen es gibt; die
  # Antwort soll das ausdruecklich nicht verraten (SessionsController).
  MAIL_TRANSPORT_ERRORS = [
    Net::SMTPError, Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout,
    IOError, SocketError,
    Errno::ECONNREFUSED, Errno::ECONNRESET, Errno::EHOSTUNREACH, OpenSSL::SSL::SSLError,
    GraphMail::Error
  ].freeze

  # --- Links zum (erstmaligen) Setzen des Passworts ------------------------
  # In der Datenbank steht nur der SHA256-Digest des Tokens und ein
  # Ablaufzeitpunkt, der Klartext existiert nur im Link der Mail. Bis 2.8.0
  # lag das Token im Klartext und lief nie ab; wer die Datenbank lesen konnte,
  # hätte damit jedes Konto mit offenem Link übernehmen können.
  #
  # „Passwort vergessen" und der Versand aus der Verwaltung gelten 24 Stunden.
  # Einladungen für neu angelegte Konten (Benutzerverwaltung, Schiedsrichter-Massenanlage,
  # Kursleitung) gelten länger, weil sie oft erst Tage später geöffnet werden.
  PASSWORD_RESET_VALIDITY = 24.hours
  ACCOUNT_INVITATION_VALIDITY = 14.days

  # So lange stellt „Passwort vergessen" keinen neuen Link aus, solange der
  # zuletzt verschickte noch gilt. Ein neuer Link macht den vorigen ungültig;
  # nach einem Doppelklick oder ungeduldigem Nachfordern öffneten Nutzer die
  # erste Mail und scheiterten mit „Ungültiger oder abgelaufener Link"
  # (16./17.11.2026: 77 von 96 Versuchen). Die Mail braucht oft eine Minute.
  PASSWORD_RESET_RESEND_INTERVAL = 5.minutes

  # Setzt Digest und Ablauf (ohne zu speichern) und liefert das Token im
  # Klartext für den Link zurück. Ein neues Token macht ein älteres ungültig.
  def issue_password_reset_token(valid_for: PASSWORD_RESET_VALIDITY)
    raw_token = SecureRandom.urlsafe_base64(32)
    self.password_reset_token_digest = Digest::SHA256.hexdigest(raw_token)
    self.password_reset_expires_at = valid_for.from_now
    self.password_reset_sent_at = Time.current
    raw_token
  end

  # Ein noch gültiger Link ging vor weniger als PASSWORD_RESET_RESEND_INTERVAL
  # raus. Dann verschickt „Passwort vergessen" keinen weiteren, damit der Link
  # in der ersten Mail gültig bleibt.
  def password_reset_recently_sent?
    password_reset_token_digest.present? &&
      password_reset_expires_at.present? && password_reset_expires_at.future? &&
      password_reset_sent_at.present? && password_reset_sent_at > PASSWORD_RESET_RESEND_INTERVAL.ago
  end

  def clear_password_reset_token
    self.password_reset_token_digest = nil
    self.password_reset_expires_at = nil
    self.password_reset_sent_at = nil
  end

  # Konto zu einem Link, solange er gilt. Leere Tokens dürfen nie zu einem
  # Vergleich mit NULL werden (sonst träfe es das erste Konto ohne Token), und
  # archivierte Konten setzen kein Passwort mehr.
  def self.find_by_password_reset_token(token)
    token = token.to_s
    return nil if token.blank?

    not_archived
      .where('password_reset_expires_at > ?', Time.current)
      .find_by(password_reset_token_digest: Digest::SHA256.hexdigest(token))
  end

  # Setzt ein frisches Reset-Token und verschickt den Link. Liefert zurück, ob
  # die Mail vom Mailserver angenommen wurde.
  #
  # Das setzt voraus, dass action_mailer.raise_delivery_errors aktiv ist
  # (config/environments/production.rb) – direkt darüber steht die
  # auskommentierte Gegenvariante. Wird die scharf geschaltet, schluckt
  # deliver_now den Fehler selbst, diese Methode liefert immer true, und der
  # ganze Rückgabewert wird still bedeutungslos. Kein Test schlägt dann an.
  #
  # Der Versand läuft synchron im Request (es gibt kein Job-Backend). Ein
  # hängender oder abweisender SMTP-Server darf den Aufrufer deshalb nicht mit
  # einem Serverfehler abbrechen: Das Token ist an dieser Stelle bereits
  # rotiert, beim Anlegen eines Kontos ist der Datensatz schon gespeichert. Der
  # Aufrufer entscheidet, ob der Fehlschlag sichtbar wird – die offene
  # „Passwort vergessen"-Route antwortet bewusst immer gleich, die Verwaltung
  # meldet ihn (Sentry SAISONMANAGER-1X).
  #
  # Das save steht ausserhalb des rescue: Ein Schreibfehler ist ein
  # Datenbankproblem und darf nicht als Mailproblem gemeldet werden.
  # valid_for: Beim Anlegen eines Kontos ist der Link eine Einladung und gilt
  # ACCOUNT_INVITATION_VALIDITY, sonst 24 Stunden.
  def send_reset_information(valid_for: PASSWORD_RESET_VALIDITY)
    token = issue_password_reset_token(valid_for:)
    return false unless save(validate: false)

    deliver_reset_information(token)
  end

  # „Passwort vergessen": wie send_reset_information, aber ohne neuen Link,
  # solange der zuletzt verschickte noch frisch ist (password_reset_recently_sent?).
  #
  # Prüfen und Ausstellen laufen unter einer Zeilensperre. Ohne sie sahen zwei
  # fast gleichzeitige Anfragen (Doppelklick, mehrere Puma-Worker) beide keinen
  # frischen Link, beide verschickten eine Mail, und der erste Link war wieder
  # ungültig. with_lock lädt den Datensatz neu, die zweite Anfrage sieht also
  # den Zeitstempel der ersten. Der langsame Mailversand läuft erst nach der
  # Sperre; verschicken darf nur die Anfrage, die das Token ausgestellt hat.
  def request_password_reset
    token = with_lock do
      next if password_reset_recently_sent?

      issued = issue_password_reset_token
      issued if save(validate: false)
    end
    token ? deliver_reset_information(token) : false
  end

  # Nach einem gescheiterten Versand true, wenn offen ist, ob die Mail doch
  # ankam (GraphMail::AmbiguousError). Der Aufrufer kann das anders melden als
  # „nicht versendet“: Ein erneuter Versand machte den Link der vielleicht
  # angekommenen Mail ungültig.
  attr_reader :reset_delivery_unclear

  def deliver_reset_information(token)
    @reset_delivery_unclear = false
    UserMailer.reset_password(self, token).deliver_now
    true
  rescue GraphMail::AmbiguousError => e
    # Die Mail kann angekommen sein. Die Sperre gegen schnelles Nachfordern
    # bleibt deshalb stehen: Ein zweites „Passwort vergessen“ stellte sonst
    # einen neuen Link aus und entwertete den der ersten Mail. Gemeldet hat
    # den Fehler schon die Delivery Method.
    Rails.logger.error("Passwort-Reset-Mail: Zustellung unklar – User #{id}: #{e.message}")
    @reset_delivery_unclear = true
    false
  rescue *MAIL_TRANSPORT_ERRORS => e
    Rails.logger.error(
      "Passwort-Reset-Mail fehlgeschlagen (Transport) – User #{id}: #{e.class}: #{e.message}"
    )
    Sentry.capture_exception(e) if defined?(Sentry)
    # Die Mail ist nicht angekommen, also darf ein erneutes „Passwort
    # vergessen" nicht an der Sperre für schnelles Nachfordern hängen bleiben.
    update_column(:password_reset_sent_at, nil)
    false
  rescue StandardError
    # Auch bei jedem anderen Fehler ging keine Mail raus. Die Sperre aufheben,
    # den Fehler aber weiterreichen, damit er sichtbar bleibt.
    update_column(:password_reset_sent_at, nil)
    raise
  end
  private :deliver_reset_information

  # --- E-Mail-Änderung mit Bestätigung (Double-Opt-In) ---------------------
  # Die neue Adresse wird als pending_email vorgemerkt und erst wirksam, wenn
  # der Bestätigungslink innerhalb der Frist geklickt wurde. Gespeichert wird
  # nur der SHA256-Digest des Tokens (analog GameDaySecretaryLink).

  EMAIL_CONFIRMATION_VALIDITY = 24.hours
  # Frühestens nach dieser Wartezeit darf dasselbe Konto die nächste
  # Bestätigungsmail anfordern (bremst Mail-Bombing an fremde Adressen –
  # Cookie-Requests laufen nicht durch die Rack::Attack-Key-Throttles).
  EMAIL_CONFIRMATION_RESEND_INTERVAL = 1.minute

  # Startet die Änderung und liefert das Roh-Token für den Mail-Link zurück.
  # Eine noch offene Änderung wird dabei überschrieben.
  def start_email_change!(new_email)
    raw_token = SecureRandom.urlsafe_base64(32)
    update!(
      pending_email: new_email,
      email_confirmation_token_digest: Digest::SHA256.hexdigest(raw_token),
      email_confirmation_expires_at: EMAIL_CONFIRMATION_VALIDITY.from_now
    )
    raw_token
  end

  def confirm_email_change!
    new_email = pending_email
    transaction do
      # Die operative Schiri-Adresse (Ansetzungen, RSK-Mails) zieht mit: Bei
      # Schiris mit Benutzerkonto ist „Mein Konto" die einzige Stelle, an der
      # die Adresse gepflegt wird (das Profil-Feld ist dort read-only).
      # save(validate: false): Es ändert sich nur die E-Mail (auf Referee
      # unvalidiert) – ein in anderen Feldern invalider Alt-Datensatz darf die
      # Bestätigung nicht mit schiri-fremden Fehlermeldungen abbrechen.
      if referee
        referee.email = new_email
        referee.save!(validate: false)
      end
      update!(
        email: new_email,
        pending_email: nil,
        email_confirmation_token_digest: nil,
        email_confirmation_expires_at: nil
      )
    end
  end

  def email_change_pending?
    pending_email.present? && email_confirmation_expires_at&.future?
  end

  # Zeitpunkt des letzten Anstoßens, abgeleitet aus dem Ablaufzeitpunkt
  # (spart ein eigenes sent_at-Feld).
  def email_change_started_at
    email_confirmation_expires_at && email_confirmation_expires_at - EMAIL_CONFIRMATION_VALIDITY
  end

  # Leere Tokens dürfen nie zu einem NULL-Vergleich werden (Account-Übernahme-
  # Falle, siehe UsersController#reset_password_token) – daher erst normalisieren.
  def self.find_by_email_confirmation_token(raw_token)
    token = raw_token.to_s.presence
    return nil unless token

    # not_archived: Wer zwischen Anstoßen und Bestätigen archiviert wurde, kann
    # sich nicht mehr einloggen – dann soll auch der Link nichts mehr ändern.
    not_archived
      .where('email_confirmation_expires_at > ?', Time.current)
      .find_by(email_confirmation_token_digest: Digest::SHA256.hexdigest(token))
  end

  # Die Teammanager einer Mannschaft, die Info-Mails nicht abbestellt haben.
  #
  # `users.teams` ist die TM-Team-Liste (Vereinsmanager verwalten über den Verein,
  # nicht über dieses Array), zusätzlich gegen permission_hash[:tm] abgesichert.
  # Das alte active-Flag wird bewusst nicht geprüft: Es ist seit der Archivierung
  # nirgends mehr setzbar und würde Bestandskonten mit active=false unsichtbar vom
  # Versand ausschließen.
  #
  # Eine Stelle für zwei Verteiler (Schiri-Feedback und Spieltagsbestätigung der
  # Gastmannschaften): Beide meinen dieselbe Personengruppe, und eine Kopie der
  # Abfrage wäre genau die Art Unterschied, die erst auffällt, wenn eine Pflicht-
  # Mail bei einem der beiden Wege ausbleibt.
  def self.team_managers(team_id)
    not_archived
      .where('? = ANY(teams)', team_id)
      .where(receive_info_mails: true)
      .where.not(email: [nil, ''])
      .select { |user| user.permission_hash[:tm].to_a.include?(team_id) }
  end

  # Wie send_reset_information, aber mit Begrüßungs-Mail (Benutzername + Link zum
  # erstmaligen Passwort-Setzen) für ein frisch angelegtes Schiedsrichter-Konto.
  #
  # deliver_later für die Massenanlage: Hundert Zustellungen im Request wären ein
  # Timeout, und der Abbruch träfe die Konten, die dann schon angelegt sind.
  # Liefert zurück, ob die Mail auf den Weg gebracht wurde.
  def send_referee_account_information(deliver_later: false)
    token = issue_password_reset_token(valid_for: ACCOUNT_INVITATION_VALIDITY)
    return false unless save(validate: false)

    mail = UserMailer.referee_account_created(self, token)
    deliver_later ? mail.deliver_later : mail.deliver_now
    true
  end

  # rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
  def permissions_items
    result = {}
    ph = permission_hash

    has_tm_role = permissions.any? { |p| p['user_group_id'].to_i == 5 }
    has_schiri_role = permissions.any? { |p| p['user_group_id'].to_i == 6 }
    # Ein TM ohne Team wird nur dann für den Login gesperrt, wenn er/sie auch
    # sonst keine nutzbare Rolle hat. RSK, Ansetzer und die
    # Schiri-Selfservice-Rolle sind eigenständige Rollen und dürfen nicht
    # durch die TM-Sperre ausgesperrt werden (sonst greift der Early-Return
    # unten und alle Schiedsrichter-Rechte fehlen).
    tm_blocked = has_tm_role && ph[:tm].blank? &&
                 ph[:admin].blank? && ph[:sbk].blank? && ph[:vm].blank? &&
                 ph[:rsk].blank? && ph[:ansetzer].blank? && !has_schiri_role
    result[:login_blocked] = tm_blocked

    return result if tm_blocked

    # Beobachtungsbögen des Schiedsrichtercoaches – VOR dem Early-Return unten
    # und außerhalb seiner Bedingung. Der Early-Return bricht für ein REINES
    # Schiedsrichterkonto ab und vergibt danach gar nichts mehr; genau das ist
    # aber der Normalfall eines Coaches. Stünden die beiden Schlüssel weiter
    # unten, bekäme sie nur, wer zusätzlich RSK, Ansetzer, VM, TM oder Admin ist.
    # Hier oben gelten sie für beide Wege.
    result[:show_page_referee_observations] = referee_id.present?
    result[:menu_item_referee_observations] = referee_coach_qualified?
    # Eigene abgegebene Bögen ansehen und korrigieren (feedback#74). Bleibt auch
    # nach Ablauf der B-Qualifikation, solange es Bögen dieses Coaches gibt; die
    # Spielauswahl ist dann leer (RefereeObservationsController#games).
    result[:menu_item_referee_observations_own] =
      result[:menu_item_referee_observations] ||
      (referee_id.present? && RefereeObservation.for_coach(referee_id).exists?)
    # Kursleitung – ebenfalls vor dem Early-Return, weil die Rolle mit der
    # Schiedsrichter-Rolle kombinierbar ist.
    result[:menu_item_referee_courses_lead] = ph[:course_lead].present? && course_lead_access?
    # Kursanmeldung im Schiri-Portal, ebenfalls vor dem Early-Return.
    result[:menu_item_referee_courses_portal] = referee_id.present? && Setting.referee_courses_enabled?

    if has_schiri_role && !ph[:admin].present? && !ph[:sbk].present? && !ph[:rsk].present? && !ph[:ansetzer].present? && !ph[:vm].present? && !ph[:tm].present?
      result[:menu_item_referee_profile] = true
      result[:show_page_referee_profile] = true
      return result
    end

    # Expliziter Admin-Boolean für das Frontend: Der ans Frontend gesendete
    # `permissions`-Hash ist dieser permissions_items-Hash (NICHT permission_hash),
    # daher braucht das Frontend hier einen eigenen Schlüssel, um „ist Admin?" zu
    # prüfen (z. B. für die Pflege bundesweiter Kataloge wie Lizenzstufen).
    result[:admin] = ph[:admin].present?
    # Seite „Meine Aufgaben“ (UserTasks)
    result[:menu_item_tasks] = UserTasks.responsible?(ph)
    # Liga-Kennung (Staffeln derselben Liga, api#891): Admin und SBK FD.
    result[:league_division_key] = League.division_key_editor?(self)

    # show league admin menu item
    result[:menu_item_league_admin] = ph[:admin].present? || ph[:sbk].present?
    # Vereinsverwaltung: Verband sieht seine Vereine, der Vereinsmanager den
    # eigenen. Was er darin ändern darf, regelt club_edit_restricted.
    result[:menu_item_club_admin] = ph[:admin].present? || ph[:sbk].present? || ph[:vm].present?
    # SBK-Übersicht „Spielberichte": Kontrolle der abgegebenen Berichte.
    result[:menu_item_match_report_admin] = ph[:admin].present? || ph[:sbk].present?
    # Ansprechpersonen der Vereine und Mannschaften: gleiche Ebene wie die
    # Ligaverwaltung – wer den Spielbetrieb führt, führt auch den Schriftverkehr.
    result[:menu_item_contact_admin] = ph[:admin].present? || ph[:sbk].present?
    result[:menu_item_player_admin] = ph[:admin].present? || ph[:sbk].present?
    result[:menu_item_player_admin_vm] = ph[:vm].present?

    result[:menu_item_licence_list] =
      ph[:admin].present? || ph[:sbk].present? || ph[:vm].present? || ph[:tm].present?
    result[:menu_item_licence_club_admin] = ph[:vm].present? || ph[:tm].present?
    result[:menu_item_licence_admin] = ph[:admin].present? || ph[:sbk].present?
    # Dokumentarten-Katalog (Lizenz-Pflichtdokumente): Admin global, SBK für den eigenen Verband
    result[:menu_item_document_type_admin] = ph[:admin].present? || ph[:sbk].present?
    has_full_referee_access = ph[:admin].present? || (ph[:rsk].present? && ph[:rsk].include?(0))
    # Schiedsrichterdaten (inkl. Lizenzlisten) sind dem Schiedsrichterwesen
    # vorbehalten: Admin und RSK. Ansetzer brauchen Lesezugriff für die
    # Ansetzung, bekommen aber – wie LV-RSK – nur eingeschränkten Zugriff (kein
    # Anlegen/Volledit). Die SBK (Spielbetrieb) hat hier bewusst KEINEN Zugriff.
    result[:menu_item_referee_admin] = ph[:admin].present? || ph[:rsk].present? || ph[:ansetzer].present?
    result[:referee_edit_restricted] = !has_full_referee_access if result[:menu_item_referee_admin]
    # Neue Schiedsrichter anlegen: nur Admin + FD-RSK (global). LV-RSK bearbeitet
    # nur Bestandsdaten.
    result[:referee_can_create] = has_full_referee_access if result[:menu_item_referee_admin]
    # Benutzerkonto für einen bestehenden Schiri anlegen: auch LV-RSK erlaubt.
    result[:referee_can_create_user] = ph[:admin].present? || ph[:rsk].present? if result[:menu_item_referee_admin]
    result[:referee_can_delete_user] = ph[:admin].present? if result[:menu_item_referee_admin]
    # E-Mail-Import und Massenanlage von Konten: Beides greift in einem Zug über
    # alle Verbände hinweg und bleibt daher der Verwaltung vorbehalten.
    result[:referee_account_tools] = ph[:admin].present? if result[:menu_item_referee_admin]
    # Ansetzungen macht die Ansetzer-Rolle (in manchen LV von der RSK getrennt).
    # Sichtbar nur, wenn die Ansetzungslogik für den Landesverband freigeschaltet
    # ist (referee_assignment_enabled). National (FD, ohne LV) ist immer aktiv.
    ansetzer_active = referee_assignment_active_for_ansetzer?(ph)
    # Weg 3: Wo ein Verband die Ansetzung außerhalb der SBK erlaubt, aber nicht
    # auf Personenebene, pflegt die RSK dieselbe Liste in einem reduzierten Modus
    # (Verein oder Freitext) – derselbe Menüpunkt, andere Ansicht.
    rsk_club_mode = referee_assignment_club_mode_for_rsk?(ph)
    result[:menu_item_referee_assignments] = ph[:admin].present? || ansetzer_active || rsk_club_mode
    # Sagt dem Frontend, welche der beiden Ansichten der Menüpunkt zeigt. Die
    # Personenebene gewinnt, damit sich nie beide Wege auf dasselbe Spiel legen:
    # wer in Verband A ansetzt und in Verband B RSK ist, bekommt die
    # personenscharfe Ansicht (zwei Reiter sind bewusst nicht gebaut, siehe #403).
    result[:referee_assignment_club_mode] = rsk_club_mode && !ansetzer_active && ph[:admin].blank?
    # Wochenend-Verfügbarkeitsübersicht der Schiris („war room") – gehört zur
    # personenscharfen Ansetzung (Weg 2) und bleibt deshalb an ansetzer_active
    # gebunden; im reduzierten Modus gibt es keine Verfügbarkeiten zu sichten.
    result[:menu_item_referee_availability] = ph[:admin].present? || ansetzer_active
    # Anträge der Schiris auf Vereins-Ausschlüsse und deren Pflege am Schiri-Profil.
    # Entschieden wird bundesweit von der RSK von Floorball Deutschland (bis 2.0
    # von der FD-Ansetzung), dorthin geht auch die Antragsmail. Ein Landesverband
    # soll die Anträge weder sehen noch entscheiden.
    result[:menu_item_referee_exclusions] =
      ph[:admin].present? || (ph[:rsk].present? && ph[:rsk].include?(0))
    # Korrekturanträge zu den Stammdaten (Name, Geburtsdatum, Verein) entscheidet
    # dagegen die RSK des zuständigen Landesverbands: Es geht um Stammdaten und
    # nicht um Ansetzbarkeit.
    result[:menu_item_referee_change_requests] = ph[:admin].present? || ph[:rsk].present?
    # Strafcode-Verwaltung („Einstellungen" im Schiedsrichterwesen) – nur Admin.
    result[:menu_item_referee_settings] = ph[:admin].present?
    # Schiri-Feedback der Vereine ist nur am Schiri-Profil sichtbar – für Admin
    # sowie die global gescopten FD-Rollen (RSK/Ansetzer mit Spielbetrieb 0).
    result[:referee_feedback_view] =
      ph[:admin].present? ||
      (ph[:rsk].present? && ph[:rsk].include?(0)) ||
      (ph[:ansetzer].present? && ph[:ansetzer].include?(0))
    # Beobachtungen am Schiri-Profil in der Verwaltung. Bewusst weiter gefasst
    # als referee_feedback_view: Ein Landesverband, der selbst coacht, muss seine
    # eigenen Bögen sehen. Begrenzt wird nicht die Rolle, sondern der
    # Spielbetrieb (RefereeObservationPolicy#admin_scope).
    result[:referee_observation_view] =
      ph[:admin].present? || ph[:rsk].present? || ph[:ansetzer].present?
    # Kurshistorie am Schiri-Profil (Admin::RefereesController#courses). Der
    # Vereinsmanager sieht das Profil seiner Vereinsschiris, die Kursergebnisse
    # aber nicht.
    result[:referee_course_history_view] =
      ph[:admin].present? || ph[:rsk].present? || ph[:ansetzer].present?
    # Zuruecknehmen und Wiederherstellen eines Bogens. Enger als das Lesen: Die
    # Ansetzung sieht die Boegen, greift aber nicht in sie ein
    # (RefereeObservationPolicy#can_moderate?). Ohne eigenen Schluessel stuende
    # der Knopf auch bei ihr in der Maske und liefe in eine Absage.
    result[:referee_observation_moderate] = ph[:admin].present? || ph[:rsk].present?
    # Bei abgeschaltetem CSV-Import bleibt der Menuepunkt, solange der Importeur
    # noch offene Zeilen hat -- die muessen sich abarbeiten lassen. Die Abfrage
    # laeuft nur fuer die wenigen Konten mit vollem Schiri-Zugriff.
    csv_import_enabled = Setting.referee_course_csv_import_enabled?
    result[:menu_item_referee_course_import] =
      has_full_referee_access &&
      (csv_import_enabled || RefereeCourseResult.open_in_active_import.exists?)
    # Steuert den Upload-Knopf in der Importliste (die API sperrt ohnehin).
    result[:referee_course_import_upload] = has_full_referee_access && csv_import_enabled
    result[:menu_item_referee_course_review] = has_full_referee_access || lv_rsk_review_enabled?(ph)
    # Lizenzvergabe fuer Kurse im System: nur FD (Admin, FD-RSK).
    result[:menu_item_referee_course_licensing] = has_full_referee_access && Setting.referee_courses_enabled?
    # Kurse im System: Admin und RSK, sofern der Schalter fuer mindestens einen
    # ihrer Landesverbaende an ist (RefereeCoursePolicy#any_access?).
    result[:menu_item_referee_courses] =
      (ph[:admin].present? || ph[:rsk].present?) && RefereeCoursePolicy.new(self).any_access?
    # Rechnungsexport der Kurse: wer Kurse verwaltet, exportiert fuer seine LV.
    result[:menu_item_referee_course_billing] = result[:menu_item_referee_courses]
    result[:menu_item_referee_vm] = ph[:vm].present?
    # Kursanmeldung durch den Verein (ClubRefereeCoursesController).
    result[:menu_item_club_referee_courses] = ph[:vm].present? && Setting.referee_courses_enabled?
    result[:menu_item_player_vm] = ph[:vm].present? || ph[:tm].present?
    # Portal „Meine Auswärtsspieltage" für Gastmannschafts-Bestätigung (TM/VM).
    # Der Menüpunkt erscheint nur, wenn für eine der verantworteten Mannschaften
    # überhaupt ein Spieltagsbericht greift, denn ohne Fragen gibt es
    # nichts zu bestätigen.
    result[:menu_item_team_game_days] = manages_game_day_checklist_team?(ph)
    # Der Zugriff auf die Seite bleibt bewusst rein rollenbasiert (Route-Guard im
    # Frontend). Grund: Der Berechtigungs-Hash entsteht beim Login und liegt
    # danach im localStorage. Legt ein Landesverband seine erste Frage
    # mitten in der Saison an, wäre die Seite für bereits angemeldete TM/VM sonst
    # auch per Direktlink gesperrt – und die Bestätigung ist nur 48 Stunden lang
    # möglich, danach gilt ein Spieltag automatisch als bestätigt.
    result[:page_team_game_days] = ph[:tm].present? || ph[:vm].present?
    # Portal „Spielsekretariat" – Vereine geben sich selbst den Einmal-Link für
    # den Tisch. Rein rollenbasiert wie page_team_game_days: ob für einen
    # konkreten Spieltag ein Link erzeugt werden darf, entscheidet ohnehin erst
    # der Endpunkt (GameDaySecretaryLinksController). Admin und SBK erzeugen ihre
    # Links weiterhin in der Spielplan-Verwaltung, für sie wäre die Liste der
    # halbe Spielplan – sie bekommen den Menüpunkt deshalb nicht über die Rolle.
    result[:menu_item_secretary_links] = ph[:tm].present? || ph[:vm].present?
    result[:page_secretary_links] = ph[:tm].present? || ph[:vm].present?
    # Portal „Schiri-Feedback" – verpflichtende Rückmeldung der Vereine nach dem
    # Spiel. Nur sichtbar, wenn der/die Nutzer:in tatsächlich eine Mannschaft in
    # einer feedback-pflichtigen Liga (referee_feedback_enabled, z. B. 1. BL)
    # verantwortet – als TM (eigene Teams) oder VM (Teams des eigenen Vereins).
    result[:menu_item_referee_feedback] = manages_referee_feedback_team?(ph)
    # Globaler Admin und global gescopter SBK (z. B. FD-SBK, ph[:sbk] enthält 0)
    # bekommen den vollen Verbandsverwaltungs-View über alle Landesverbände.
    global_sbk = ph[:sbk].present? && ph[:sbk].include?(0)
    result[:menu_item_state_association_admin] = ph[:admin].present? || global_sbk
    # Streaming-Bereich: Der Streamschlüssel sendet auf den Verbandskanal, und die
    # Übertragungen der Bundesligen richtet eine Stelle zentral ein. Deshalb
    # global -- ein Landesverbands-SBK hat hier nichts zu tun und soll die
    # Schlüssel fremder Vereine auch nicht sehen.
    result[:menu_item_streaming_admin] = ph[:admin].present? || global_sbk
    result[:menu_item_state_association_sbk] = sbk_state_association_menu_item?(ph)
    # Anlegen/Löschen ganzer Landesverbände sowie das Umhängen des übergeordneten
    # Verbands bleiben globalen Admins vorbehalten (Backend: authorize_admin! /
    # parent_id-Strip). Der globale SBK verwaltet alle LVs, aber nicht deren Lebenszyklus.
    result[:state_association_manage_lifecycle] = ph[:admin].present?
    # Spielbetriebe anlegen und pflegen: nur BUNDESWEITE Admins, also `0` im
    # Scope. Strenger als jeder andere Punkt hier, weil an einem Spielbetrieb
    # zwei Felder haengen, die Rechte verschieben: `state_association_id` holt
    # die Vereine eines fremden Verbandsbaums herueber, `national` hebt SBK, RSK
    # und Ansetzer dieses Spielbetriebs auf globalen Scope. Begruendung im
    # Langen an Admin::GameOperationsController.
    result[:menu_item_game_operation_admin] = ph[:admin].present? && ph[:admin].include?(0)
    result[:menu_item_api_key_admin] = ph[:admin].present?
    result[:menu_item_transfer_requests] = ph[:admin].present? || ph[:sbk].present? || ph[:vm].present?
    result[:menu_item_transfer_requests_sbk] = ph[:admin].present? || ph[:sbk].present?
    # Zweitlizenz- und Tauschanträge (#1063): Admin, SBK, VM und TM, solange der
    # Ablauf eingeschaltet ist oder noch Anträge offen sind oder auf eine
    # Korrektur warten (Schalter aus: laufende gehen weiter).
    result[:menu_item_gf_requests] = %i[admin sbk vm tm].any? { |k| ph[k].present? } &&
                                     (GfLicenseRequest.enabled? || GfLicenseRequest.pending_any?)
    # SBK-Menüpunkt „Verfahrensvorschläge" (manueller VSK-Workflow). Nur
    # sichtbar, wenn mindestens einer der zugeordneten Landesverbände die
    # manuelle Verfahrenseröffnung aktiviert hat – sonst gehen die Berichte
    # automatisch an die VSK und der Menüpunkt bliebe dauerhaft leer.
    result[:menu_item_proceeding_proposal_admin] = ph[:admin].present? || manual_proceeding_active_for_sbk?(ph)
    result[:menu_item_player_change_requests] = ph[:admin].present? || ph[:sbk].present? || ph[:vm].present?
    result[:create_player_change_request] = ph[:vm].present? || ph[:admin].present?
    result[:approve_player_change_request] = ph[:admin].present? || ph[:sbk].present?
    # RSK verwaltet die eigenen Schiedsrichterwesen-Konten (RSK/Ansetzer) selbst;
    # der Scope steckt in scoped_users bzw. require_admin_for_elevated_target!.
    result[:menu_item_user_admin] = ph[:admin].present? || ph[:sbk].present? || ph[:rsk].present?
    result[:user_delete] = ph[:admin].present?
    # Mehrfachrollen (Rollen je Konto hinzufügen/entfernen, z. B. RSK + Ansetzer).
    # Welche Rolle dabei vergeben werden darf, sagen die assign_role_*-Flags.
    result[:manage_user_roles] = ph[:admin].present? || ph[:sbk].present? || ph[:rsk].present?
    # VM dürfen TM-/VM-Konten im Scope ihres Vereins anlegen (Backend:
    # UsersController#create + authorize_user_management!).
    result[:menu_item_user_create] =
      ph[:admin].present? || ph[:sbk].present? || ph[:rsk].present? || ph[:vm].present?
    # Welche Rollen die Maske zur Auswahl stellen darf. Einzeln als Boolean,
    # weil der ans Frontend gehende permissions-Hash flach ist; Quelle der
    # Wahrheit ist ASSIGNABLE_ROLE_IDS, geprüft wird serverseitig im
    # Admin::UsersController.
    assignable = assignable_role_ids(ph)
    result[:assign_role_admin]    = assignable.include?(1)
    result[:assign_role_sbk]      = assignable.include?(2)
    result[:assign_role_rsk]      = assignable.include?(3)
    result[:assign_role_vm]       = assignable.include?(4)
    result[:assign_role_tm]       = assignable.include?(5)
    result[:assign_role_ansetzer] = assignable.include?(7)
    result[:menu_item_user_vm] = ph[:vm].present?
    result[:menu_item_arena_admin] = ph[:admin].present? || ph[:sbk].present?
    # Spielorte löschen/zusammenführen ist destruktiv und verbandsübergreifend
    # (merge hängt Spieltage anderer Verbände um) – nur Admin und die global
    # gescopte FD-SBK (global_sbk); regionale SBK bleiben ausgeschlossen (Backend:
    # Admin::ArenasController#authorize_arena_lifecycle!, #62).
    result[:arena_manage_lifecycle] = ph[:admin].present? || global_sbk
    result[:menu_item_season_admin] = ph[:admin].present?
    result[:menu_item_analytics_admin] = ph[:admin].present?
    result[:menu_item_email_log_admin] = ph[:admin].present?
    result[:menu_item_email_template_admin] = ph[:admin].present?
    # Betriebszustand des Servers (Speicherplatz, Uploads, Datenbankgröße). Reine
    # Serverinnenansicht ohne fachlichen Bezug, daher nur Admin.
    result[:menu_item_system_health] = ph[:admin].present?

    # show permissions
    result[:show_league_index_admin] = ph[:admin].present? || ph[:sbk].present?

    # update permissions
    result[:update_player] = ph[:admin].present? || ph[:sbk].present?
    # Bedingungslos wahr und deshalb keine Antwort auf die Frage, wer anlegen
    # darf: Das Flag schaltet im Spielerformular nur die Beschriftung des
    # Anlegen-Modus. Die echte Entscheidung ist vereinsgebunden und fällt in
    # `Club#user_permissions` (:create_player), geprüft in
    # PlayersController#admin_player_update.
    result[:create_player] = true
    result[:player_transfer] = ph[:admin].present? || ph[:sbk].present?
    result[:player_add_additional_clubs] = ph[:admin].present? || ph[:sbk].present?
    result[:player_remove_additional_clubs] = ph[:admin].present? || ph[:sbk].present?

    # Wie das Anlegen eine Vereinsentscheidung: Die Deaktivierung nimmt das
    # Profil aus der Spielerliste des Vereins und aus der Auswahl beim
    # Lizenzantrag (Player#deactivate!). Teammanager*innen sehen den Bestand
    # weiter und pflegen die E-Mail-Adresse (update_player_email), ordnen ihn
    # aber nicht (Backend: PlayersController#can_deactivate_player?, api#530).
    result[:player_deactivate] = ph[:admin].present? || ph[:sbk].present? || ph[:vm].present?
    result[:update_player_email] = ph[:vm].present? || ph[:tm].present?
    # Lizenz löschen (mit Pflicht-Begründung). Bewusst dieselbe Runde wie die
    # Sperre darunter: Wer eine Lizenz aussetzen darf, darf sie auch zurücknehmen.
    #
    # Den früheren Eintrag `player_set_license_to_transfer` gibt es nicht mehr. Er
    # gehörte zum Knopf „für Transfer ungültig setzen", und den braucht niemand
    # mehr: Jeder Vereinswechsel läuft über TransferRequest#execute_transfer!, das
    # eine Zeile vor Player#transfer selbst invalidate_licenses! ruft und die
    # Lizenzen des abgebenden Vereins auf TRANSFER setzt – auch bei der
    # Direktzuweisung, die intern denselben Weg nimmt. Der Knopf war zudem
    # admin-only, die SBK hat ihn nie gesehen.
    result[:player_delete_license] = ph[:admin].present? || ph[:sbk].present?
    # Erteilte Lizenz auf `beantragt` zuruecksetzen (License.resettable?), fuer den
    # Fall "erteilt, obwohl noch etwas fehlte". Eigenes Recht und nicht
    # player_delete_license mitbenutzt: Loeschen nimmt die Lizenz aus der
    # Vereinsansicht, Zuruecksetzen gibt den Antrag nur wieder in die Warteschlange.
    result[:player_reset_license] = ph[:admin].present? || ph[:sbk].present?
    # Antrag kostenfrei ablehnen (License.free_rejectable?): fällt aus der
    # Gebührenrechnung. Vorerst nur Admin, Entscheidung 01.10.2026.
    result[:player_free_reject_license] = ph[:admin].present?
    # Erst-/Zweitlizenz-Zuordnung (GF-Erwachsenenbereich) setzen/tauschen
    result[:player_set_gf_role] = ph[:admin].present? || ph[:sbk].present?
    result[:player_merge] = ph[:admin].present? || ph[:sbk].present?
    result[:player_suspend] = ph[:admin].present? || ph[:sbk].present?
    result[:referee_merge] = ph[:admin].present? || ph[:rsk].present?

    result[:club_deactivate] = ph[:admin].present? || ph[:sbk].present?
    # Vereinsanlage bleibt beim Verband: Der Landesverband entscheidet, wer den
    # Verein verwaltet, und den kann der Vereinsmanager nicht setzen.
    result[:club_create] = ph[:admin].present? || ph[:sbk].present?
    # Eingeschränktes Vereinsformular: Bundesland, Landesverband und
    # Spielbetrieb ordnen den Verein ein und bleiben dem Verband vorbehalten
    # (Gegenstück zu ClubsController#restricted_club_params).
    result[:club_edit_restricted] = !(ph[:admin].present? || ph[:sbk].present?)
    result[:team_delete] = ph[:admin].present? || ph[:sbk].present?

    result
  end
  # rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

  def club_ids
    permission_hash[:vm]
  end

  # Vereine, in denen das Konto Teammanager*in ist: die Vereine der eigenen
  # Mannschaften aus der laufenden Saison, bei einer Spielgemeinschaft alle
  # beteiligten (Team#all_club_ids).
  #
  # Das Gegenstück zu #club_ids (VM), und wie dort keine Rechteaussage: Ob der
  # Teammanager in diesen Vereinen anlegen und deaktivieren darf, hängt am
  # Schalter des jeweiligen Vereins (Club#user_permissions).
  #
  # Auf der Instanz gecacht, weil `Club#user_permissions` je Verein gefragt
  # wird; ohne den Cache entstünde in vm/clubs_and_teams je Verein eine
  # Team-Abfrage. `ph[:tm]` stammt immer aus diesem Konto, der Wert hängt also
  # an nichts anderem. Einzige Quelle für diese Liste – die zweite Fassung im
  # PlayersController delegiert hierher, damit die beiden nicht auseinanderlaufen.
  def tm_club_ids
    @tm_club_ids ||= begin
      team_ids = permission_hash[:tm]
      if team_ids.present?
        Team.current_season.where(id: team_ids).flat_map(&:all_club_ids).uniq
      else
        []
      end
    end
  end

  def sbk_state_association_menu_item?(perm_hash)
    !perm_hash[:admin].present? &&
      perm_hash[:sbk].present? &&
      !perm_hash[:sbk]&.include?(0)
  end

  # LV-RSK sieht die Kursergebnis-Freigabe nur, wenn mindestens einer seiner
  # Landesverbände den Kontrollprozess aktiviert hat
  # (effective_referee_license_review_enabled). Admin/globaler FD-RSK sind über
  # has_full_referee_access bereits abgedeckt.
  def lv_rsk_review_enabled?(perm_hash)
    go_ids = perm_hash[:rsk].to_a.reject(&:zero?)
    return false if go_ids.empty?

    sa_ids = GameOperation.where(id: go_ids).pluck(:state_association_id).compact.uniq
    StateAssociation.where(id: sa_ids).any?(&:effective_referee_license_review_enabled)
  end

  # Ist dieses Konto ein Schiedsrichtercoach (gültige Zusatzqualifikation „B…")?
  # Entscheidet allein über den Menüpunkt „Meine Beobachtungen"; ob zu einem
  # konkreten Spiel abgegeben werden darf, prüft RefereeObservationPolicy noch
  # einmal gegen den Spieltag.
  #
  # Die Abfrage läuft nur, wenn überhaupt ein Schiedsrichterprofil hängt – für
  # alle anderen Konten kostet der Schlüssel nichts.
  def referee_coach_qualified?
    return false if referee_id.blank?

    Referee.coach_qualified.exists?(id: referee_id)
  end

  # True, wenn die Ansetzungslogik für den/die Ansetzer:in aktiv ist. Globale
  # (nationale, FD-)Ansetzer (Spielbetrieb 0) sind immer aktiv; sonst muss
  # mindestens einer der zugeordneten Landesverbände referee_assignment_enabled
  # gesetzt haben.
  def referee_assignment_active_for_ansetzer?(perm_hash)
    return false unless perm_hash[:ansetzer].present?
    return true if perm_hash[:ansetzer].include?(0)

    referee_assignment_mode_reached?(perm_hash[:ansetzer], :person)
  end

  # True, wenn die RSK den reduzierten Modus (Weg 3: Verein oder Freitext) sieht:
  # mindestens einer der zugeordneten Landesverbände hat den Hauptschalter aktiv
  # und die Personenebene aus. Ist die Personenebene an, setzt dort die
  # Ansetzer-Rolle an und die RSK bekommt den Punkt über diesen Weg nicht.
  #
  # Global (Spielbetrieb 0) gescopte RSK und der nationale Spielbetrieb liegen
  # immer auf der Personenebene, also nie im reduzierten Modus.
  def referee_assignment_club_mode_for_rsk?(perm_hash)
    return false if perm_hash[:rsk].blank?
    return false if perm_hash[:rsk].include?(0)

    referee_assignment_mode_reached?(perm_hash[:rsk], :club)
  end

  # Hat mindestens einer der Landesverbände hinter diesen Spielbetrieben den
  # gesuchten Ansetzungsmodus? Die Auswertung der drei gestaffelten Schalter liegt
  # ausschließlich in StateAssociation#referee_assignment_mode – hier wird nur
  # gefragt, nie selbst kombiniert.
  def referee_assignment_mode_reached?(go_ids, mode)
    sa_ids = GameOperation.where(id: go_ids).pluck(:state_association_id).compact.uniq
    return false if sa_ids.empty?

    StateAssociation.where(id: sa_ids).any? { |sa| sa.referee_assignment_mode == mode }
  end

  # True, wenn für die SBK überhaupt Verfahrensvorschläge entstehen können: Der
  # zugehörige Landesverband muss die manuelle Verfahrenseröffnung aktiviert
  # haben (ProceedingProposal wird sonst gar nicht erst erzeugt, siehe
  # GameRefereeReportsController#_send_to_vsk). Die global gescopte FD-SBK
  # (Spielbetrieb 0) sieht den Punkt, sobald irgendein Verband ihn nutzt.
  def manual_proceeding_active_for_sbk?(perm_hash)
    return false if perm_hash[:sbk].blank?

    # Kein `where(manual_proceeding_creation: true)` mehr: Ein untergeordneter
    # Landesverband erbt den Schalter vom übergeordneten Verbund, in seiner
    # eigenen Zeile steht dann false – und umgekehrt ist ein dort stehendes true
    # nach dem Anhängen eines Verbunds nur noch ein Überbleibsel und darf den
    # Menüpunkt nicht mehr einblenden. Rund 15 Datensätze, das Laden kostet
    # weniger als die Vererbung in SQL nachzubauen; die Kette selbst löst
    # StateAssociation#settings_source über den je Request zwischengespeicherten
    # Verbandsbaum auf, hier ist also kein eigenes Vorladen nötig.
    return StateAssociation.all.any?(&:effective_manual_proceeding_creation) if perm_hash[:sbk].include?(0)

    sa_ids = GameOperation.where(id: perm_hash[:sbk]).pluck(:state_association_id).compact.uniq
    StateAssociation.where(id: sa_ids).any?(&:effective_manual_proceeding_creation)
  end

  # True, wenn der/die Nutzer:in mindestens eine Mannschaft verantwortet, die in
  # einer feedback-pflichtigen Liga der aktuellen Saison aktiv ist (TM: eigene
  # Teams; VM: Teams des eigenen Vereins). Berücksichtigt auch Pokal-/Zusatzligen
  # eines Teams (Team#all_league_ids).
  def manages_referee_feedback_team?(perm_hash)
    return false unless perm_hash[:tm].present? || perm_hash[:vm].present?

    enabled_league_ids = League.current_season.where(referee_feedback_enabled: true).pluck(:id)
    return false if enabled_league_ids.empty?

    team_ids = Array(perm_hash[:tm])
    team_ids += Team.where(club_id: Array(perm_hash[:vm])).pluck(:id) if perm_hash[:vm].present?
    return false if team_ids.empty?

    Team.where(id: team_ids).any? { |team| (team.all_league_ids & enabled_league_ids).present? }
  end

  # True, wenn der/die Nutzer:in mindestens eine Mannschaft verantwortet, die in
  # der aktuellen Saison in einem Spielbetrieb spielt, dessen Landesverband
  # Fragen für den Spieltagsbericht hinterlegt hat (mindestens eine). Ohne sie
  # gibt es am Spieltag nichts zu bestätigen (siehe
  # TeamGameDayConfirmationsController#checklist_items_for), der Menüpunkt bleibt
  # dann verborgen. Aufbau analog zu manages_referee_feedback_team?, inklusive
  # Pokal-/Zusatzligen eines Teams (Team#all_league_ids).
  def manages_game_day_checklist_team?(perm_hash)
    return false unless perm_hash[:tm].present? || perm_hash[:vm].present?

    # Kein `distinct` auf der Relation: der default_scope sortiert nach
    # position/id, was zusammen mit SELECT DISTINCT in Postgres scheitert.
    sa_ids = StateAssociationChecklistItem.pluck(:state_association_id).uniq
    return false if sa_ids.empty?

    go_ids = GameOperation.where(state_association_id: sa_ids).pluck(:id)
    checklist_league_ids = go_ids.present? ? League.current_season.where(game_operation_id: go_ids).pluck(:id) : []
    return false if checklist_league_ids.empty?

    team_ids = Array(perm_hash[:tm])
    team_ids += Team.where(club_id: Array(perm_hash[:vm])).pluck(:id) if perm_hash[:vm].present?
    return false if team_ids.empty?

    Team.where(id: team_ids).any? { |team| (team.all_league_ids & checklist_league_ids).present? }
  end

  def permission_hash
    result = {}

    tm_team_ids = []
    vm_club_ids = []
    sbk_go_ids = []
    rsk_go_ids = []
    ans_go_ids = []
    admin_go_ids = []

    all_league_ids = League.current_season.pluck(:id)

    permissions.each do |perm|
      go_id = perm['game_operation_id'].to_i

      case perm['user_group_id'].to_i
      when 5 # Teammanager
        tm_team_ids << Team.where(id: teams, league_id: all_league_ids).pluck(:id)
      when 4 # Vereinsmanager
        vm_club_ids << perm['club_id'].to_i if perm['club_id'].present?
      when 7 # Ansetzer
        ans_go_ids << go_id
      when 3 # RSK
        rsk_go_ids << go_id
      when 2 # SBK
        sbk_go_ids << go_id
      when 1 # Admin
        admin_go_ids << go_id
      when 6 # Schiedsrichter (self-service, no go_id needed)
        nil
      when COURSE_LEAD_ROLE_ID # Kursleitung, Rechte ueber RefereeCourseLead
        result[:course_lead] = true
      end
    end

    # Ein Vereinsmanager kann sich Mannschaften seines Vereins zuordnen und wird
    # für diese behandelt wie ein Teammanager -- ohne dafür eine zweite Rolle zu
    # brauchen. Gedacht für den Verein, der seine Mannschaften selbst betreut:
    # Die Mails, die an den Teammanager gehen (Spieltagsbericht, Schiri-Feedback),
    # erreichen dann ihn statt über den Sammelverteiler den ganzen Vorstand.
    #
    # Rechte kommen dadurch keine dazu: Für die Mannschaften des eigenen Vereins
    # trägt die VM-Rolle ohnehin schon jede Prüfung. Was sich ändert, ist die
    # Rolle, in der er dabei auftritt.
    #
    # Nur Mannschaften, die **vollständig** zu seinen eigenen Vereinen gehören:
    # der Verein der Mannschaft und jeder Spielgemeinschafts-Partner müssen in
    # seinen VM-Vereinen liegen. Nur die laufende Saison, eine Zuordnung, die aus
    # dem Verein herauswächst, fällt damit von selbst heraus.
    #
    # Die Teilmengen-Bedingung ist der Punkt, an dem die Zusage „keine neuen
    # Rechte" hängt, und sie muss beide Richtungen abdecken: `tm_club_ids` löst
    # eine Mannschaft später über `Team#all_club_ids` auf, also über Verein UND
    # Spielgemeinschafts-Partner. Eine SG-Mannschaft eines fremden Stammvereins
    # hätte darüber den ganzen fremden Verein aufgeschlossen -- Spielerprofile,
    # Lizenzdokumente (bis hin zur Zustimmung der Erziehungsberechtigten),
    # Spielberichte seiner Spieltage, Sekretariats- und Overlay-Zugang. Und die
    # umgekehrte Form genügt nicht: Eine Mannschaft des EIGENEN Vereins mit
    # einem fremden Partner in `syndicate_clubs` schlösse denselben fremden
    # Verein auf. Deshalb Teilmenge statt Schnittmenge.
    #
    # Preis: Für eine echte Spielgemeinschaft zweier Vereine kann sich der
    # Vereinsmanager nicht eintragen. Der Weg dafür ist die Teammanager-Rolle,
    # die der Verband vergibt.
    if vm_club_ids.present? && teams.present?
      tm_team_ids << Team.where(id: teams, league_id: all_league_ids)
                         .where('teams.club_id IN (:ids) AND ' \
                                '(teams.syndicate_clubs IS NULL OR ' \
                                'teams.syndicate_clubs <@ ARRAY[:ids]::integer[])',
                                ids: vm_club_ids)
                         .pluck(:id)
    end

    tm_team_ids.flatten!
    tm_team_ids.uniq!
    tm_team_ids.sort!
    rsk_go_ids.sort!.uniq!
    ans_go_ids.sort!.uniq!
    sbk_go_ids.sort!.uniq!
    admin_go_ids.sort!.uniq!

    # SBK/RSK/Ansetzer for a national-level GO (e.g. FD) gets global scope.
    # "National" is marked explicitly via GameOperation#national — it can no
    # longer be inferred from a missing state_association_id, since the FD
    # GameOperation is linked to its StateAssociation (for the federation logo).
    if sbk_go_ids.any? && !sbk_go_ids.include?(0) && GameOperation.where(id: sbk_go_ids, national: true).exists?
      sbk_go_ids = [0]
    end
    if rsk_go_ids.any? && !rsk_go_ids.include?(0) && GameOperation.where(id: rsk_go_ids, national: true).exists?
      rsk_go_ids = [0]
    end
    if ans_go_ids.any? && !ans_go_ids.include?(0) && GameOperation.where(id: ans_go_ids, national: true).exists?
      ans_go_ids = [0]
    end

    # Alle vorhandenen Spielbetriebe, und nicht mehr eine im Code gepflegte
    # Liste: Seit Spielbetriebe ueber die Oberflaeche entstehen (#492),
    # verschiebt jeder neue diesen Vergleich. Eine Rolle, die jeden einzelnen
    # Spielbetrieb aufzaehlt statt `0` zu tragen, fiele mit dem naechsten neuen
    # aus dem globalen Scope -- und verlöre dabei genau den Menuepunkt, ueber
    # den der neue Spielbetrieb angelegt wurde
    # (menu_item_game_operation_admin verlangt `0`).
    #
    # GameOperation.by_id ist je Request einmal geladen (Current), die Ableitung
    # kostet also keine zusaetzliche Abfrage.
    all_go = GameOperation.by_id.keys.sort

    result[:tm] = tm_team_ids if tm_team_ids.present?
    result[:vm] = vm_club_ids.uniq.sort if vm_club_ids.present?
    result[:rsk] = (all_go == rsk_go_ids ? [0] : rsk_go_ids) if rsk_go_ids.present?
    result[:ansetzer] = (all_go == ans_go_ids ? [0] : ans_go_ids) if ans_go_ids.present?
    result[:sbk] = (all_go == sbk_go_ids ? [0] : sbk_go_ids) if sbk_go_ids.present?
    result[:admin] = (all_go == admin_go_ids ? [0] : admin_go_ids) if admin_go_ids.present?

    result
  end

  # Ob die Kursleitung mindestens einen Kurs hat, fuer den der Schalter „Kurse
  # im System" an ist. Steuert den Menuepunkt „Meine Kurse".
  def course_lead_access?
    RefereeCourse.joins(:leads).where(referee_course_leads: { user_id: id }).distinct.any?(&:process_enabled?)
  end

  def self.login(login, password)
    return nil if login.blank? || password.blank?

    # Login ausschließlich per Benutzername, kleinschreibungsneutral. Der
    # eingehende Wert ist bereits kleingeschrieben (SessionsController); wir
    # vergleichen daher gegen LOWER(user_name), damit auch Bestandsnamen mit
    # Großbuchstaben anmeldbar sind.
    #
    # Die E-Mail-Adresse ist bewusst KEINE Login-Kennung: Sie darf mehrfach
    # vergeben sein (Schiri- und Vereinsmanager-Konto derselben Person, mehrere
    # Vereinsmanager an einem Vereins-Sammelpostfach). Ein E-Mail-Login würde
    # bei jeder solchen Doppelvergabe still aufhören zu funktionieren.
    user = User.where('LOWER(user_name) = ?', login.to_s.downcase).first

    return nil if user.blank?

    # Ein Konto ohne Hash kann sich nicht anmelden. Fachlich braucht das keine
    # eigene Prüfung, weil authenticate aus has_secure_password selbst auf
    # present? testet und dann false liefert, statt BCrypt mit einem leeren Hash
    # aufzurufen (activemodel, secure_password.rb).
    #
    # Gemeldet wird es dennoch: Ein leerer Hash ist ein Datendefekt und kein
    # normales Anmelde-Ergebnis. Solche Konten kann sonst niemand mehr benutzen,
    # und ohne diesen Eintrag sähe der Betrieb nur ein leeres 401 wie bei einem
    # Tippfehler. Bis zum Entfernen des MD5-Zweigs war das der Einstieg in die
    # Passwort-Migration, seither gibt es dafür keinen gültigen Fall mehr.
    if user.password_digest.blank?
      Rails.logger.error("Anmeldung abgelehnt, password_digest fehlt (User #{user.id})")
      Sentry.capture_message("login with blank password_digest, user: #{user.id}") if defined?(Sentry)
      return nil
    end

    return nil unless user.authenticate(password)

    # Archivierte Konten weist der Controller ab. Ihr last_login_at bleibt
    # unangetastet, damit der Inaktiv-Status nicht verfälscht wird.
    return user if user.archived?

    stamp_last_login(user)
    user
  end

  # last_login_at ist Buchhaltung, keine Anmeldebedingung. Das Passwort ist an
  # dieser Stelle bereits geprüft, die Identität also belegt.
  #
  # Bewusst update_column statt update: update lässt den ganzen Datensatz
  # validieren und gibt bei einem Fehler nur false zurück. Der Rückgabewert
  # entschied früher über die Anmeldung, womit ein Konto mit gültigem Passwort
  # an einem ganz anderen Feld scheitern konnte, ohne jede Spur in Log oder
  # Sentry. Nachgewiesen ausgesperrt haben:
  #
  # - Altname mit Leerzeichen am Rand plus kleinschreibungsneutrale Dublette.
  #   Die Gates auf `user_name_changed?` (siehe oben bei den Validierungen)
  #   sollen genau das verhindern, greifen hier aber nicht: normalize_user_name
  #   strippt den Namen und setzt damit selbst `user_name_changed?`.
  # - Altname mit Leerzeichen am Rand und Umlaut, über dieselbe Mechanik am
  #   Format-Validator.
  # - language außerhalb von LANGUAGES. Der Validator dort hat bewusst kein
  #   if-Gate, greift also bei jedem Speichern.
  #
  # update_column umgeht Validierungen UND Callbacks, schreibt also weder einen
  # gestrippten Namen zurück noch stolpert es über fremde Felder. Ein
  # Fehlschlag bleibt trotzdem melderelevant: Er heißt, dass die Zeile nicht
  # geschrieben wurde, und der Inaktiv-Status baut darauf auf.
  def self.stamp_last_login(user)
    return if user.update_column(:last_login_at, Time.now)

    Rails.logger.error("last_login_at konnte nicht geschrieben werden (User #{user.id})")
    Sentry.capture_message("last_login_at write failed, user: #{user.id}") if defined?(Sentry)
  rescue StandardError => e
    # Der Login darf hieran nicht scheitern: Die Anmeldung ist berechtigt, nur
    # der Zeitstempel fehlt dann.
    Rails.logger.error("last_login_at konnte nicht geschrieben werden (User #{user.id}): #{e.class}")
    Sentry.capture_exception(e) if defined?(Sentry)
  end

  # Rollen-IDs, die dieses Konto anderen Konten zuweisen (und wieder entziehen)
  # darf. Rollen werden additiv ausgewertet: Wer SBK und RSK ist, darf beides.
  # perm_hash ist durchreichbar, damit Aufrufer mit bereits geladenem
  # permission_hash (permissions_items) keine zweite Auflösung auslösen.
  def assignable_role_ids(perm_hash = permission_hash)
    ASSIGNABLE_ROLE_IDS.select { |own_role, _| perm_hash[own_role].present? }.values.flatten.uniq.sort
  end

  private

  # Die Schiedsrichter-Rolle steht für das Selfservice-Konto eines Schiris und
  # ist mit keiner anderen Rolle kombinierbar – in beide Richtungen. Sonst
  # bekäme ein Konto, das über sich selbst Auskunft gibt, zusätzlich
  # Verwaltungsrechte (bzw. umgekehrt), und permissions_items müsste zwei
  # widersprüchliche Menüs bedienen.
  def referee_role_not_combined
    role_ids = Array(permissions).map { |p| p['user_group_id'].to_i }.uniq - [COURSE_LEAD_ROLE_ID]
    return unless role_ids.include?(REFEREE_ROLE_ID) && role_ids.length > 1

    errors.add(:permissions, 'Die Schiedsrichter-Rolle kann nicht mit anderen Rollen kombiniert werden')
  end

  # Benutzernamen vor der Validierung nur um Rand-Whitespace bereinigen. Die
  # Groß-/Kleinschreibung bleibt erhalten; der Login vergleicht ohnehin
  # kleinschreibungsneutral (siehe self.login), sodass Bestandsnamen mit
  # Großbuchstaben weiterhin anmeldbar sind und nicht umgeschrieben werden.
  def normalize_user_name
    self.user_name = user_name.strip if user_name.present?
  end
end
