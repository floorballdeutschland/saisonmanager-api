# Statischer Katalog aller vom System verschickten E-Mails. Code-definierte Keys
# (Mailer + Action) mit Default-Betreff (als {{platzhalter}}-Template), Default-
# Absender/Reply-To und der Liste der im Betreff verfügbaren Platzhalter (für die
# Admin-UI). Quelle der Wahrheit für die Defaults; gepflegte EmailTemplate-
# Datensätze überschreiben einzelne Felder.
#
# Eintrag-Format:
#   'MailerClass#action' => {
#     mailer_class:, action_name:, description:,
#     default_subject:   '… {{platzhalter}} …',
#     default_from:      nil | 'adresse',          # nil = ApplicationMailer-Default
#     default_reply_to:  nil | 'adresse' | :dynamic, # :dynamic = zur Laufzeit im Mailer
#     placeholders:      [{ key: 'platzhalter', description: '…' }]
#   }
module EmailTemplateCatalog # rubocop:disable Metrics/ModuleLength -- reine Daten-/Katalogdatei
  ENTRIES = {
    'UserMailer#reset_password' => {
      mailer_class: 'UserMailer',
      action_name: 'reset_password',
      description: 'Link zum Zurücksetzen des Passworts (enthält den Benutzernamen und den Hinweis, dass der Login über den Benutzernamen läuft und nicht über die E-Mail-Adresse).',
      default_subject: 'Anleitung zum Passwort zurücksetzen im Saisonmanager',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'username', description: 'Benutzername des Kontos' },
        { key: 'link', description: 'Link zum Zurücksetzen des Passworts' }
      ]
    },
    'UserMailer#forgot_username' => {
      mailer_class: 'UserMailer',
      action_name: 'forgot_username',
      description: 'Erinnerung an den eigenen Benutzernamen, angefordert über „Benutzername vergessen" auf der Anmeldeseite. Listet alle Konten auf, die an der Adresse hängen; enthält bewusst kein Passwort und keinen Reset-Link. Ohne eigenen Betreff wechselt dieser bei mehreren gefundenen Konten in den Plural; ein hier gepflegter Betreff gilt dagegen immer, kann die Anzahl aber über {{count}} nennen.',
      default_subject: 'Dein Benutzername im Saisonmanager',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'user_names', description: 'Alle Benutzernamen der Adresse, mit Komma getrennt' },
        { key: 'count', description: 'Anzahl der gefundenen Benutzerkonten' },
        { key: 'link', description: 'Link zur Anmeldeseite' }
      ]
    },
    'UserMailer#confirm_email_change' => {
      mailer_class: 'UserMailer',
      action_name: 'confirm_email_change',
      description: 'Bestätigungslink bei einer E-Mail-Änderung (geht an die neue Adresse; Link 24h gültig, erst die Bestätigung übernimmt die Adresse).',
      default_subject: 'Bestätige deine neue E-Mail-Adresse im Saisonmanager',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'username', description: 'Benutzername des Kontos' },
        { key: 'link', description: 'Link zur Bestätigung der neuen E-Mail-Adresse' },
        { key: 'new_email', description: 'Die neue (noch unbestätigte) E-Mail-Adresse' }
      ]
    },
    'RefereeFeedbackMailer#form_available' => {
      mailer_class: 'RefereeFeedbackMailer',
      action_name: 'form_available',
      description: 'Info an Teammanager, dass das Schiri-Feedback-Formular für ein Spiel ausfüllbar ist (Fenster öffnet mit dem Abschluss des Spielberichts, frühestens 12 Stunden nach dem Spiel; die Mail bittet um Abgabe innerhalb der folgenden 24 Stunden).',
      default_subject: 'Schiri-Feedback möglich – {{team_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'team_name', description: 'Name der eigenen Mannschaft' },
        { key: 'opponent_name', description: 'Name der gegnerischen Mannschaft' },
        { key: 'league_name', description: 'Name der Liga' },
        { key: 'link', description: 'Link zur Feedback-Seite' }
      ]
    },
    'RefereeFeedbackMailer#invitation' => {
      mailer_class: 'RefereeFeedbackMailer',
      action_name: 'invitation',
      description: 'Einladung an eine Person ohne Benutzerkonto (Kapitän*in des Spiels oder der von der Mannschaft hinterlegte Feedback-Kontakt), das Schiri-Feedback über einen Einmal-Link abzugeben. Der Link gilt nur für dieses Spiel und diese Mannschaft.',
      default_subject: 'Schiri-Feedback abgeben – {{team_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'team_name', description: 'Name der eigenen Mannschaft' },
        { key: 'opponent_name', description: 'Name der gegnerischen Mannschaft' },
        { key: 'league_name', description: 'Name der Liga' },
        { key: 'link', description: 'Einmal-Link zur Feedback-Abgabe' }
      ]
    },
    'UserMailer#username_changed' => {
      mailer_class: 'UserMailer',
      action_name: 'username_changed',
      description: 'Hinweis an eine Person, dass sich der Benutzername ihres Kontos geändert hat. Text auf ' \
                   'ENGLISCH, weil die Vorlage für die Gastschiedsrichter gedacht ist (Aushilfen aus dem ' \
                   'Ausland). Enthält keinen Passwort-Link, das Passwort bleibt unverändert.',
      default_subject: 'Your username in Saisonmanager has changed',
      default_from: nil,
      default_reply_to: 'rsk@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'username', description: 'Neuer Benutzername (z. B. sr-nowak)' },
        { key: 'previous_username', description: 'Bisheriger Benutzername (z. B. sr-8725)' },
        { key: 'link', description: 'Link zur Anmeldung' }
      ]
    },
    'UserMailer#referee_account_created' => {
      mailer_class: 'UserMailer',
      action_name: 'referee_account_created',
      description: 'Begrüßung beim Anlegen eines Schiedsrichter-Benutzerkontos (Benutzername + Link zum Passwort-Setzen).',
      default_subject: 'Dein Schiedsrichteraccount im Saisonmanager',
      default_from: nil,
      default_reply_to: 'rsk@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'username', description: 'Benutzername des Kontos (z. B. sr-3204)' },
        { key: 'link', description: 'Link zum (erstmaligen) Setzen des Passworts' }
      ]
    },
    'UserMailer#course_lead_invited' => {
      mailer_class: 'UserMailer',
      action_name: 'course_lead_invited',
      description: 'Einladung einer neuen Kursleitung für einen Schiedsrichterkurs (Benutzername + Link zum Passwort-Setzen).',
      default_subject: 'Kursleitung im Saisonmanager: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'username', description: 'Benutzername des Kontos' },
        { key: 'link', description: 'Link zum (erstmaligen) Setzen des Passworts' },
        { key: 'course_title', description: 'Titel des Kurses' }
      ]
    },
    'RefereeCourseMailer#registered' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'registered',
      description: 'Bestätigung einer Kursanmeldung oder Platz auf der Warteliste.',
      default_subject: 'Anmeldung bestätigt: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname der angemeldeten Person' },
        { key: 'name', description: 'Vor- und Nachname der angemeldeten Person' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'dates', description: 'Termine mit Ort bzw. Online-Link, je Zeile einer' },
        { key: 'cancellation_deadline', description: 'Abmeldefrist (leer, wenn keine gesetzt ist)' },
        { key: 'cancel_link', description: 'Abmeldelink (nur bei Anmeldung ohne Konto, sonst leer)' }
      ]
    },
    'RefereeCourseMailer#promoted' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'promoted',
      description: 'Nachgerückt: Ein Platz ist frei geworden, die Anmeldung von der Warteliste gilt jetzt.',
      default_subject: 'Platz frei geworden: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname der angemeldeten Person' },
        { key: 'name', description: 'Vor- und Nachname der angemeldeten Person' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'dates', description: 'Termine mit Ort bzw. Online-Link, je Zeile einer' },
        { key: 'cancellation_deadline', description: 'Abmeldefrist (leer, wenn keine gesetzt ist)' },
        { key: 'cancel_link', description: 'Abmeldelink (nur bei Anmeldung ohne Konto, sonst leer)' }
      ]
    },
    'RefereeCourseMailer#cancelled' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'cancelled',
      description: 'Bestätigung einer Abmeldung vom Kurs.',
      default_subject: 'Abmeldung bestätigt: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname der angemeldeten Person' },
        { key: 'name', description: 'Vor- und Nachname der angemeldeten Person' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'dates', description: 'Termine mit Ort bzw. Online-Link, je Zeile einer' },
        { key: 'cancellation_deadline', description: 'Abmeldefrist (leer, wenn keine gesetzt ist)' },
        { key: 'cancel_link', description: 'Abmeldelink (nur bei Anmeldung ohne Konto, sonst leer)' }
      ]
    },
    'RefereeCourseMailer#course_cancelled' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'course_cancelled',
      description: 'Der Kurs wurde abgesagt (an alle aktiven Anmeldungen).',
      default_subject: 'Kurs abgesagt: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname der angemeldeten Person' },
        { key: 'name', description: 'Vor- und Nachname der angemeldeten Person' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'dates', description: 'Termine mit Ort bzw. Online-Link, je Zeile einer' },
        { key: 'cancellation_deadline', description: 'Abmeldefrist (leer, wenn keine gesetzt ist)' },
        { key: 'cancel_link', description: 'Abmeldelink (nur bei Anmeldung ohne Konto, sonst leer)' }
      ]
    },
    'RefereeCourseMailer#awaiting_club' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'awaiting_club',
      description: 'An die angemeldete Person: Anmeldung eingegangen, der zahlende Verein muss noch bestätigen.',
      default_subject: 'Anmeldung eingegangen: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname der angemeldeten Person' },
        { key: 'name', description: 'Vor- und Nachname der angemeldeten Person' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'club', description: 'Name des zahlenden Vereins' },
        { key: 'dates', description: 'Termine mit Ort bzw. Online-Link, je Zeile einer' },
        { key: 'cancel_link', description: 'Abmeldelink (nur bei Anmeldung ohne Konto, sonst leer)' }
      ]
    },
    'RefereeCourseMailer#club_confirmation_request' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'club_confirmation_request',
      description: 'An den zahlenden Verein: Selbstanmeldung zu einem Schiedsrichterkurs bestätigen (Verbandseinstellung).',
      default_subject: 'Kursanmeldung bestätigen: {{name}}, {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'name', description: 'Vor- und Nachname der angemeldeten Person' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'dates', description: 'Termine' },
        { key: 'club', description: 'Name des Vereins' },
        { key: 'fee', description: 'Kursgebühr für den Verein' },
        { key: 'link', description: 'Link zur Vereinsansicht der Kurse' }
      ]
    },
    'RefereeCourseMailer#club_declined' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'club_declined',
      description: 'An die angemeldete Person: Der Verein übernimmt die Kursgebühr nicht.',
      default_subject: 'Anmeldung nicht bestätigt: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname der angemeldeten Person' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'club', description: 'Name des Vereins' },
        { key: 'reason', description: 'Begründung des Vereins' }
      ]
    },
    'RefereeCourseMailer#confirm_email' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'confirm_email',
      description: 'Öffentliche Kursanmeldung: Bitte um Bestätigung der E-Mail-Adresse (Double-Opt-in).',
      default_subject: 'Bitte Anmeldung bestätigen: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname der angemeldeten Person' },
        { key: 'name', description: 'Vor- und Nachname der angemeldeten Person' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'dates', description: 'Termine (ohne Online-Link)' },
        { key: 'link', description: 'Link zur Bestätigung' }
      ]
    },
    'RefereeCourseMailer#referee_claim' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'referee_claim',
      description: 'An die hinterlegte Adresse eines Schiris: Öffentliche Kursanmeldung auf seine Lizenznummer mit ' \
                   'einer anderen Adresse, Link zum Zuordnen zum eigenen Profil. Enthält bewusst keine Angaben ' \
                   'aus dem Anmeldeformular.',
      default_subject: 'Kursanmeldung auf deine Lizenznummer: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname des Schiris laut Profil' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'dates', description: 'Termine (ohne Online-Link)' },
        { key: 'lizenznummer', description: 'Lizenznummer des Schiris' },
        { key: 'submitted_at', description: 'Zeitpunkt der Anmeldung' },
        { key: 'link', description: 'Link zum Zuordnen der Anmeldung' }
      ]
    },
    'RefereeCourseMailer#guardian_consent' => {
      mailer_class: 'RefereeCourseMailer',
      action_name: 'guardian_consent',
      description: 'Bitte um Einwilligung der Erziehungsberechtigten bei Anmeldungen unter 16 Jahren.',
      default_subject: 'Einwilligung zur Anmeldung: {{course_title}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname der angemeldeten Person' },
        { key: 'name', description: 'Vor- und Nachname der angemeldeten Person' },
        { key: 'course_title', description: 'Titel des Kurses' },
        { key: 'dates', description: 'Termine mit Ort bzw. Online-Link, je Zeile einer' },
        { key: 'cancellation_deadline', description: 'Abmeldefrist (leer, wenn keine gesetzt ist)' },
        { key: 'cancel_link', description: 'Abmeldelink (nur bei Anmeldung ohne Konto, sonst leer)' },
        { key: 'guardian_name', description: 'Name der Erziehungsberechtigten' },
        { key: 'link', description: 'Link zur Einwilligung' }
      ]
    },
    'ClubMailer#game_day_scan_reminder' => {
      mailer_class: 'ClubMailer',
      action_name: 'game_day_scan_reminder',
      description: 'Erinnerung an den Verein, Spielbericht-Scans eines Spieltags einzureichen. ' \
                   'Antworten gehen an die SBK des Spielbetriebs der Liga.',
      default_subject: 'Spielbericht-Scans einreichen – Spieltag {{game_day_date}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'game_day_date', description: 'Datum des Spieltags (lang formatiert)' }
      ]
    },
    'RefereeMailer#license_notification' => {
      mailer_class: 'RefereeMailer',
      action_name: 'license_notification',
      description: 'Benachrichtigung an Schiri über eine aktualisierte Lizenz. Trug der Schiri vorher keine ' \
                   'Lizenzstufe (meist eine Neuanlage aus dem Kursimport), meldet die Mail eine erteilte statt ' \
                   'einer aktualisierten Lizenz – im gepflegten Betreff ist diese Unterscheidung nicht abbildbar.',
      default_subject: 'Schiedsrichterlizenz aktualisiert – {{referee_name}}',
      default_from: nil,
      default_reply_to: 'rsk@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'referee_name', description: 'Vor- und Nachname des Schiris' }
      ]
    },
    'RefereeMailer#number_change' => {
      mailer_class: 'RefereeMailer',
      action_name: 'number_change',
      description: 'Benachrichtigung an Schiri, dessen Nummer sich nach dem Zusammenführen zweier Profile ändert: ' \
                   'Die Person behält die kleinere Nummer. Mit Konto nennt die Mail auch den neuen Login. ' \
                   'Ein gepflegter Text sieht nicht, ob das Konto neu ist (Hinweis auf „Passwort vergessen“).',
      default_subject: 'Deine Schiedsrichternummer hat sich geändert – {{referee_name}}',
      default_from: nil,
      default_reply_to: 'rsk@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'referee_name', description: 'Vor- und Nachname des Schiris' },
        { key: 'previous_number', description: 'Bisherige Schiedsrichternummer' },
        { key: 'new_number', description: 'Neue Schiedsrichternummer' },
        { key: 'user_name', description: 'Login des Schiri-Kontos (leer, wenn es keines gibt)' }
      ]
    },
    'RefereeMailer#qualification_notification' => {
      mailer_class: 'RefereeMailer',
      action_name: 'qualification_notification',
      description: 'Benachrichtigung an Schiri über eine ergänzte oder geänderte Zusatzqualifikation. ' \
                   'Ein Wegfall wird nicht gemeldet.',
      default_subject: 'Zusatzqualifikation aktualisiert – {{referee_name}}',
      default_from: nil,
      default_reply_to: 'rsk@floorball.de',
      placeholders: [
        { key: 'referee_name', description: 'Vor- und Nachname des Schiris' },
        { key: 'first_name', description: 'Vorname des Schiris' },
        { key: 'qualification_names', description: 'Namen der betroffenen Qualifikationen, mit Komma getrennt' },
        { key: 'qualification_list',
          description: 'Wie qualification_names, zusätzlich je Qualifikation das Ablaufdatum ' \
                       'in Klammern („B-Coach (gültig bis 30.06.2027)")' }
      ]
    },
    'RefereeMailer#change_requested' => {
      mailer_class: 'RefereeMailer',
      action_name: 'change_requested',
      description: 'Antrag eines Schiris auf Korrektur seiner Stammdaten (Vorname, Nachname, ' \
                   'Geburtsdatum oder Verein). Geht an das RSK-Postfach des Landesverbands, in dem ' \
                   'der Verein des Schiris liegt.',
      default_subject: 'Antrag Stammdatenkorrektur – {{referee_name}}',
      default_from: nil,
      # Reply-To wird zur Laufzeit gesetzt (Schiri bzw. RSK-E-Mail des Verbands).
      default_reply_to: nil,
      placeholders: [
        { key: 'referee_name', description: 'Vor- und Nachname des Schiris' },
        { key: 'field', description: 'Betroffenes Feld (Vorname, Nachname, Geburtsdatum, Verein)' },
        { key: 'current_value', description: 'Wert, der bisher im Profil steht' },
        { key: 'requested_value', description: 'Beantragter neuer Wert' }
      ]
    },
    'RefereeMailer#change_decision' => {
      mailer_class: 'RefereeMailer',
      action_name: 'change_decision',
      description: 'Entscheidung der RSK über einen Antrag auf Stammdatenkorrektur.',
      default_subject: 'Stammdatenkorrektur {{decision}} – {{field}}',
      default_from: nil,
      # Reply-To wird zur Laufzeit gesetzt (RSK-E-Mail des Verbands).
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'referee_name', description: 'Vor- und Nachname des Schiris' },
        { key: 'field', description: 'Betroffenes Feld (Vorname, Nachname, Geburtsdatum, Verein)' },
        { key: 'requested_value', description: 'Beantragter neuer Wert' },
        { key: 'decision', description: 'genehmigt oder abgelehnt' }
      ]
    },
    'RefereeMailer#club_exclusion_requested' => {
      mailer_class: 'RefereeMailer',
      action_name: 'club_exclusion_requested',
      description: 'Antrag eines Schiris auf Aufnahme oder Streichung eines Vereins in seiner ' \
                   'Ausschlussliste. Geht immer an das RSK-Postfach von Floorball Deutschland, ' \
                   'weil dort über die Anträge entschieden wird.',
      default_subject: 'Antrag Vereins-Ausschluss – {{referee_name}}',
      default_from: nil,
      # Reply-To wird zur Laufzeit gesetzt (Schiri bzw. RSK-Postfach).
      default_reply_to: nil,
      placeholders: [
        { key: 'referee_name', description: 'Vor- und Nachname des Schiris' },
        { key: 'club_name', description: 'Name des beantragten Vereins' },
        { key: 'kind', description: 'Art des Antrags (Aufnahme oder Streichung)' }
      ]
    },
    'RefereeMailer#club_exclusion_decision' => {
      mailer_class: 'RefereeMailer',
      action_name: 'club_exclusion_decision',
      description: 'Entscheidung der RSK über einen Antrag zur Vereins-Ausschlussliste.',
      default_subject: 'Vereins-Ausschluss {{decision}} – {{club_name}}',
      default_from: nil,
      # Reply-To wird zur Laufzeit gesetzt (RSK-Postfach).
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'referee_name', description: 'Vor- und Nachname des Schiris' },
        { key: 'club_name', description: 'Name des betroffenen Vereins' },
        { key: 'decision', description: 'genehmigt oder abgelehnt' }
      ]
    },
    'RefereeMailer#tentative_assignment_notification' => {
      mailer_class: 'RefereeMailer',
      action_name: 'tentative_assignment_notification',
      description: 'Vorläufige Ansetzung eines Schiris für einen Termin.',
      default_subject: 'Vorläufige Ansetzung – {{date}}',
      default_from: nil,
      default_reply_to: 'sr-ansetzungen@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'date', description: 'Datum der Ansetzung (lang formatiert)' }
      ]
    },
    'RefereeMailer#published_assignment_notification' => {
      mailer_class: 'RefereeMailer',
      action_name: 'published_assignment_notification',
      description: 'Veröffentlichte Ansetzung eines Schiris für ein konkretes Spiel. Enthält den Termin als Kalenderdatei (.ics) im Anhang. Die Lizenzlisten der beiden Mannschaften reisen NICHT mit, sondern kommen wenige Tage vor dem Spiel in einer eigenen Mail (RefereeMailer#license_lists_notification). Ausnahme: Bei einer kurzfristigen Ansetzung (Spiel innerhalb der nächsten sieben Tage) liegen sie direkt hier bei.',
      default_subject: 'Ansetzung – {{game_date}} {{home_team}} vs. {{guest_team}}',
      default_from: nil,
      default_reply_to: 'sr-ansetzungen@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'game_date', description: 'Datum des Spieltags' },
        { key: 'game_time', description: 'Anpfiff (Startzeit des Spiels)' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' },
        { key: 'coach_name', description: 'Name des*der Schiedsrichtercoach*in (leer, falls niemand angesetzt)' },
        { key: 'referee_notes', description: 'Zusätzliche Spielinformationen des Ansetzers (leer, falls keine hinterlegt)' }
      ]
    },
    'RefereeMailer#observation_due' => {
      mailer_class: 'RefereeMailer',
      action_name: 'observation_due',
      description: 'Erinnerung an den*die angesetzte*n Schiedsrichtercoach*in, dass der Beobachtungsbogen bereitsteht. Geht mit dem Anpfiff raus, damit der Bogen schon während des Spiels aufgeschlagen werden kann. Nur an angesetzte Coaches und nur, solange der Bogen nicht abgegeben ist.',
      default_subject: 'Beobachtungsbogen – {{game_date}} {{home_team}} vs. {{guest_team}}',
      default_from: nil,
      default_reply_to: 'sr-ansetzungen@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des*der Schiedsrichtercoach*in (für die Anrede)' },
        { key: 'game_date', description: 'Datum des Spieltags' },
        { key: 'game_time', description: 'Anpfiff (Startzeit des Spiels)' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' },
        { key: 'observation_url', description: 'Direktlink auf den Beobachtungsbogen dieses Spiels' }
      ]
    },
    'RefereeMailer#observation_available' => {
      mailer_class: 'RefereeMailer',
      action_name: 'observation_available',
      description: 'Hinweis an die*den beobachtete*n Schiedsrichter*in, dass eine neue Beobachtung aus dem Coaching vorliegt. Nennt bewusst weder Bewertung noch Text – gelesen wird die Rückmeldung im Portal, wo die Skala danebensteht.',
      default_subject: 'Neue Beobachtung – {{game_date}} {{home_team}} vs. {{guest_team}}',
      default_from: nil,
      default_reply_to: 'rsk@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname der beobachteten Person (für die Anrede)' },
        { key: 'coach_name', description: 'Name des*der Schiedsrichtercoach*in' },
        { key: 'game_date', description: 'Datum des Spieltags' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' },
        { key: 'observation_url', description: 'Link auf die eigenen Beobachtungen im Saisonmanager' }
      ]
    },
    'RefereeMailer#published_coach_notification' => {
      mailer_class: 'RefereeMailer',
      action_name: 'published_coach_notification',
      description: 'Veröffentlichte Ansetzung an den*die Schiedsrichtercoach*in, mit Spieltag-Details und dem Termin als Kalenderdatei (.ics) im Anhang. Die Lizenzlisten kommen wenige Tage vor dem Spiel in einer eigenen Mail (RefereeMailer#license_lists_notification) und liegen hier nur bei einer kurzfristigen Ansetzung bei.',
      default_subject: 'Schiedsrichtercoach-Ansetzung – {{game_date}} {{home_team}} vs. {{guest_team}}',
      default_from: nil,
      default_reply_to: 'sr-ansetzungen@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des*der Schiedsrichtercoach*in (für die Anrede)' },
        { key: 'game_date', description: 'Datum des Spieltags' },
        { key: 'game_time', description: 'Anpfiff (Startzeit des Spiels)' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' },
        { key: 'officials', description: 'Namen der angesetzten Schiedsrichter*innen' },
        { key: 'referee_notes', description: 'Zusätzliche Spielinformationen des Ansetzers (leer, falls keine hinterlegt)' }
      ]
    },
    'RefereeMailer#license_lists_notification' => {
      mailer_class: 'RefereeMailer',
      action_name: 'license_lists_notification',
      description: 'Lizenzlisten der beteiligten Mannschaften zu den anstehenden Ansetzungen, gebündelt in einer Mail ' \
                   'je Schiedsrichter*in bzw. Coach. Läuft wöchentlich in der Nacht Donnerstag → Freitag und deckt die ' \
                   'kommenden sieben Tage ab; jeder Link gilt bis zum Tag nach dem jeweiligen Spiel. Achtung: Ein hier ' \
                   'gepflegter Body ersetzt die eingebaute Tabelle und damit die anklickbaren Links, {{game_list}} ' \
                   'liefert die Spiele dann nur als Text (Platzhalterwerte werden im gepflegten Body escaped). Für eine ' \
                   'reine Wortlaut-Änderung besser nur den Betreff pflegen.',
      default_subject: 'Lizenzlisten für deine Ansetzungen ({{date_range}})',
      default_from: nil,
      default_reply_to: 'sr-ansetzungen@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'date_range', description: 'Zeitraum der enthaltenen Spiele, z. B. „27.02.–01.03.2026"' },
        { key: 'game_count', description: 'Anzahl der enthaltenen Spiele' },
        { key: 'game_list', description: 'Die Spiele als Text, eine Zeile je Spiel (Datum, Anpfiff, Begegnung, Link)' }
      ]
    },
    'RefereeMailer#updated_assignment_notification' => {
      mailer_class: 'RefereeMailer',
      action_name: 'updated_assignment_notification',
      description: 'Änderung der Besetzung einer bereits veröffentlichten Ansetzung – an alte und neue Schiris/Coach.',
      default_subject: 'Ansetzung geändert – {{game_date}} {{home_team}} vs. {{guest_team}}',
      default_from: nil,
      default_reply_to: 'sr-ansetzungen@floorball.de',
      placeholders: [
        { key: 'first_name', description: 'Vorname des Empfängers (für die Anrede)' },
        { key: 'game_date', description: 'Datum des Spieltags' },
        { key: 'game_time', description: 'Anpfiff (Startzeit des Spiels)' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' },
        { key: 'officials', description: 'Namen der aktuell angesetzten Schiedsrichter*innen' },
        { key: 'coach_name', description: 'Name des*der Schiedsrichtercoach*in (leer, falls niemand angesetzt)' },
        { key: 'referee_notes', description: 'Zusätzliche Spielinformationen des Ansetzers (leer, falls keine hinterlegt)' }
      ]
    },
    'RefereeMailer#incident_report_reminder' => {
      mailer_class: 'RefereeMailer',
      action_name: 'incident_report_reminder',
      description: 'Erinnerung an die Schiris, das Berichtsformular fristgerecht einzureichen.',
      default_subject: 'Spielnummer {{game_number}} | 24h Zeit für Berichtsformular',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'first_name', description: 'Vornamen beider Schiris für die Anrede, verbunden mit „und“ (die Mail geht an beide)' },
        { key: 'game_number', description: 'Spielnummer' },
        # Ohne diese beiden Platzhalter könnte eine gepflegte Vorlage weder den
        # Link noch die Frist enthalten: ein nicht leerer Body ersetzt das
        # ERB-View vollständig (siehe TemplatedMailer), und nur dort stehen
        # @upload_url und @deadline.
        { key: 'upload_url', description: 'Adresse der Spielseite mit dem Upload des Berichtsformulars' },
        { key: 'deadline', description: 'Frist für die Abgabe (Datum und Uhrzeit)' },
        { key: 'report_reasons', description: 'Anlass des Berichts, z. B. „eine Matchstrafe und eine technische Matchstrafe“' },
        { key: 'report_recipient', description: 'Wohin der Bericht nach dem Upload geht, z. B. „die zuständige VSK“' }
      ]
    },
    'RefereeMailer#referee_report_to_vsk' => {
      mailer_class: 'RefereeMailer',
      action_name: 'referee_report_to_vsk',
      description: 'Weiterleitung des eingereichten Berichtsformulars an die VSK bei einer Matchstrafe (mit PDF-Anhang).',
      default_subject: 'Berichtsformular eingereicht – Spielnummer {{game_number}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'game_number', description: 'Spielnummer' },
        { key: 'opened_by_name', description: 'Vor- und Nachname der Person, die den Verfahrensvorschlag ' \
                                              'angenommen hat (leer beim automatischen Versand)' }
      ]
    },
    'RefereeMailer#referee_report_to_sbk' => {
      mailer_class: 'RefereeMailer',
      action_name: 'referee_report_to_sbk',
      description: 'Weiterleitung des eingereichten Berichtsformulars an die SBK: zur Kenntnis bei technischer ' \
                   'Matchstrafe oder besonderem Ereignis, im manuellen Modus auch bei einer Matchstrafe mit ' \
                   'der Aufforderung, das VSK-Verfahren einzuleiten (mit PDF-Anhang).',
      default_subject: 'Berichtsformular eingereicht – Spielnummer {{game_number}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'game_number', description: 'Spielnummer' },
        { key: 'report_reasons', description: 'Anlass des Berichts, z. B. „eine technische Matchstrafe“' },
        { key: 'proceedings_url', description: 'Link auf die Verfahrensvorschläge (nur bei Matchstrafe im ' \
                                               'manuellen Modus mit offenem Vorschlag, sonst leer)' }
      ]
    },
    'TransferRequestMailer#new_request_to_former_club' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'new_request_to_former_club',
      description: 'Neue Transfer-/Freigabe-Anfrage an den abgebenden Verein.',
      default_subject: 'Neue {{request_noun}}: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'request_noun', description: 'Bezeichnung der Anfrage (Transferanfrage/Spielerfreigabe-Anfrage)' },
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' }
      ]
    },
    'TransferRequestMailer#player_confirmation_request' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'player_confirmation_request',
      description: 'Anfrage an den Spieler, dem Transfer/der Freigabe zuzustimmen.',
      default_subject: '{{request_noun}}: Deine Zustimmung wird benoetigt - {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'request_noun', description: 'Bezeichnung der Anfrage (Transferanfrage/Spielerfreigabe-Anfrage)' },
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' },
        { key: 'approve_url', description: 'Link zur Bestaetigungsseite, Auswahl Zustimmen (die Person entscheidet dort per Klick)' },
        { key: 'reject_url', description: 'Link zur Bestaetigungsseite, Auswahl Ablehnen (die Person entscheidet dort per Klick)' }
      ]
    },
    'TransferRequestMailer#pending_lv_notification' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'pending_lv_notification',
      description: 'Benachrichtigung an den Landesverband, dass ein Antrag zur Genehmigung vorliegt.',
      default_subject: '{{request_noun}} zur Genehmigung: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'request_noun', description: 'Bezeichnung des Antrags (Transferantrag/Spielerfreigabe-Antrag)' },
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' }
      ]
    },
    'TransferRequestMailer#clubs_informed_lv_pending' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'clubs_informed_lv_pending',
      description: 'Information an die Vereine und den Spieler, dass der Antrag beim Landesverband liegt. Geht in zwei getrennten Sendungen raus (Vereine/Verband und Spieler); die Sendung an den Spieler traegt zusaetzlich die Datenschutzinformation nach Art. 13 DSGVO.',
      default_subject: '{{request_noun}} liegt beim Landesverband: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'request_noun', description: 'Bezeichnung des Antrags (Transferantrag/Spielerfreigabe-Antrag)' },
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' }
      ]
    },
    'TransferRequestMailer#secondary_club_notification' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'secondary_club_notification',
      description: 'Information an einen Zweitverein, dass Zusatzlizenz/Freigabe durch einen Transfer entzogen wurde.',
      default_subject: 'Zusatzlizenz/Freigabe entzogen durch Transfer: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' }
      ]
    },
    'TransferRequestMailer#transfer_scheduled' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'transfer_scheduled',
      description: 'Information an Vereine, Spieler und abgebenden LV, dass der Transfer genehmigt ist und ' \
                   'zum Wunschdatum vollzogen wird.',
      default_subject: 'Transfer genehmigt, Vollzug am {{effective_date}}: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' },
        { key: 'effective_date', description: 'Wunschdatum des Transfers (TT.MM.JJJJ)' }
      ]
    },
    'TransferRequestMailer#transfer_completed' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'transfer_completed',
      description: 'Bestätigung an Vereine, Spieler und abgebenden LV, dass der Transfer/die Freigabe vollzogen wurde. Geht in zwei getrennten Sendungen raus (Vereine/Verband und Spieler); die Sendung an den Spieler traegt zusaetzlich die Datenschutzinformation nach Art. 13 DSGVO.',
      default_subject: '{{completion_noun}}: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'completion_noun', description: 'Abschluss-Bezeichnung (Transfer vollzogen/Spielerfreigabe erteilt)' },
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' }
      ]
    },
    'TransferRequestMailer#release_revoked' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'release_revoked',
      description: 'Information an den freigegebenen Verein, seinen Landesverband, den Heimverein und ' \
                   'den Spieler, dass eine erteilte Spielerfreigabe zurückgezogen wurde.' \
                   ' Geht in zwei getrennten Sendungen raus (Vereine/Verband und Spieler); '\
                   'die Sendung an den Spieler traegt zusaetzlich die Datenschutzinformation nach Art. 13 DSGVO.',
      default_subject: 'Spielerfreigabe zurueckgezogen: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' },
        { key: 'revocation_reason', description: 'Begründung des Widerrufs' }
      ]
    },
    'TransferRequestMailer#rejected_notification' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'rejected_notification',
      description: 'Benachrichtigung an den anfragenden Verein, dass der Antrag abgelehnt wurde.',
      default_subject: '{{request_noun}} abgelehnt: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'request_noun', description: 'Bezeichnung des Antrags (Transferantrag/Spielerfreigabe-Antrag)' },
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' }
      ]
    },
    'TransferRequestMailer#club_deactivated_notification' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'club_deactivated_notification',
      description: 'Benachrichtigung an den Spieler und den abgebenden Verein, dass der Antrag beendet ist, ' \
                   'weil der aufnehmende Verein deaktiviert wurde.' \
                   ' Geht in zwei getrennten Sendungen raus (Vereine/Verband und Spieler); die Sendung an den Spieler traegt zusaetzlich die Datenschutzinformation nach Art. 13 DSGVO.',
      default_subject: '{{request_noun}} beendet, Verein deaktiviert: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'request_noun', description: 'Bezeichnung des Antrags (Transferantrag/Spielerfreigabe-Antrag)' },
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' },
        { key: 'club_name', description: 'Name des deaktivierten aufnehmenden Vereins' }
      ]
    },
    'TransferRequestMailer#release_annulled_by_transfer' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'release_annulled_by_transfer',
      description: 'Benachrichtigung an den freigebenden Zielverein und den Spieler, dass ein laufender ' \
                   'Freigabeantrag beendet ist, weil der Spieler in einen anderen Verein transferiert wurde.' \
                   ' Geht in zwei getrennten Sendungen raus (Vereine/Verband und Spieler); die Sendung an den Spieler traegt zusaetzlich die Datenschutzinformation nach Art. 13 DSGVO.',
      default_subject: 'Spielerfreigabe-Antrag beendet, {{player_noun}} transferiert: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' },
        { key: 'club_name', description: 'Name des Vereins, der die Freigabe beantragt hatte' },
        { key: 'new_club_name', description: 'Name des neuen Heimatvereins aus dem vollzogenen Transfer' }
      ]
    },
    'TransferRequestMailer#player_rejected_clubs_notification' => {
      mailer_class: 'TransferRequestMailer',
      action_name: 'player_rejected_clubs_notification',
      description: 'Benachrichtigung an die Vereine, dass der Spieler den Antrag abgelehnt hat.',
      default_subject: '{{request_noun}} abgelehnt durch {{player_noun}}: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'request_noun', description: 'Bezeichnung des Antrags (Transferantrag/Spielerfreigabe-Antrag)' },
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' }
      ]
    },
    'GameMailer#checklist_confirmation' => {
      mailer_class: 'GameMailer',
      action_name: 'checklist_confirmation',
      description: 'Bestätigung an den Ausrichterverein über den eingereichten Spielbericht (mit Veto-Link).',
      default_subject: 'Spielbericht Nr. {{game_number}} eingereicht – {{home_team}} vs. {{guest_team}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'game_number', description: 'Spielnummer' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' }
      ]
    },
    'GameMailer#checklist_referee_portal_notice' => {
      mailer_class: 'GameMailer',
      action_name: 'checklist_referee_portal_notice',
      description: 'Hinweis an die Schiris, den Spieltag im Portal zu bestätigen.',
      default_subject: 'Spieltag bestätigen – {{home_team}} vs. {{guest_team}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' }
      ]
    },
    'GameMailer#checklist_guest_team_notice' => {
      mailer_class: 'GameMailer',
      action_name: 'checklist_guest_team_notice',
      description: 'Hinweis an die Gastmannschaften mit den Antworten des Ausrichters und der Frist, ' \
                   'den Spieltag im Portal zu bestätigen oder ihm zu widersprechen.',
      default_subject: 'Spieltagsbericht prüfen: {{home_team}} gegen {{guest_team}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'game_number', description: 'Spielnummer' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' },
        { key: 'team_name', description: 'Name der angeschriebenen Gastmannschaft' },
        { key: 'deadline', description: 'Ende der Bestätigungsfrist in deutscher Zeit' }
      ]
    },
    'GameMailer#checklist_veto_notification' => {
      mailer_class: 'GameMailer',
      action_name: 'checklist_veto_notification',
      description: 'Benachrichtigung über einen eingereichten Einspruch zum Spielbericht.',
      default_subject: 'Einspruch eingereicht – Spielbericht Nr. {{game_number}} – {{home_team}} vs. {{guest_team}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'game_number', description: 'Spielnummer' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' }
      ]
    },
    'GameMailer#protest_upload_invitation' => {
      mailer_class: 'GameMailer',
      action_name: 'protest_upload_invitation',
      description: 'Link an eine Protestpartei, über den sie das ausgefüllte Protestformular hochlädt ' \
                   '(beim Abschluss des Spielberichts für jede gewählte Partei außer „Andere", ' \
                   'danach bei einer ergänzten Partei oder wenn die SBK den Link erneut sendet).',
      default_subject: 'Protest zu Spiel {{game_number}}: Protestformular hochladen',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'game_number', description: 'Spielnummer' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' },
        { key: 'party', description: 'Angeschriebene Protestpartei, z. B. „Gastteam (TV Musterstadt)“' },
        # Ohne den Platzhalter könnte eine gepflegte Vorlage den Link nicht
        # enthalten: ein nicht leerer Body ersetzt das ERB-View vollständig.
        { key: 'upload_url', description: 'Persönlicher Upload-Link der Partei (gilt, bis ein Formular hochgeladen oder ein neuer Link verschickt ist)' }
      ]
    },
    'GameMailer#protest_submitted_to_sbk' => {
      mailer_class: 'GameMailer',
      action_name: 'protest_submitted_to_sbk',
      description: 'Information an die SBK über ein hochgeladenes Protestformular, die Datei hängt an.',
      default_subject: 'Protestformular eingegangen – Spiel {{game_number}}: {{home_team}} vs. {{guest_team}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'game_number', description: 'Spielnummer' },
        { key: 'home_team', description: 'Name der Heimmannschaft' },
        { key: 'guest_team', description: 'Name der Gastmannschaft' },
        { key: 'party', description: 'Protestpartei, die das Formular hochgeladen hat' }
      ]
    },
    'GameDayMailer#referee_checklist_veto' => {
      mailer_class: 'GameDayMailer',
      action_name: 'referee_checklist_veto',
      description: 'Information an die SBK, dass ein Schiri einen Spieltag als nicht ordnungsgemäß gemeldet hat.',
      default_subject: 'Spieltag nicht ordnungsgemäß gemeldet – {{league_name}} am {{game_day_date}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'league_name', description: 'Name der Liga' },
        { key: 'game_day_date', description: 'Datum des Spieltags' },
        { key: 'games', description: 'Betroffene Spiele mit Spielnummer, Anwurf und Mannschaften' },
        { key: 'comment', description: 'Anmerkung zum Einspruch (leer, wenn keine angegeben wurde)' }
      ]
    },
    'GameDayMailer#team_checklist_veto' => {
      mailer_class: 'GameDayMailer',
      action_name: 'team_checklist_veto',
      description: 'Information an die SBK, dass eine Gastmannschaft einen Spieltag als nicht ordnungsgemäß gemeldet hat.',
      default_subject: 'Spieltag nicht ordnungsgemäß gemeldet – {{league_name}} am {{game_day_date}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'league_name', description: 'Name der Liga' },
        { key: 'game_day_date', description: 'Datum des Spieltags' },
        { key: 'games', description: 'Betroffene Spiele mit Spielnummer, Anwurf und Mannschaften' },
        { key: 'comment', description: 'Anmerkung zum Einspruch (leer, wenn keine angegeben wurde)' }
      ]
    },
    'GameDayMailer#published_referees_to_host' => {
      mailer_class: 'GameDayMailer',
      action_name: 'published_referees_to_host',
      description: 'Zusammenfassung an den Ausrichter, sobald alle Spiele eines Spieltags veröffentlichte Schiedsrichter-Ansetzungen haben.',
      default_subject: 'Schiedsrichteransetzungen – {{league_name}} am {{game_day_date}}',
      default_from: nil,
      default_reply_to: 'sr-ansetzungen@floorball.de',
      placeholders: [
        { key: 'league_name', description: 'Name der Liga' },
        { key: 'game_day_date', description: 'Datum des Spieltags' }
      ]
    },
    'GameDayMailer#updated_referees_to_host' => {
      mailer_class: 'GameDayMailer',
      action_name: 'updated_referees_to_host',
      description: 'Hinweis an den Ausrichter, dass sich die Schiedsrichter-/Coach-Besetzung eines bereits veröffentlichten Spiels geändert hat.',
      default_subject: 'Schiedsrichteransetzung geändert – {{league_name}} am {{game_day_date}}',
      default_from: nil,
      default_reply_to: 'sr-ansetzungen@floorball.de',
      placeholders: [
        { key: 'league_name', description: 'Name der Liga' },
        { key: 'game_day_date', description: 'Datum des Spieltags' },
        { key: 'game_time', description: 'Anpfiff (Startzeit des Spiels)' }
      ]
    },
    'GfRoleMailer#role_promoted' => {
      mailer_class: 'GfRoleMailer',
      action_name: 'role_promoted',
      description: 'Erst-/Zweitlizenz (api#891): Die Erstlizenz ist entfallen, die bisherige Zweitlizenz ist ' \
                   'jetzt Erstlizenz. An den Verein der Mannschaft, bei FD-Beteiligung zusätzlich an ' \
                   'lizenzdokumente@. Nur wenn die Mails in den Einstellungen eingeschaltet sind.',
      default_subject: 'Zweitlizenz wird Erstlizenz: {{player_name}} ({{team_name}})',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'team_name', description: 'Mannschaft der umgewandelten Lizenz' }
      ]
    },
    'GfRoleMailer#role_anomaly' => {
      mailer_class: 'GfRoleMailer',
      action_name: 'role_anomaly',
      description: 'Erst-/Zweitlizenz (api#891): Der Abgleich hat einen Widerspruch gefunden, der mit diesem ' \
                   'Speichern entstanden ist. An die SBK des zuständigen Spielbetriebs, bei FD-Beteiligung an ' \
                   'lizenzdokumente@. Nur wenn die Mails in den Einstellungen eingeschaltet sind.',
      default_subject: 'Erst-/Zweitlizenz prüfen: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'anomaly', description: 'Beschreibung des Widerspruchs' }
      ]
    },
    'GfRoleMailer#role_corrected' => {
      mailer_class: 'GfRoleMailer',
      action_name: 'role_corrected',
      description: 'Erst-/Zweitlizenz (#1061): Eine Zuordnung wurde korrigiert oder ein Tausch nachträglich als ' \
                   'Korrektur gekennzeichnet. An lizenzdokumente@, wenn FD beteiligt ist, sonst an die SBK des ' \
                   'zuständigen Spielbetriebs, wenn sie nicht selbst korrigiert hat. Nur wenn die Mails in den ' \
                   'Einstellungen eingeschaltet sind.',
      default_subject: 'Erst-/Zweitlizenz {{action}}: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'action', description: '„korrigiert“ oder „Tausch als Korrektur gekennzeichnet“' }
      ]
    },
    'GfLicenseRequestMailer#person_consent' => {
      mailer_class: 'GfLicenseRequestMailer',
      action_name: 'person_consent',
      description: 'Zweitlizenz-/Tauschantrag (#1063): Link zur Zustimmung an die Person, bei ' \
                   'Minderjährigen an die Sorgeberechtigten (leben sie getrennt, an beide).',
      default_subject: '{{kind}}: Deine Zustimmung wird benötigt – {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'kind', description: '„Zweitlizenz-Antrag“ oder „Tauschantrag Erst-/Zweitlizenz“' },
        { key: 'url', description: 'Link zur Bestätigungsseite (persönlich, gilt bis zur Entscheidung)' }
      ]
    },
    'GfLicenseRequestMailer#form_review' => {
      mailer_class: 'GfLicenseRequestMailer',
      action_name: 'form_review',
      description: 'Zweitlizenz-/Tauschantrag (#1087): Der Verein hat das unterschriebene Formular der Person ' \
                   'hochgeladen. An die SBK, die es bestätigt (Spielbetrieb der neuen Lizenz, beim Tausch der ' \
                   'mit der höheren Ligaklasse).',
      default_subject: '{{kind}}: Formular zur Bestätigung – {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'kind', description: '„Zweitlizenz-Antrag“ oder „Tauschantrag Erst-/Zweitlizenz“' }
      ]
    },
    'GfLicenseRequestMailer#form_rejected' => {
      mailer_class: 'GfLicenseRequestMailer',
      action_name: 'form_rejected',
      description: 'Zweitlizenz-/Tauschantrag (#1087): Die SBK hat das hochgeladene Formular zurückgewiesen. An den ' \
                   'antragstellenden Verein.',
      default_subject: '{{kind}}: Formular zurückgewiesen – {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'kind', description: '„Zweitlizenz-Antrag“ oder „Tauschantrag Erst-/Zweitlizenz“' },
        { key: 'reason', description: 'Grund der Zurückweisung' }
      ]
    },
    'GfLicenseRequestMailer#club_consent' => {
      mailer_class: 'GfLicenseRequestMailer',
      action_name: 'club_consent',
      description: 'Zweitlizenz-/Tauschantrag (#1063): Bitte um Zustimmung an Stammverein bzw. Verein der ' \
                   'anderen Lizenz.',
      default_subject: '{{kind}}: Zustimmung des Vereins benötigt – {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'kind', description: '„Zweitlizenz-Antrag“ oder „Tauschantrag Erst-/Zweitlizenz“' },
        { key: 'club_name', description: 'Name des Vereins, der zustimmen soll' }
      ]
    },
    'GfLicenseRequestMailer#sbk_consent' => {
      mailer_class: 'GfLicenseRequestMailer',
      action_name: 'sbk_consent',
      description: 'Zweitlizenz-/Tauschantrag (#1063): Bitte um Zustimmung an die SBK eines beteiligten ' \
                   'Spielbetriebs, sobald Person und Vereine zugestimmt haben. Über die Lizenz entscheidet ' \
                   'danach die SBK der neuen Lizenz; ein Tausch wird mit der letzten Zustimmung ausgeführt.',
      default_subject: '{{kind}}: Zustimmung der SBK benötigt – {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'kind', description: '„Zweitlizenz-Antrag“ oder „Tauschantrag Erst-/Zweitlizenz“' }
      ]
    },
    'GfLicenseRequestMailer#ready_for_decision' => {
      mailer_class: 'GfLicenseRequestMailer',
      action_name: 'ready_for_decision',
      description: 'Zweitlizenz-Antrag (#1063): An die SBK, die die neue Lizenz erteilt, sobald alle ' \
                   'Zustimmungen vorliegen (einmal je Antrag; entfällt, wenn die Express-Mail schon an ' \
                   'dieselbe Adresse ging).',
      default_subject: '{{kind}} bereit zur Entscheidung: {{player_name}} ({{team_name}})',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'kind', description: '„Zweitlizenz-Antrag“' },
        { key: 'team_name', description: 'Mannschaft der neuen Lizenz' }
      ]
    },
    'GfLicenseRequestMailer#request_closed' => {
      mailer_class: 'GfLicenseRequestMailer',
      action_name: 'request_closed',
      description: 'Zweitlizenz-/Tauschantrag (#1063): An den antragstellenden Verein und die um Zustimmung ' \
                   'gebetenen Vereine, wenn der Antrag endet (abgelehnt, zurückgezogen); bei Erteilung bzw. ' \
                   'Tausch an alle beteiligten Vereine.',
      default_subject: '{{kind}} {{status}}: {{player_name}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der Person' },
        { key: 'kind', description: '„Zweitlizenz-Antrag“ oder „Tauschantrag Erst-/Zweitlizenz“' },
        { key: 'status', description: 'Ergebnis des Antrags' }
      ]
    },
    'PlayerMailer#express_license_requested' => {
      mailer_class: 'PlayerMailer',
      action_name: 'express_license_requested',
      description: 'Benachrichtigung an die SBK über eine beantragte Expresslizenz.',
      default_subject: 'Expresslizenz beantragt: {{player_name}} ({{team_name}})',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'player_noun', description: 'Bezeichnung der Person nach ihrem hinterlegten Geschlecht (Spieler/Spielerin/Spieler*in)' },
        { key: 'player_name', description: 'Vor- und Nachname des Spielers' },
        { key: 'team_name', description: 'Name der Mannschaft' }
      ]
    },
    'PlayerMailer#guardian_privacy_info' => {
      mailer_class: 'PlayerMailer',
      action_name: 'guardian_privacy_info',
      description: 'Information nach Art. 13 DSGVO an die gesetzliche Vertretung einer minderjährigen ' \
                   'Person. Geht heraus, sobald der Verein bei der Lizenzbeantragung eine Adresse der ' \
                   'gesetzlichen Vertretung angibt; das Feld erscheint im Antragsformular nur in Ligen ' \
                   'mit gesetzter Elternzustimmung. Das Informationsblatt zur Datenverarbeitung ' \
                   'stellt der Verein bereit; die Mail verweist dafür auf ihn. ' \
                   'Antworten gehen an die SBK des Spielbetriebs der Liga.',
      default_subject: 'Datenschutzinformation zur Lizenzbeantragung – {{player_name}}',
      default_from: nil,
      # Kein fester Wert: Die Antwortadresse setzt der Mailer zur Laufzeit auf die
      # SBK des Spielbetriebs der Liga.
      default_reply_to: nil,
      placeholders: [
        { key: 'player_name', description: 'Vor- und Nachname der minderjährigen Person' },
        { key: 'club_name', description: 'Name des beantragenden Vereins' },
        { key: 'team_name', description: 'Name der Mannschaft' },
        { key: 'league_name', description: 'Name der Liga' },
        { key: 'season', description: 'Saison der Liga (z. B. 2026/2027)' }
      ]
    },
    'PlayerMailer#license_approved' => {
      mailer_class: 'PlayerMailer',
      action_name: 'license_approved',
      description: 'Benachrichtigung an den Spieler über die erteilte Lizenz.',
      default_subject: 'Lizenz erteilt – {{team_name}} ({{league_name}}) - {{season}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'team_name', description: 'Name der Mannschaft' },
        { key: 'league_name', description: 'Name der Liga (sofern vorhanden)' },
        { key: 'season', description: 'Name der Saison' }
      ]
    },
    'SystemHealthMailer#threshold_warning' => {
      mailer_class: 'SystemHealthMailer',
      action_name: 'threshold_warning',
      description: 'Frühwarnung zum Speicherplatz auf dem Server. Verschickt der tägliche Job ' \
                   'system:disk_check und nur dann, wenn die Belegung eine Schwelle neu ' \
                   'überschritten hat (80 Prozent Warnung, 90 Prozent kritisch). Bleibt die ' \
                   'Belegung auf demselben Stand, folgt keine weitere Mail. Empfänger ist das ' \
                   'Postfach der Administration (Standard it@floorball.de, über die ' \
                   'Umgebungsvariable SYSTEM_HEALTH_NOTIFY_EMAIL überschreibbar).',
      default_subject: 'Saisonmanager: Speicherplatz zu {{used_percent}} Prozent belegt',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'used_percent', description: 'Belegung des Datenträgers in ganzen Prozent' },
        { key: 'free_space', description: 'Noch freier Platz, lesbar formatiert (z. B. „12,4 GB")' },
        { key: 'status', description: 'Erreichte Stufe: warning oder critical' }
      ]
    },
    'SystemHealthMailer#secret_expiry_warning' => {
      mailer_class: 'SystemHealthMailer',
      action_name: 'secret_expiry_warning',
      description: 'Frühwarnung zum Ablauf des Client-Secrets, mit dem der Saisonmanager Mails ' \
                   'über Microsoft Graph verschickt. Läuft das Secret ab, scheitert jeder ' \
                   'Mailversand. Verschickt der tägliche Job system:disk_check, einmal 30 Tage ' \
                   'und einmal 7 Tage vor dem Ablauf. Empfänger wie bei der Speicherplatz-Warnung ' \
                   '(Standard it@floorball.de, über SYSTEM_HEALTH_NOTIFY_EMAIL überschreibbar).',
      default_subject: 'Saisonmanager: Mail-Secret gilt nur noch bis {{expires_on}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'days_left', description: 'Verbleibende Tage bis zum Ablauf (0 oder negativ: abgelaufen)' },
        { key: 'expires_on', description: 'Ablaufdatum des Secrets (TT.MM.JJJJ)' }
      ]
    },
    'SystemHealthMailer#secret_expiry_missing' => {
      mailer_class: 'SystemHealthMailer',
      action_name: 'secret_expiry_missing',
      description: 'Hinweis, dass für das Client-Secret des Mailversands über Microsoft Graph kein ' \
                   'gültiges Ablaufdatum hinterlegt ist (GRAPH_SECRET_EXPIRES_ON). Ohne Datum kann die ' \
                   'Frühwarnung vor dem Ablauf nicht greifen. Verschickt der tägliche Job ' \
                   'system:disk_check einmal, bis wieder ein Datum eingetragen ist. Empfänger wie bei der ' \
                   'Speicherplatz-Warnung (Standard it@floorball.de, über SYSTEM_HEALTH_NOTIFY_EMAIL überschreibbar).',
      default_subject: 'Saisonmanager: Ablaufdatum des Mail-Secrets fehlt',
      default_from: nil,
      default_reply_to: nil,
      placeholders: []
    },
    'ApiKeyApplicationMailer#submitted_notification' => {
      mailer_class: 'ApiKeyApplicationMailer',
      action_name: 'submitted_notification',
      description: 'Eingang eines Antrags auf einen API-Zugang. Geht an das Postfach, das die Anträge ' \
                   'sichtet (Standard it@floorball.de, über die Umgebungsvariable ' \
                   'API_ACCESS_NOTIFY_EMAIL überschreibbar). Reply-To ist der Antragsteller.',
      default_subject: 'Neuer Antrag auf API-Zugang – {{organisation}}',
      default_from: nil,
      # Reply-To wird zur Laufzeit auf die Adresse des Antragstellers gesetzt.
      default_reply_to: nil,
      placeholders: [
        { key: 'organisation', description: 'Name der antragstellenden Organisation' },
        { key: 'contact_name', description: 'Name der vertretenden Person' }
      ]
    },
    'ApiKeyApplicationMailer#approved' => {
      mailer_class: 'ApiKeyApplicationMailer',
      action_name: 'approved',
      description: 'Genehmigung eines API-Zugangs. Enthält den Einmal-Link, über den der API-Key genau ' \
                   'einmal angezeigt wird (14 Tage gültig); der Key selbst steht bewusst nicht in der ' \
                   'Mail. Wird auch beim erneuten Ausstellen eines Abhol-Links verschickt.',
      default_subject: 'API-Zugang freigegeben – {{organisation}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'organisation', description: 'Name der antragstellenden Organisation' },
        { key: 'link', description: 'Einmal-Link zum Abholen des API-Keys' }
      ]
    },
    'ApiKeyApplicationMailer#rejected' => {
      mailer_class: 'ApiKeyApplicationMailer',
      action_name: 'rejected',
      description: 'Ablehnung eines Antrags auf einen API-Zugang, mit der hinterlegten Begründung.',
      default_subject: 'Antrag auf API-Zugang abgelehnt – {{organisation}}',
      default_from: nil,
      default_reply_to: nil,
      placeholders: [
        { key: 'organisation', description: 'Name der antragstellenden Organisation' },
        { key: 'decision_note', description: 'Begründung der Ablehnung' }
      ]
    }
  }.freeze

  def self.entries
    ENTRIES.values
  end

  def self.find(mailer_class, action_name)
    ENTRIES["#{mailer_class}##{action_name}"]
  end

  # Roh-Quelltext des ERB-Views einer Action = Code-Default-Body, der verschickt
  # wird, solange kein eigener Body gepflegt ist. Dient der Admin-UI als Referenz
  # ("was geht aktuell raus?"). Bevorzugt das HTML-View, fällt auf das Text-View
  # zurück; nil, wenn kein View existiert.
  def self.default_body(mailer_class, action_name)
    dir = Rails.root.join('app', 'views', mailer_class.underscore)
    %w[html text].each do |type|
      path = dir.join("#{action_name}.#{type}.erb")
      return path.read if path.exist?
    end
    nil
  end
end
