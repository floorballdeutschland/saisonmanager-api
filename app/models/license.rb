class License < ApplicationRecord
  APPROVED = 1
  REQUESTED = 2
  DENIED = 3
  DELETED = 4
  # Die 5 hieß 'ungültig: Löschung beantragt' und ist ersatzlos entfallen: kein
  # Schreibweg im Code und auf Produktiv kein einziger Datensatz – weder als
  # aktueller Status noch irgendwo in einer History. Das Altsystem kannte den
  # Zwischenschritt „Verein beantragt die Löschung, Verband bestätigt"; heute zieht
  # der Verein selbst zurück (WITHDRAWN) oder der Verband löscht (DELETED). Der
  # Legacy-Import bildet die alte 5 deshalb auf WITHDRAWN ab, siehe
  # LegacyImport::Vocab::LIZENZSTATUS_TO_STATUS_ID. Die Zahl wird nicht neu vergeben.
  TRANSFER = 6
  # Reiner Altbestand. Auf Produktiv tragen ihn 545 Lizenzen (Stand 04.09.2026),
  # ausnahmslos ohne season_id, ohne reason und mit dem jüngsten Eintrag aus 2022 –
  # alle aus dem Altsystem, das damit eine erteilte Lizenz stilllegte, ohne sie zu
  # löschen. Im neuen Code gibt es keinen Schreibweg und soll keiner entstehen: Der
  # Status existiert nur noch, damit diese Lizenzen einen Namen haben statt einer
  # nackten 7.
  IGNORED = 7
  WITHDRAWN = 8
  SUSPENDED = 9

  # Status, die als "aktiv" gelten (spielberechtigt oder beantragt) und durch eine
  # Sperre ausgesetzt werden können.
  ACTIVE_STATUSES = [APPROVED, REQUESTED].freeze

  # Zeitfenster, in dem ein beantragter Lizenzantrag kostenfrei (= ersatzlose Löschung
  # statt Status WITHDRAWN) zurückgezogen werden kann. Vorgabe 1 Stunde, gepflegt in
  # den Fristen (api#1062).
  def self.grace_period
    Setting.deadline_duration('license_grace_period_hours')
  end

  # Markierung an einem `beantragt`-Eintrag, der aus einer Verwaltungskorrektur
  # stammt (Admin/SBK über handle_license_request) und deshalb die Karenzzeit
  # nicht neu startet. Der Name stammt vom ersten Anlass, dem Widerruf einer
  # Ablehnung; gesetzt wird er inzwischen für jeden Weg über diesen Endpunkt.
  #
  # Der Wert landet in JSONB und ist damit Bestandsdaten: Wird er geändert,
  # gelten alle vorhandenen Markierungen als nicht gesetzt und die Lücke ist
  # wieder offen. Ein Test hält ihn deshalb fest.
  REVOKED_REJECTION_KEY = 'revoked_rejection'.freeze

  # Markierung an einem `beantragt`-Eintrag, der als erneuter Antrag zählt,
  # obwohl die Lizenz schon einen Antrag hatte (api#1062): „erneut beantragen"
  # nach Ablehnung oder Rückzug (reenable_license_request) und „gelöscht →
  # beantragt" durch den Admin. Steht neben REVOKED_REJECTION_KEY, das weiter
  # die Karenzzeit regelt: Ein erneuter Antrag startet keine neue Karenzzeit
  # und verschiebt die Fristen nicht, es zählt die erste Beantragung
  # (Festlegung 23.12.2026). Bestandsdaten in JSONB, der Wert bleibt fest.
  REAPPLIED_KEY = 'reapplied'.freeze

  # Verweis einer kopierten Lizenz (Fortführung, api#1065) auf ihre Quelllizenz
  # im selben Profil. Die Kopie übernimmt deren Antragszeitpunkt.
  COPIED_FROM_KEY = 'copied_from_license_id'.freeze

  # Markierung an einem `beantragt`-Eintrag, mit dem der Verein eine Lizenz
  # „ungültig wg. Transfer" reaktiviert (Player#reactivatable_license_for).
  # Startet keine Karenzzeit: Das kostenfreie Zurueckziehen loescht den
  # Eintrag ersatzlos, und hier ist das die frueher erteilte Lizenz. Der
  # Rueckzug setzt stattdessen wieder auf TRANSFER. Bestandsdaten in JSONB,
  # der Wert bleibt deshalb fest.
  REACTIVATION_KEY = 'reactivation'.freeze
  # Am TRANSFER-Eintrag, den das Zurueckziehen einer Reaktivierung schreibt.
  # Er ist kein Transfer: Player#returned_after_transfer? misst die
  # Mitgliedschaft am eigentlichen Wechsel, nicht an diesem Eintrag.
  REACTIVATION_WITHDRAWN_KEY = 'reactivation_withdrawn'.freeze

  # Markierung an dem `erteilt`-Eintrag, mit dem der Verband den Expresszuschlag
  # gestrichen hat (PlayersController#handle_license_request). Das Flag
  # `express` selbst kennt danach nur noch `false`, und die Abrechnung liest
  # neben License.free_rejection? nur dieses Flag -- wer die Streichung wann veranlasst hat, steht deshalb
  # nur hier. Wie REVOKED_REJECTION_KEY Bestandsdaten in JSONB: Eine Umbenennung
  # entwertet jede vorhandene Markierung, ein Test haelt den Wert fest.
  EXPRESS_WAIVED_KEY = 'express_waived'.freeze

  # Markierung an dem `beantragt`-Eintrag, mit dem der Verein einen
  # zurückgezogenen oder abgelehnten Antrag als Expresslizenz wieder eingestellt
  # hat (PlayersController#reenable_license_request). `express` steht danach auf
  # true wie bei einem Expressantrag von Anfang an; wann der Zuschlag dazukam,
  # steht nur hier.
  EXPRESS_REQUESTED_KEY = 'express_requested'.freeze

  # Markierung an dem `abgelehnt`-Eintrag, mit dem ein Admin einen Antrag
  # kostenfrei abgelehnt hat (PlayersController#handle_license_request mit
  # `free_of_charge`). Fall: Ein Verein beantragt in gutem Glauben Lizenzen
  # fuer eine Mannschaft, die es lizenzrechtlich so nicht geben kann. Eine
  # gewoehnliche Ablehnung ist kostenpflichtig, die Karenzzeit ist dann laengst
  # vorbei. Die Lizenz faellt damit aus der Gebuehrenrechnung
  # (Player#billable_licenses) und aus dem Expresszuschlag
  # (Admin::LicensesController#index), bleibt aber samt Begruendung in der
  # History stehen. Bestandsdaten in JSONB, der Wert bleibt deshalb fest.
  FREE_REJECTION_KEY = 'free_rejection'.freeze

  # Ablehnung über den Link an die Person (#1087): Es gibt kein Konto, deshalb
  # steht am Eintrag, wer entschieden hat, und die Anzeige nennt ihn.
  CONSENT_ACTOR_KEY = 'consent_actor'.freeze
  CONSENT_ACTORS = {
    'person' => 'Zustimmung von der Person selbst abgelehnt',
    'guardian' => 'Zustimmung von den Erziehungsberechtigten abgelehnt'
  }.freeze

  # Zielstatus, die PlayersController#handle_license_request setzen kann. Alles
  # andere lehnt der Endpunkt ab, statt still nichts zu tun.
  #
  # TRANSFER fehlt bewusst: Den setzt der Transfer-Vollzug selbst
  # (TransferRequest#invalidate_licenses!). IGNORED ist reiner Altbestand und
  # bekommt keinen neuen Schreibweg. SUSPENDED hängt an einer Sperre mit
  # Laufzeit und wird über Player#suspend! gesetzt, nicht über diesen Endpunkt.
  HANDLED_STATUSES = [APPROVED, DENIED, REQUESTED, DELETED].freeze

  # Jüngster History-Eintrag = aktueller Status, Sperre eingeschlossen.
  # Delegiert an LicenseEffectiveStatus, damit es eine Regel für „jüngster
  # Eintrag" gibt: Zeitpunkt statt Text (#725).
  def self.current_status_id(license)
    LicenseEffectiveStatus.current_status_id(license)
  end

  # Laeuft gerade ein Reaktivierungsantrag, auch nach Ablehnung und
  # Wiedereinstellung? Massgeblich ist nicht der juengste Eintrag allein: Stellt
  # der Verein eine abgelehnte Reaktivierung wieder ein oder widerruft die SBK
  # die Ablehnung, traegt der neue `beantragt`-Eintrag das Kennzeichen nicht.
  # Es zaehlt deshalb jeder Reaktivierungsantrag seit dem letzten Transfer.
  # Das Zurueckziehen setzt dann wieder auf TRANSFER statt auf zurueckgezogen;
  # sonst liesse sich die Lizenz nicht mehr reaktivieren, und ein neuer Antrag
  # legte eine zweite, berechnete an.
  def self.pending_reactivation?(license)
    return false unless LicenseEffectiveStatus.base_status_id(license) == REQUESTED

    entries = Array(license && license['history']).select { |h| h.is_a?(Hash) }
    last_transfer = entries.select { |h| h['license_status_id'].to_i == TRANSFER }
                           .max_by { |h| LicenseEffectiveStatus.sort_key(h) }
    return false unless last_transfer

    anchor = LicenseEffectiveStatus.sort_key(last_transfer)
    entries.any? { |h| h[REACTIVATION_KEY] && (LicenseEffectiveStatus.sort_key(h) <=> anchor) == 1 }
  end

  # Wurde diese Lizenz nach einem Transfer per Antrag reaktiviert
  # (REACTIVATION_KEY)? Fuer die Kennzeichnung „kostenfrei" in der
  # Lizenzverwaltung.
  def self.reactivation?(license)
    Array(license && license['history']).any? { |h| h.is_a?(Hash) && h[REACTIVATION_KEY] }
  end

  # War die Lizenz schon einmal erteilt? Dann ist sie abgerechnet, samt
  # Expresszuschlag (PlayersController#handle_license_request).
  def self.ever_approved?(license)
    Array(license && license['history']).any? { |h| h.is_a?(Hash) && h['license_status_id'].to_i == APPROVED }
  end

  # Warum sich diese Lizenz nicht als Expresslizenz wieder einstellen lässt
  # (PlayersController#reenable_license_request), oder nil. Die Rechteprüfung
  # und die Frage, ob die Mannschaft gerade Express anbietet, bleiben dort.
  #
  # - Nur aus abgelehnt oder zurückgezogen, also genau dort, wo die Maske den
  #   Knopf anbietet: Ein laufender Antrag würde sonst nachträglich zu Express.
  # - Nie, wenn sie schon einmal erteilt war: Dann ist sie abgerechnet, und
  #   handle_license_request fügt den Zuschlag aus demselben Grund nicht hinzu.
  # - Nicht, wenn sie schon Express ist: Es ginge nur eine zweite SBK-Mail hinaus.
  # - Nicht bei mehrfach vergebener id (Altbestand nach Zusammenführungen):
  #   meta_user_license_change schreibt in JEDEN Eintrag mit der id, der
  #   Zuschlag träfe womöglich eine längst abgerechnete Lizenz.
  # - Nicht bei einer Sperre (wie request_license): Sonst ginge an die SBK eine
  #   Eilmeldung samt Zuschlag für einen Spieler, der nicht beantragen darf.
  def self.express_reenable_refusal(license, player:, team:)
    unless [DENIED, WITHDRAWN].include?(current_status_id(license))
      return 'Als Expresslizenz lässt sich nur ein abgelehnter oder zurückgezogener Antrag wieder einstellen.'
    end
    return 'Diese Lizenz war bereits erteilt und lässt sich nicht nachträglich zur Expresslizenz machen.' if ever_approved?(license)
    return 'Der Antrag ist bereits eine Expresslizenz.' if license['express'].present?

    id = license['id'] || license['_id']
    if Array(player.licenses).count { |l| l.is_a?(Hash) && id.in?([l['id'], l['_id']]) } > 1
      return 'Die Lizenz ist mehrfach erfasst. Bitte an den Verband wenden.'
    end
    return unless player.application_blocked? || player.suspension_for_team(team.id)

    'Für diesen Spieler besteht eine Sperre. Ein neuer Antrag ist erst nach Ablauf der Sperre möglich.'
  end

  # Die eine Stelle, an der steht, welche Lizenz sich löschen lässt. Player#full_hash
  # setzt danach das Kennzeichen `delete_allowed` für den Knopf im Profil,
  # PlayersController#handle_license_request lehnt danach ab. Fielen die beiden
  # auseinander, böte die Oberfläche einen Knopf an, der in ein 422 läuft.
  #
  # Bewusst eng: nur die laufende Saison – eine abgerechnete Saison rührt niemand
  # per Klick an – und nur ein aktiver Status. „Gelöscht" auf eine bereits
  # abgelehnte, zurückgezogene oder für einen Transfer ungültige Lizenz zu legen,
  # benennt nur den Endzustand um, ohne etwas zu ändern.
  def self.deletable?(license, current_season_id = Setting.current_season_id)
    return false if license.blank?
    return false unless license['season_id'].to_s == current_season_id.to_s

    ACTIVE_STATUSES.include?(current_status_id(license))
  end

  # Meldung, warum sich die Lizenz nicht löschen lässt – oder nil, wenn nichts
  # dagegen spricht.
  #
  # Die Begründung ist Pflicht und steht bewusst neben der Regel: Das Löschen ist
  # der einzige Weg, auf dem eine erteilte Lizenz aus der Vereinsansicht
  # verschwindet, ohne dass ein Vorgang dahinterstünde, den man nachlesen könnte.
  # Der Freitext IST die Begründung. Er landet in der History und über die
  # Gebührenrechnung (Player#billable_licenses), die jede Lizenz der Saison
  # mitsamt History exportiert, ausser kostenfrei abgelehnten
  # (License.free_rejection?), auch bei der
  # Abrechnungsstelle: Eine gelöschte Lizenz fällt nicht aus der Gebühr, und das
  # soll sie auch nicht – sonst wäre der Knopf ein Weg daran vorbei.
  def self.delete_blocked_reason(license, reason, current_season_id = Setting.current_season_id)
    return 'Lizenz nicht gefunden.' if license.blank?
    return 'Zum Löschen einer Lizenz ist eine Begründung erforderlich.' if reason.to_s.strip.blank?
    return nil if deletable?(license, current_season_id)

    if license['season_id'].to_s == current_season_id.to_s
      'Nur erteilte oder beantragte Lizenzen lassen sich löschen.'
    else
      'Es lassen sich nur Lizenzen der laufenden Saison löschen.'
    end
  end

  # Die eine Stelle, an der steht, welche Lizenz sich auf `beantragt`
  # zuruecksetzen laesst -- der Fall "erteilt, obwohl noch etwas fehlte".
  # Player#full_hash setzt danach das Kennzeichen `reset_allowed` fuer den Knopf
  # im Profil, PlayersController#handle_license_request lehnt danach ab. Fielen
  # die beiden auseinander, boete die Oberflaeche einen Knopf an, der in ein 422
  # laeuft.
  #
  # Bewusst eng: nur die laufende Saison -- eine abgerechnete Saison ruehrt
  # niemand per Klick an -- und nur der Status `erteilt`. Der Weg
  # `abgelehnt -> beantragt` ist der Widerruf einer Ablehnung und hat seinen
  # eigenen Einstieg in der Lizenzuebersicht; `beantragt` selbst waere ein
  # Nichts-Wechsel, und `geloescht`, `zurueckgezogen`, `ungueltig wg. Transfer`
  # oder `gesperrt` wieder zu oeffnen ist kein Zuruecksetzen, sondern das
  # Aufheben eines anderen Vorgangs.
  # Fuer die Transferlizenz: Player#reactivatable_license_for.
  def self.resettable?(license, current_season_id = Setting.current_season_id)
    return false if license.blank?
    return false unless license['season_id'].to_s == current_season_id.to_s

    current_status_id(license) == APPROVED
  end

  # Meldung, warum sich die Lizenz nicht zuruecksetzen laesst -- oder nil, wenn
  # nichts dagegen spricht.
  #
  # Die Begruendung ist Pflicht, aus demselben Grund wie beim Loeschen: Fuer den
  # Verein verschwindet eine erteilte Spielberechtigung, ohne dass ein Vorgang
  # dahintersteht, den man nachlesen koennte. Ohne Freitext liest sich das in der
  # Vereinsansicht wie ein Fehler des Systems. Der Text landet in der History und
  # ist dort auch fuer den Verein sichtbar.
  # Die eine Stelle, die PlayersController#handle_license_request fragt, ob der
  # gewuenschte Statuswechsel erlaubt ist -- Meldung oder nil. Eigene Regeln
  # tragen geloescht, beantragt, jeder Wechsel aus einer Transferlizenz und die
  # kostenfreie Ablehnung (`free_of_charge:`, vor dem Zielstatus geprueft).
  #
  # Aus einer Lizenz „ungültig wg. Transfer" fuehrt hier kein Weg heraus. Sie
  # reaktiviert der Verein per Antrag (request_license), den der Verband dann
  # wie jeden Antrag genehmigt. `abgelehnt`, `beantragt` oder `erteilt` von
  # hier aus waere ein Umweg an den Pruefungen dieses Antrags vorbei
  # (Mitgliedschaft nach dem Transfer, Sperre, Doppelantrag). Loeschen sperrt
  # schon deletable? (nur aktive Status).
  def self.change_blocked_reason(license, target_status_id, reason, season_id = Setting.current_season_id,
                                 free_of_charge: false)
    if current_status_id(license) == TRANSFER
      return 'Eine Lizenz „ungültig wg. Transfer“ reaktiviert der Verein mit einem neuen Antrag für die Mannschaft.'
    end
    return free_rejection_blocked_reason(license, target_status_id, reason, season_id) if free_of_charge

    case target_status_id
    when DELETED then delete_blocked_reason(license, reason, season_id)
    when REQUESTED then request_blocked_reason(license, reason, season_id)
    end
  end

  # Der Zielstatus `beantragt` erreicht diesen Endpunkt auf zwei Wegen, und nur
  # einer davon braucht eine Begruendung:
  #
  # * `abgelehnt -> beantragt` ist der Widerruf einer Ablehnung. Er kommt aus der
  #   Lizenzuebersicht, schickt einen festen Text statt einer Eingabe des Nutzers
  #   und bleibt deshalb ohne Pflicht-Freitext.
  # * `erteilt -> beantragt` ist das Zuruecksetzen einer zu frueh erteilten
  #   Lizenz. Hier ist der Freitext Pflicht, siehe reset_blocked_reason.
  #
  # Jeder andere Ausgangsstatus laeuft weiter durch wie bisher (ohne Knopf in der
  # Oberflaeche, aber ueber diesen Endpunkt erreichbar) -- das ist Altverhalten
  # und bewusst nicht Teil dieser Aenderung.
  def self.request_blocked_reason(license, reason, current_season_id = Setting.current_season_id)
    return 'Lizenz nicht gefunden.' if license.blank?
    return nil unless current_status_id(license) == APPROVED

    reset_blocked_reason(license, reason, current_season_id)
  end

  def self.reset_blocked_reason(license, reason, current_season_id = Setting.current_season_id)
    return 'Lizenz nicht gefunden.' if license.blank?
    return 'Zum Zurücksetzen einer Lizenz ist eine Begründung erforderlich.' if reason.to_s.strip.blank?
    return nil if resettable?(license, current_season_id)

    if license['season_id'].to_s == current_season_id.to_s
      'Nur erteilte Lizenzen lassen sich auf „beantragt“ zurücksetzen.'
    else
      'Es lassen sich nur Lizenzen der laufenden Saison zurücksetzen.'
    end
  end

  def self.consent_actor_label(entry)
    CONSENT_ACTORS[entry[CONSENT_ACTOR_KEY]]
  end

  # Laesst sich dieser Antrag kostenfrei ablehnen? Bewusst eng: nur die
  # laufende Saison, nur ein offener Antrag und nur eine Lizenz, die nie
  # erteilt war. Eine einmal erteilte Lizenz ist abgerechnet und bleibt es,
  # sonst waere der Knopf ein Weg an der Gebuehr vorbei (wie beim Loeschen).
  def self.free_rejectable?(license, current_season_id = Setting.current_season_id)
    return false if license.blank?
    return false unless license['season_id'].to_s == current_season_id.to_s

    current_status_id(license) == REQUESTED && !ever_approved?(license)
  end

  def self.free_rejection_blocked_reason(license, target_status_id, reason, current_season_id = Setting.current_season_id)
    return 'Lizenz nicht gefunden.' if license.blank?
    return 'Kostenfrei lässt sich ein Antrag nur ablehnen.' unless target_status_id == DENIED
    return 'Zum kostenfreien Ablehnen ist eine Begründung erforderlich.' if reason.to_s.strip.blank?
    return nil if free_rejectable?(license, current_season_id)

    if license['season_id'].to_s != current_season_id.to_s
      'Es lassen sich nur Anträge der laufenden Saison kostenfrei ablehnen.'
    elsif ever_approved?(license)
      'Diese Lizenz war bereits erteilt und ist damit abgerechnet. Sie lässt sich nicht kostenfrei ablehnen.'
    else
      'Nur beantragte Lizenzen lassen sich kostenfrei ablehnen.'
    end
  end

  # Steht die Lizenz gerade auf einer kostenfreien Ablehnung? Massgeblich ist
  # der juengste Eintrag: Widerruft der Verband die Ablehnung oder stellt der
  # Verein den Antrag wieder ein, ist er wieder offen und kostenpflichtig.
  def self.free_rejection?(license)
    entry = LicenseEffectiveStatus.current_entry(license)
    entry.is_a?(Hash) && entry['license_status_id'].to_i == DENIED && entry[FREE_REJECTION_KEY] == true
  end

  NAMES = {
    License::APPROVED => 'erteilt',
    License::REQUESTED => 'beantragt',
    License::DENIED => 'abgelehnt',
    License::DELETED => 'ungültig: gelöscht',
    License::TRANSFER => 'ungültig wg. Transfer',
    License::IGNORED => 'ungültig: ignoriert',
    License::WITHDRAWN => 'zurückgezogen',
    License::SUSPENDED => 'gesperrt'
  }.freeze

  # Der `beantragt`-Eintrag, ab dem die Karenzzeit läuft – oder nil, wenn es
  # keinen gibt.
  #
  # Gezählt wird nur die erste Beantragung einer Lizenz, also der Eintrag aus
  # PlayersController#request_license. Alles, was danach wieder auf `beantragt`
  # setzt, ist markiert und zählt nicht: die Verwaltungskorrektur von Admin oder
  # SBK (handle_license_request), das Wiedereinstellen durch den Verein
  # (reenable_license_request) und der zurückgeschriebene Status nach Ablauf
  # einer Sperre (Player#lift_suspension!).
  #
  # Ohne diese Unterscheidung eröffnete jeder dieser Wege ein neues
  # Gratis-Fenster, und ein Zurückziehen darin löscht die Lizenz ersatzlos – samt
  # der Historie, die sie kostenpflichtig macht. Kostenfrei löschen kann damit
  # nur, wer den Antrag gerade selbst gestellt hat.
  #
  # Die Markierung hängt am Weg, nicht am Statuswechsel: Sie wird beim Schreiben
  # gesetzt, weil nur dort bekannt ist, wer handelt und warum.
  #
  # Maßgeblich bleibt der Zeitpunkt des Antrags selbst: Lehnt die SBK innerhalb
  # der ersten Stunde ab und widerruft gleich darauf, liegt der ursprüngliche
  # Antrag noch in seinem eigenen Fenster und das Zurückziehen bleibt kostenfrei.
  #
  # Einträge ohne verwertbaren Zeitpunkt fallen heraus (Altdaten-Import baut die
  # Historie mit `compact`, `created_at` kann fehlen). Bleibt dadurch nichts
  # übrig, ist das Ergebnis nil: withdraw_license_request setzt dann WITHDRAWN,
  # also kostenpflichtig, und die Vereinsansicht liefert kein Fristende. Das ist
  # die sichere Richtung – ein unlesbarer Antragszeitpunkt darf keine
  # Gratis-Löschung auslösen, und ohne den Filter würfe `max_by` hier.
  #
  # Der jüngste Antrag nach Zeitpunkt, nicht nach Text: Mit gemischten Offsets
  # läge sonst ein älterer Antrag vorn und verschöbe das Fenster (#725).
  # „Verwertbar" heißt dabei lesbar nach LicenseEffectiveStatus.parse_time,
  # nicht bloß nicht leer: Ein Bruchstück wie "12:00" eröffnet kein Fenster.
  def self.grace_period_anchor(history)
    Array(history)
      .select { |h| h['license_status_id'].to_i == REQUESTED && !h[REVOKED_REJECTION_KEY] && !h[REACTIVATION_KEY] }
      .select { |h| LicenseEffectiveStatus.parse_time(h['created_at']) }
      .max_by { |h| LicenseEffectiveStatus.sort_key(h) }
  end

  # Ist die Gültigkeit einer Lizenz abgelaufen (api#1062)? Lizenzen gelten bis
  # zum Saisonwechsel, formal bis 31.07. (SPO § 2). Solange ihre Saison die
  # laufende ist, gilt eine Lizenz deshalb auch nach dem gespeicherten
  # `valid_until` noch; die Listen sollen sie zwischen 01.08. und Wechsel nicht
  # als abgelaufen markieren. Ohne Saisonbezug entscheidet das Datum.
  def self.validity_expired?(license, today: Setting.berlin_today)
    valid_until = license['valid_until']
    return false if valid_until.blank?
    return false if license['season_id'].present? && license['season_id'].to_i >= Setting.current_season_id.to_i

    Date.parse(valid_until.to_s) < today
  rescue ArgumentError, TypeError
    false
  end

  # Antragszeitpunkt einer Lizenz (api#1062): Daran hängen alle Fristen, weil der
  # Antragsteller nur den Antrag beeinflusst, nicht den Zeitpunkt der Genehmigung.
  #
  # Maßgeblich ist die erste Beantragung (Festlegung 23.12.2026, für alle
  # Fristen): der früheste `beantragt`-Eintrag, der einen Antrag darstellt
  # (unmarkiert oder „erneut beantragt", REAPPLIED_KEY). „Erneut beantragt"
  # nach Ablehnung oder Rückzug verschiebt den Zeitpunkt also nicht.
  # Einzige Ausnahme ist die Reaktivierung einer Lizenz „ungültig wg.
  # Transfer" (REACTIVATION_KEY): ein neuer Antrag beim neuen Verein, dort
  # zählt die jüngste Reaktivierung.
  # Ein Eintrag mit REVOKED_REJECTION_KEY ohne REAPPLIED_KEY ist eine Korrektur
  # (Zurücksetzen „erteilt → beantragt", Widerruf einer Ablehnung, Ende einer
  # Sperre) und kein Antrag.
  #
  # Ohne solchen Eintrag (vom Admin direkt angelegte Lizenz, Altbestand) zählt
  # der früheste Verlaufseintrag, also die Anlage. Eine Kopie aus einer
  # Fortführung übernimmt den Zeitpunkt ihrer Quelllizenz, wenn `licenses` (die
  # Lizenzen desselben Profils) mitgegeben werden.
  #
  # Rückgabe: Time (UTC) oder nil, wenn kein Eintrag lesbar ist. Den Kalendertag
  # in deutscher Zeit liefert Setting.berlin_date.
  def self.application_time(license, licenses: nil, seen: nil)
    return nil unless license.is_a?(Hash)

    source = copy_source(license, licenses, seen)
    return application_time(source, licenses:, seen: (seen || []) + [license['id']]) if source

    history = Array(license['history']).select { |h| h.is_a?(Hash) }
    requested = history.select { |h| h['license_status_id'].to_i == REQUESTED }
    reactivation = requested.select { |h| h[REACTIVATION_KEY] }.max_by { |h| LicenseEffectiveStatus.sort_key(h) }
    applications = requested.select { |h| !h[REVOKED_REJECTION_KEY] || h[REAPPLIED_KEY] }
    entry = reactivation ||
            applications.min_by { |h| LicenseEffectiveStatus.sort_key(h) } ||
            history.min_by { |h| LicenseEffectiveStatus.sort_key(h) }
    entry && LicenseEffectiveStatus.parse_time(entry['created_at'])
  end

  def self.copy_source(license, licenses, seen)
    source_id = license[COPIED_FROM_KEY]
    return nil if source_id.blank? || licenses.nil? || Array(seen).include?(source_id)

    Array(licenses).find { |l| l.is_a?(Hash) && l['id'] == source_id && !l.equal?(license) }
  end
  private_class_method :copy_source

  # Frühester Genehmigungszeitpunkt (APPROVED) eines Lizenz-Hashes als Tiebreaker
  # für die Haupt-/Zusatzlizenz-Bestimmung (license_type) bei gleicher Ligastufe:
  # die zeitlich früher genehmigte Lizenz gewinnt. ISO8601-Strings sind
  # lexikografisch = chronologisch vergleichbar. Ohne Genehmigung wird ein ferner
  # Zeitpunkt zurückgegeben, damit solche Lizenzen nicht als Hauptlizenz gewinnen.
  def self.approval_time(license)
    approvals = Array(license && license['history'])
                .select { |h| h['license_status_id'].to_i == APPROVED }
                .filter_map { |h| h['created_at'] }
    approvals.min || '9999-12-31T23:59:59Z'
  end
end
