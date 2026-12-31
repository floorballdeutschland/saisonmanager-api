# Rack wertet seit 3.1 zuerst den RFC-7239-Header `Forwarded` aus und erst
# danach `X-Forwarded-For` (Rack::Request.forwarded_priority). nginx setzt in
# proxy.conf nur X-Forwarded-For und reicht ein mitgeschicktes `Forwarded`
# unverändert durch. Damit bestimmt der Client selbst, was req.ip liefert, und
# jede Drosselung pro IP wäre mit einem Header abschaltbar – auch die beiden
# unten, die Mail-Fluten und das Durchprobieren von Einmal-Links begrenzen.
#
# Maßgeblich ist deshalb allein die Kette, die der eigene Reverse Proxy
# schreibt.
Rack::Request.forwarded_priority = [:x_forwarded]

module Rack
  class Attack
    # Dauerhaft abgewiesene Adressen. Gepflegt wird die Liste vom Admin unter
    # "System" (BlockedIp), nicht mehr im Code: Eine Sperre entsteht aus einem
    # Betriebsvorfall und soll nicht auf den naechsten Deploy warten.
    #
    # Greift vor dem Router. Das ist der Punkt: Bei geratenen Pfaden entstuende
    # sonst ein RoutingError, den Rails als FATAL protokolliert — der Anlass
    # dieser Regel war eine Adresse, die damit taeglich Tausende Zeilen Log
    # gefuellt und echte Fehler verdeckt hat.
    #
    # Wirksam ist das nur, weil `req.ip` nicht vom Client bestimmbar ist, siehe
    # den Kommentar am Dateikopf zu forwarded_priority.
    blocklist('blocked-ips') do |req|
      BlockedIp.blocked?(req.ip)
    end

    # Kein 403 mit Erklaerung: Wer hier landet, ist entweder ein vergessenes
    # Skript, das die Antwort nie liest, oder jemand, dem wir nichts ueber die
    # Regel verraten muessen. 404 ohne Rumpf ist die knappste wahre Aussage —
    # fuer diese Adresse gibt es hier nichts.
    self.blocklisted_responder = lambda do |_req|
      [404, { 'Content-Type' => 'application/json' }, ['{}']]
    end

    # Offene Endpunkte, die Mail an eine von außen bestimmte Adresse auslösen.
    # Sie brauchen weder Login noch API-Key, fallen also nicht unter den
    # Key-Throttle weiter unten.
    #
    # Als Muster statt als Liste fester Pfade: Die Routen tragen wie jede
    # Rails-Route ein `(.:format)`, und der Router raeumt Schraegstriche weg. Mit
    # dem frueheren exakten Vergleich liefen `…/lost_password.json` und
    # `//api/v2/lost_password` in dieselbe Action, ohne dass der Topf zaehlte.
    MAIL_TRIGGER_PATH = %r{\A/+api/+v2/+(?:forgot_username|lost_password)(?:\.[^/]*)?/*\z}

    # Pro IP drosseln, weil die fachlichen Wartezeiten in den Controllern nur je
    # Zieladresse greifen und das Gesamtvolumen nicht begrenzen: Mit einer Liste
    # von Mitgliedsadressen ließen sich sonst beliebig viele Postfächer parallel
    # zumüllen, auf Kosten der Reputation der Absenderdomain.
    #
    # Das 429 verrät hier nichts: Es hängt an der IP des Absenders, nicht an der
    # Zieladresse, und lässt daher weiterhin offen, welche Adressen im System
    # hinterlegt sind.
    #
    # nginx setzt X-Forwarded-For (nginx/config/proxy.conf), req.ip ist also die
    # echte Client-IP und nicht die des Reverse Proxy – siehe die
    # forwarded_priority-Zuweisung oben, ohne die ein mitgeschickter
    # `Forwarded`-Header Vorrang hätte.
    #
    # IPv6 je /64 gebuendelt (PublicSession.issuer_key): Ein Anschluss bekommt
    # ein ganzes /64, jede Adresse daraus einzeln zu zaehlen gaebe einem Skript
    # beliebig viele Toepfe. Das gilt fuer JEDEN Topf in dieser Datei, der nach
    # Absender zaehlt; ein blankes `req.ip` als Zaehlschluessel waere bei IPv6
    # wirkungslos.
    throttle('mail-trigger/ip', limit: 10, period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.post? && req.path.match?(MAIL_TRIGGER_PATH)
    end

    # Anmeldung. Bis 11/2026 gab es hier keinen Topf, Passwoerter liessen sich
    # also unbegrenzt durchprobieren -- und die bcrypt-Hashes aller Konten
    # lagen bis zum 12.11.2026 in einer aus dem Netz erreichbaren Datenbank.
    #
    # Dieser Topf zaehlt jeden Anmeldeversuch einer IP, egal ob er gelingt. Er
    # bremst das Abklappern vieler Konten mit wenigen Passwoertern
    # (Password-Spraying) und begrenzt nebenbei die bcrypt-Rechenzeit, die ein
    # einzelner Absender erzwingen kann. Gegen das gezielte Raten fuer EIN Konto
    # zaehlt SessionsController zusaetzlich die Versuche je Benutzername und
    # Netz sowie, mit hoeherer Grenze, je Benutzername allein (siehe
    # LoginFailureCounter).
    #
    # Die Grenze ist grosszuegig, weil in einer Halle oder einer Geschaeftsstelle
    # viele Menschen hinter derselben Adresse sitzen. Erfasst sind beide Routen
    # (`/api/v2/login` und das alte `/login`), jeweils mit Endung und
    # Schraegstrichen. IPv6 je /64 gebuendelt wie beim Mail-Topf oben.
    LOGIN_PATH = %r{\A/+(?:api/+v2/+)?login(?:\.[^/]*)?/*\z}
    throttle('login/ip', limit: 30, period: 5.minutes) do |req|
      ::PublicSession.issuer_key(req.ip) if req.post? && req.path.match?(LOGIN_PATH)
    end

    # Einmal-Links für das Schiri-Feedback (Abgabe ohne Anmeldung). Der Token ist
    # die einzige Berechtigung, deshalb wird das Durchprobieren gedrosselt. Der
    # Endpunkt braucht weder Login noch API-Key, fällt also ebenfalls nicht unter
    # den Key-Throttle weiter unten.
    throttle('referee-feedback-invitation/ip', limit: 30, period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.path.start_with?('/api/v2/referee_feedback_invitations')
    end

    # Upload-Links der Protestparteien, aus demselben Grund.
    throttle('protest-upload/ip', limit: 30, period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.path.start_with?('/api/v2/protests/')
    end

    # Einwilligung der Erziehungsberechtigten zu einer Kursanmeldung. Der Token
    # ist die Berechtigung, also gegen Durchprobieren drosseln.
    throttle('course-guardian-consent/ip', limit: 30, period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.path.start_with?('/api/v2/public/course_guardian_consents')
    end

    # Zustimmung der Person zum Zweitlizenz- oder Tauschantrag (#1063): Der
    # Token ist die Berechtigung, also gegen Durchprobieren drosseln.
    throttle('gf-consent/ip', limit: 30, period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.path.start_with?('/api/v2/public/gf_consent')
    end

    # Oeffentliche Kursanmeldung: jede Anmeldung loest eine Mail aus, die
    # Links aus den Mails sind die Berechtigung. Die Liste selbst ist ohne
    # API-Key erreichbar (Einbettung auf Verbandsseiten) und bekommt eine
    # grosszuegige Drossel gegen Abgrasen.
    throttle('course-registration/ip', limit: 10, period: 1.hour) do |req|
      next unless req.post? && req.path.match?(%r{\A/api/v2/public/referee_courses/\d+/registrations})

      ::PublicSession.issuer_key(req.ip)
    end
    throttle('course-registration-link/ip', limit: 30, period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.path.start_with?('/api/v2/public/course_registrations')
    end
    throttle('course-list/ip', limit: 120, period: 1.minute) do |req|
      ::PublicSession.issuer_key(req.ip) if req.get? && req.path.start_with?('/api/v2/public/referee_courses')
    end

    # Antrag auf einen API-Zugang. Löst Mail an ein festes Postfach aus, gehört
    # damit in dieselbe Kategorie wie MAIL_TRIGGER_PATH. Der Key-Throttle weiter
    # unten hilft hier nicht: Er greift nur bei Keys mit gesetztem Rate-Limit,
    # und das Formular kommt ohne Key über die anonyme Website-Sitzung.
    throttle('api-key-application/ip', limit: 10, period: 1.hour) do |req|
      next unless req.post? && req.path.match?(%r{\A/+api/+v2/+api_key_applications(?:\.[^/]*)?/*\z})

      ::PublicSession.issuer_key(req.ip)
    end

    # Rückmeldung zum Tabletmodus (fe#560). Braucht zwar Login oder
    # Sekretariats-Link, schreibt aber in ein festes Postfach; ein Link, der in
    # falsche Hände gerät, soll es nicht fluten können. Offen gegen Endung und
    # Schrägstrich am Ende: Der Router nimmt jedes `(.:format)` und räumt `/`
    # weg, ein exakter Vergleich liesse `…/tablet_feedback.xml` ungezählt durch.
    throttle('tablet-feedback/ip', limit: 10, period: 1.hour) do |req|
      next unless req.post? && req.path.match?(%r{\A/+api/+v2/+games/+[^/]+/+tablet_feedback(\.[^/]*)?/*\z})

      ::PublicSession.issuer_key(req.ip)
    end

    # Highlights bearbeiten (fe#560). Die Anfrage beim Beenden des Tabletmodus
    # verschickt später eine Mail an eine frei eingegebene Adresse; der
    # Mail-Link selbst ist die einzige Berechtigung und soll sich nicht
    # durchprobieren lassen. Laden, Abspielen und mehrmaliges Speichern einer
    # Kalibrierung bleiben weit unter der Grenze. Pfade offen gegen Endung und
    # Schrägstrich, wie beim Feedback oben.
    throttle('highlight-request/ip', limit: 10, period: 1.hour) do |req|
      next unless req.post? && req.path.match?(%r{\A/+api/+v2/+games/+[^/]+/+highlight_request(\.[^/]*)?/*\z})

      ::PublicSession.issuer_key(req.ip)
    end

    throttle('highlight-editor/ip', limit: 120, period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.path.match?(%r{\A/+api/+v2/+highlight_editor(\.[^/]*)?/*\z})
    end

    # Abholen des genehmigten Keys über den Einmal-Link. Bewusst ein eigener,
    # größerer Topf: Das Durchprobieren von Tokens soll gedrosselt sein, aber ein
    # Antragsteller, der die Seite mehrfach lädt oder neu aufruft, darf sich nicht
    # selbst vom eigenen Schlüssel aussperren – der lässt sich nur ein einziges
    # Mal abholen. Grenze wie beim Feedback-Einmal-Link.
    throttle('api-key-reveal/ip', limit: 30, period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.path.start_with?('/api/v2/api_key_applications/reveal')
    end

    # Kurzcode des Spielsekretariats. Acht Zeichen aus 32 sind 40 Bit; ohne
    # Drossel waere das mit ein paar Tagen Rechenzeit durchzuprobieren, mit ihr
    # deckelt der Stundentopf eine Adresse auf 1440 Versuche am Tag -- im
    # Mittel rund eine Million Jahre. Der Code gilt ohnehin nur 72 Stunden.
    #
    # Der Endpunkt verlangt weder Cookie noch API-Key. Diese beiden Toepfe sind
    # also der EINZIGE Schutz gegen das Durchprobieren, und deshalb steht hier
    # `start_with?` und kein Vergleich auf Gleichheit: Die Route traegt wie jede
    # Rails-Route ein `(.:format)`, `…/redeem.json` landet in derselben Action.
    # Ein exakter Vergleich haette das Geheimnis mit fuenf angehaengten Zeichen
    # ungebremst ratbar gemacht (im Test nachgestellt, s.
    # test/controllers/secretary_code_throttle_test.rb).
    #
    # Eine Grenze je Adresse und nicht je Code: Geraten wird mit wechselnden
    # Codes, ein Topf je Code liefe also leer mit.
    #
    # Grosszuegig bemessen, weil in der Halle alle Rechner hinter derselben
    # Adresse haengen und sich an einem Spieltag mehrere Sekretariate
    # nacheinander anmelden. Vertipper zaehlen voll mit -- Rack::Attack sitzt
    # vor dem Router, `normalize_code` kann sie nicht heraushalten. Deshalb
    # prueft die Maske Laenge und Alphabet schon vor dem Absenden.
    SECRETARY_REDEEM_PATH = '/api/v2/public/secretary/redeem'.freeze

    throttle('secretary-code/ip', limit: 10, period: 1.minute) do |req|
      ::PublicSession.issuer_key(req.ip) if req.post? && req.path.start_with?(SECRETARY_REDEEM_PATH)
    end

    throttle('secretary-code/ip/hour', limit: 60, period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.post? && req.path.start_with?(SECRETARY_REDEEM_PATH)
    end

    # Kalender-Abos (ICS). Der einzige öffentliche Bereich, der WEDER ein Cookie
    # NOCH einen API-Key verlangt: Kalender-Programme können keine eigene
    # Kopfzeile mitschicken, ein Abo wäre mit Key-Zwang technisch unmöglich.
    #
    # Damit fällt der Abruf durch beide Netze weiter unten. Der Key-Throttle
    # zählt nur Keys mit gesetzter Grenze, und der Crawler-Throttle nur bekannte
    # Kennungen – ein Aufruf mit gewöhnlicher Browser-Kennung und ohne Key liefe
    # sonst völlig ungebremst. Bis hierher deckelte immer eine Grenze je
    # Schlüssel den Aufwand, und billig ist der Aufruf nicht: Der Liga-Kalender
    # liest alle Spiele einer Liga und serialisiert sie.
    #
    # 30 pro Minute ist reichlich bemessen und trifft keinen echten Nutzer:
    # Kalender-Programme gleichen höchstens stündlich ab, meist seltener, und
    # wer den Link im Browser anklickt, kommt auf einzelne Aufrufe. Die Antwort
    # ist zusätzlich eine Stunde öffentlich cachebar (IcalRenderable), womit
    # wiederholte Abrufe desselben Abos hier gar nicht erst ankommen.
    #
    # Der Pfad ohne api/v2-Präfix ist mitgenommen, obwohl nginx ihn nicht
    # durchreicht: Er steht in config/routes.rb und wäre erreichbar, sobald
    # jemand eine location dafür einträgt.
    throttle('calendar/ip', limit: 30, period: 1.minute) do |req|
      next unless req.get? || req.head?

      ::PublicSession.issuer_key(req.ip) if req.path.start_with?('/api/v2/calendar/', '/calendar/')
    end

    # Suchmaschinen und Skript-Clients stellen den größten Teil des Verkehrs auf
    # den öffentlichen Endpunkten. Messung Produktion, 7 Tage (Juli 2026):
    # Applebot 226.662 Aufrufe und zusammen 10,3 Stunden Serverzeit, Bytespider
    # 54.965, Googlebot 18.568, Python aiohttp 16.839, Baiduspider-render
    # 11.134 – mehr als Chrome und Firefox zusammen.
    #
    # robots.txt (Frontend-Repo) bremst die Crawler, die sich daran halten.
    # Bytespider und Skript-Clients tun das notorisch nicht, deshalb hier
    # zusätzlich eine Obergrenze pro IP.
    #
    # NICHT erfasst ist der grösste Einzelposten derselben Messung: 53.912
    # Aufrufe mit 12,7 Stunden Serverzeit kamen ganz ohne User-Agent, mehr als
    # von Applebot. Ein leerer String passt auf kein Muster, und eine Regel
    # „kein User-Agent, also drosseln" ist hier zu riskant: Der Prerender-Build
    # ruft die öffentliche API serverseitig auf und schickt je nach
    # Node-Version keine Kennung mit; er würde sich damit selbst ausbremsen und
    # der Produktions-Build abbrechen. Der Posten bleibt bewusst offen und
    # gehört gesondert angesehen.
    #
    # Das Limit ist bewusst großzügig: Es soll Ausbrüche kappen, nicht die
    # Indexierung verhindern – die öffentlichen Ligaseiten sollen gefunden
    # werden. Ein 429 ist für Suchmaschinen das dokumentierte Signal, langsamer
    # zu crawlen.
    #
    # Zur Einordnung der 60: Applebot kam über die Messwoche auf rund 22 Aufrufe
    # pro Minute. Das ist die Summe über alle seine Quell-IPs und über alle
    # Pfade, während hier je IP und nur auf GETs unter /api/ und /verband
    # gezählt wird. Die Zahl taugt also als Größenordnung, nicht als direkter
    # Vergleichswert – der tatsächliche Abstand zum Limit ist deutlich größer.
    #
    # Die Liste nennt die Crawler absichtlich namentlich statt pauschal /bot/i:
    # Ein pauschales Muster träfe auch Gerätekennungen wie „Cubot" und damit
    # echte Besucher.
    CRAWLER_USER_AGENTS = Regexp.union(
      /Applebot/i, /Googlebot/i, /GoogleOther/i, /Google-InspectionTool/i,
      /bingbot/i, /Bytespider/i, /Baiduspider/i, /YandexBot/i, /DuckDuckBot/i,
      /SeznamBot/i, /PetalBot/i,
      /AhrefsBot/i, /SemrushBot/i, /MJ12bot/i, /DotBot/i, /BLEXBot/i,
      /GPTBot/i, /ClaudeBot/i, /CCBot/i, /Amazonbot/i, /PerplexityBot/i,
      /meta-externalagent/i, /OAI-SearchBot/i, /ChatGPT-User/i,
      /facebookexternalhit/i, /Twitterbot/i,
      /python-urllib/i, /python-requests/i, /aiohttp/i, /Scrapy/i, %r{curl/}i, /Wget/i
    ).freeze

    # /verband liefert die Verbandslogos und wird ebenfalls an Rails
    # durchgereicht (nginx/config/saisonmanager.prod.conf). Ohne den Präfix
    # bliebe der Bildabruf ungezählt, ausgerechnet auf dem Pfad mit den
    # ActiveStorage-Anhängen.
    CRAWLER_THROTTLED_PATHS = %w[/api/ /verband].freeze

    # Datenquelle der Livestream-Overlays. Hat einen eigenen Topf weiter unten
    # und gehört nicht in die Crawler-Bremse: Eine Übertragung fragt im
    # Sekundentakt ab, und die eingebettete Chromium-Kennung von OBS steht heute
    # zwar nicht in CRAWLER_USER_AGENTS, ein künftig allgemeineres Muster in
    # dieser Liste würde aber mitten im Spiel die Anzeigetafel abwürgen.
    OVERLAY_PATH_PREFIX = '/api/v2/public/overlay'.freeze

    throttle('crawler/ip', limit: 60, period: 1.minute) do |req|
      # HEAD gehört dazu: Link-Prüfer und einige Crawler holen ausschließlich
      # Header, und teuer ist der Aufruf für den Server trotzdem. Schreibpfade
      # bleiben außen vor, Crawler stellen keine POSTs.
      next unless req.get? || req.head?
      next unless CRAWLER_THROTTLED_PATHS.any? { |p| req.path.start_with?(p) }
      next if req.path.start_with?(OVERLAY_PATH_PREFIX)
      # Wer angemeldet ist, soll sich nicht an einer falsch erkannten
      # Browser-Kennung ausbremsen. Geprüft wird nur, ob ein user_id-Cookie
      # anliegt, nicht dessen Signatur: Die ließe sich hier in der Middleware
      # nicht sinnvoll auflösen. Das heißt zugleich, dass ein beliebiges
      # user_id-Cookie genügt, um die Drosselung zu umgehen. Das ist
      # hingenommen – dies ist eine Kostenbremse gegen halbwegs kooperative
      # Crawler, keine Sicherheitsschranke gegen einen Angreifer.
      next if req.cookies.key?('user_id')
      # Wer einen Key mit eigener Grenze hat, wird von 'api/key' weiter unten
      # gezählt und gehört nicht zusätzlich in den IP-Topf. Sonst hinge ein
      # beantragter Zugang an zwei Grenzen: Die Kennungen, mit denen solche
      # Integrationen gebaut werden (python-requests, aiohttp, curl), stehen in
      # der Liste oben, und ein Anheben des Key-Limits durch die Verwaltung
      # bliebe wirkungslos, weil die 60 pro IP daneben stehen blieben. Die
      # Vereinbarung sagt eine Grenze je Key zu, nicht je Adresse.
      #
      # Keys OHNE eigene Grenze (Prerender, Partner, der alte Frontend-Key)
      # bleiben bewusst im IP-Topf: Der alte Frontend-Key stand bis 2026-10 im
      # ausgelieferten Bundle und wäre sonst der bequemste Weg, die
      # Kostenbremse zu umgehen, solange er nicht deaktiviert ist.
      next if ApiKey.cached_meta(req.get_header('HTTP_X_API_KEY'))&.[](:rate_limit)

      ::PublicSession.issuer_key(req.ip) if CRAWLER_USER_AGENTS.match?(req.user_agent.to_s)
    end

    # Throttle requests by API key using each key's individual rate_limit (requests/minute).
    # Keys with rate_limit: nil are exempt (unlimited).
    #
    # Das Fallback im limit-Lambda ist kein Schmuck: rack-attack ruft erst den
    # Block unten (der auf ein gesetztes Limit prüft) und dann dieses Lambda auf.
    # Wird der Cache-Eintrag genau dazwischen verworfen – `clear_meta_cache`
    # feuert bei jedem Ändern und Löschen eines Keys –, käme hier nil an und der
    # Vergleich `count > nil` würde einen öffentlichen Request mit 500
    # beantworten statt mit 429.
    throttle('api/key',
             limit: lambda { |req|
               ApiKey.cached_meta(req.get_header('HTTP_X_API_KEY'))&.[](:rate_limit) || Float::INFINITY
             },
             period: 1.minute) do |req|
      raw_key = req.get_header('HTTP_X_API_KEY')
      next unless raw_key.present?
      next unless ApiKey.cached_meta(raw_key)&.[](:rate_limit)

      raw_key
    end

    # Ausstellen anonymer Website-Sitzungen (PublicSession), je Adresse.
    # `start_with?` wegen des `(.:format)` jeder Rails-Route, siehe den
    # Sekretariats-Code oben.
    #
    # Zwei Fenster: Die Minute fängt den Einlass einer vollen Halle ab, die
    # Stunde deckelt ein Skript, das laufend frische Sitzungen holt, um die
    # Grenze je Sitzung zu umgehen. Ohne den Stundentopf brächten 300 neue
    # Sitzungen pro Minute nach zehn Minuten 3000 parallele Töpfe.
    #
    # Die Grenzen stehen in Lambdas, weil PublicSession unter app/ liegt und
    # beim Laden dieses Initializers noch nicht autoloadbar ist.
    throttle('public-session/ip',
             limit: ->(_req) { ::PublicSession::ISSUE_LIMIT_PER_MINUTE },
             period: 1.minute) do |req|
      ::PublicSession.issuer_key(req.ip) if req.post? && req.path.start_with?('/api/v2/public_session')
    end

    throttle('public-session/ip/hour',
             limit: ->(_req) { ::PublicSession::ISSUE_LIMIT_PER_HOUR },
             period: 1.hour) do |req|
      ::PublicSession.issuer_key(req.ip) if req.post? && req.path.start_with?('/api/v2/public_session')
    end

    # Abrufe je anonymer Sitzung. Gezählt wird die Kennung aus dem signierten
    # Cookie, nicht die Adresse: In der Halle teilen sich alle Zuschauer eine
    # IP, und ein Topf je Adresse würde sie gegenseitig ausbremsen.
    #
    # Nicht gezählt wird, wer angemeldet ist oder einen gültigen Key schickt:
    # Der Controller prüft beides VOR der Sitzung, solche Requests laufen also
    # gar nicht über sie. Die Anmeldung wird dabei über die Signatur geprüft und
    # nicht nur über das Vorhandensein des Cookies. Sonst genügte ein
    # erfundenes `user_id`, um am Topf vorbeizukommen, während der Controller
    # den Request trotzdem über die Sitzung annimmt. Angemeldete zählt
    # stattdessen 'user/id' weiter unten.
    throttle('public-session/id',
             limit: ->(_req) { ::PublicSession::RATE_LIMIT_PER_MINUTE },
             period: 1.minute) do |req|
      session = ::PublicSession.verify(req.cookies[::PublicSession::COOKIE_NAME])
      next unless session
      next if ApiKey.cached_meta(req.get_header('HTTP_X_API_KEY'))
      next if ActionDispatch::Request.new(req.env).cookie_jar.signed[:user_id]

      session.id
    end

    # Obergrenze je Netz über ALLE anonymen Abrufe der API, egal mit wie vielen
    # Sitzungen oder ganz ohne. Die Töpfe oben zählen je Sitzung und begrenzen
    # das Ausstellen; zusammen ließen sie einer einzigen Adresse rechnerisch
    # Hunderttausende Abrufe pro Minute (Rechnung und Wert an
    # PublicSession::ANONYMOUS_LIMIT_PER_NETWORK_PER_MINUTE).
    #
    # Gezählt wird je Netz (IPv4-Adresse, IPv6 je /64), weil eine Sitzung
    # nichts kostet und die Adresse das Einzige ist, was ein Absender nicht
    # beliebig vervielfachen kann.
    #
    # Nicht hier gezählt wird, was einen eigenen Topf hat:
    #
    # - ein GÜLTIGER API-Key. Keys mit eigener Grenze zählt 'api/key' weiter
    #   unten, Keys ohne Grenze (Prerender, Lasttests, Partner nach
    #   Vereinbarung) sind bewusst unbegrenzt. Ein bloßer Header genügt nicht:
    #   Ein erfundener Key schaltete sonst diese Grenze ab, während der
    #   Controller den Request über die Sitzung annimmt.
    # - Angemeldete, über die SIGNATUR des user_id-Cookies (nicht dessen
    #   bloßes Vorhandensein), ein HMAC ohne Datenbankabfrage. Sie zählt
    #   'user/id' je Konto. Admins hinter einem Vereins-NAT bremsen so die
    #   Zuschauer derselben Adresse nicht aus und umgekehrt, und ein Konto
    #   bekommt trotzdem keinen unbegrenzten Zugang.
    # - Overlays (OVERLAY_PATH_PREFIX), gezählt in 'overlay/net' und
    #   'overlay/token'. Ein voller Liveticker in derselben Halle soll nicht
    #   mitten in der Übertragung die Anzeigetafel anhalten.
    # - ein GÜLTIGER Sekretariats-Token im Header, gezählt in
    #   'secretary/token'. Sonst bekäme das Tablet am Spieltisch 429 auf
    #   Spielberichtseinträge, sobald das Hallen-WLAN den Topf ausschöpft.
    # - Anmeldung und Einlösen des Sekretariats-Codes. Beide haben eigene,
    #   viel engere Töpfe je Netz; hier mitgezählt, könnte ein ausgeschöpfter
    #   Topf (auch absichtlich) jede Anmeldung in der Halle verhindern.
    #
    # Reihenfolge der Prüfungen nach Kosten: Pfad, Key (Cache), Cookie-Signatur,
    # zuletzt der Sekretariats-Token (Cache, sonst eine Abfrage).
    ANONYMOUS_THROTTLED_PATH = %r{\A/+api/+v2/}

    def self.anonymous_api_request?(req)
      return false unless req.path.match?(ANONYMOUS_THROTTLED_PATH)
      return false if req.path.start_with?(OVERLAY_PATH_PREFIX)
      return false if req.post? && (req.path.match?(LOGIN_PATH) || req.path.start_with?(SECRETARY_REDEEM_PATH))
      return false if ApiKey.cached_meta(req.get_header('HTTP_X_API_KEY'))
      return false if signed_user_id(req)

      true
    end

    def self.signed_user_id(req)
      ActionDispatch::Request.new(req.env).cookie_jar.signed[:user_id]
    end

    # Den Token liest nur der Header, wie ihn der Interceptor des Frontends
    # setzt. Ein Token im Query-String zählt als anonym; den Body anzufassen
    # verbietet sich hier (siehe 'overlay/token').
    def self.secretary_throttle_key(req)
      ::GameDaySecretaryLink.throttle_key_for(req.get_header('HTTP_X_SECRETARY_TOKEN'))
    end

    throttle('anonymous/net',
             limit: ->(_req) { ::PublicSession.anonymous_limit_per_network },
             period: 1.minute) do |req|
      next unless anonymous_api_request?(req)
      next if secretary_throttle_key(req)

      ::PublicSession.issuer_key(req.ip)
    end

    # Angemeldete, je Konto. Ohne diesen Topf wäre jedes gültig signierte
    # Cookie, auch das eines Vereins- oder Teammanagers oder eines
    # archivierten Kontos, ein Freibrief an allen Grenzen je Netz und je
    # Sitzung vorbei.
    #
    # 600 pro Minute, das Doppelte der Grenze je anonymer Sitzung: Die
    # Verwaltungsmasken laden beim Öffnen einzelne bis wenige Dutzend Abrufe,
    # die öffentlichen Seiten fragen im 30-Sekunden-Takt nach, auch mit
    # mehreren offenen Tabs bleibt ein Mensch weit darunter. Gezählt wird
    # bewusst überall, nicht nur unter /api/v2: Das Konto ist dasselbe.
    USER_LIMIT_PER_MINUTE = 600

    def self.user_limit_per_minute
      USER_LIMIT_PER_MINUTE
    end

    throttle('user/id', limit: ->(_req) { user_limit_per_minute }, period: 1.minute) do |req|
      signed_user_id(req)&.to_s
    end

    # Spielsekretariat ohne Konto, je gültigem Token (Digest, nicht Klartext,
    # damit der Token nicht als Cache-Schlüssel herumliegt). Ein Token gilt
    # hallenweit, also für mehrere Spieltische und Registerkarten zugleich;
    # ein Tisch mit Schusserfassung kommt in Spitzen auf ein paar Abrufe pro
    # Sekunde. 600 pro Minute trägt mehrere Tische.
    SECRETARY_TOKEN_LIMIT_PER_MINUTE = 600

    def self.secretary_token_limit_per_minute
      SECRETARY_TOKEN_LIMIT_PER_MINUTE
    end

    throttle('secretary/token', limit: ->(_req) { secretary_token_limit_per_minute }, period: 1.minute) do |req|
      next unless req.path.match?(ANONYMOUS_THROTTLED_PATH)

      secretary_throttle_key(req)
    end

    # Overlays je Netz. 'overlay/token' unten zählt je Token-Wert; mit
    # wechselnden, erfundenen Tokens liefe dort jeder Abruf in einen neuen
    # Topf, und jeder kostet im Controller eine Abfrage. Dieser Topf steht
    # davor und deckelt das je Absender.
    #
    # Rechnung: Ein Overlay fragt im Sekundentakt (overlay.js, 60 pro Minute),
    # das Bedienfeld alle zwei Sekunden (dock.js, 30), Tabelle und Torschützen
    # alle 30 Sekunden. Mit zwei, drei Overlay-Quellen in OBS kommt ein
    # Regie-Rechner auf gut 200 pro Minute. 1200 tragen also mehrere
    # Übertragungen aus derselben Halle samt zweitem Regie-Rechner.
    OVERLAY_LIMIT_PER_NETWORK_PER_MINUTE = 1200

    def self.overlay_limit_per_network
      OVERLAY_LIMIT_PER_NETWORK_PER_MINUTE
    end

    throttle('overlay/net', limit: ->(_req) { overlay_limit_per_network }, period: 1.minute) do |req|
      ::PublicSession.issuer_key(req.ip) if req.path.start_with?(OVERLAY_PATH_PREFIX)
    end

    # Grenze je Overlay-Token. Die Abrufe tragen keinen API-Key, fielen also
    # durch beide Töpfe oben hindurch.
    #
    # Rechnung: Overlay und Dock fragen im Sekundentakt, macht 120 pro Minute;
    # ein zweiter Regie-Rechner verdoppelt das. 300 lässt Luft für eine
    # zusätzliche Quelle und begrenzt zugleich, was ein weitergegebener Link
    # anrichten kann.
    #
    # Gezählt wird das Token, nicht die Adresse: In der Halle hängen alle
    # Rechner hinter derselben IP, und mehrere Übertragungen aus einem Verein
    # sollen sich nicht gegenseitig ausbremsen.
    throttle('overlay/token', limit: 300, period: 1.minute) do |req|
      next unless req.path.start_with?(OVERLAY_PATH_PREFIX)

      # Ausschließlich aus dem Query-String, nie aus `req.params`. Zwei Gründe:
      #
      # 1. `req.params` liest bei einem POST den Body. Rack::Attack sitzt
      #    unterhalb von ShowExceptions und außerhalb des Rettungsnetzes von
      #    ActionDispatch; ein zu großer Formular-Body endete dadurch in einem
      #    500 statt in einem sauberen 400.
      # 2. Bei `Content-Type: application/json` parst Rack den Body gar nicht.
      #    Das Token stünde dann nicht in `params`, der Block lieferte nil, und
      #    ausgerechnet der Schreibpfad bliebe ungedrosselt.
      #
      # Beide Clients hängen das Token an die URL, auch beim Schreiben.
      req.GET['token'].presence
    end

    # rack-attack übergibt dem Responder seit Version 6 ein Rack::Attack::Request
    # und nicht mehr das rohe env-Hash. Der Zugriff per env['...'] warf daher
    # NoMethodError und aus dem gedrosselten 429 wurde ein 500. Aufgefallen ist
    # das erst mit dem Test zum IP-Throttle oben: Der Key-Throttle hat in der
    # Praxis offenbar noch nie ausgelöst, sonst wäre es früher aufgeschlagen.
    self.throttled_responder = lambda do |request|
      match_data = request.env['rack.attack.match_data']
      now = match_data[:epoch_time]
      retry_after = match_data[:period] - (now % match_data[:period])

      body = { error: 'Rate limit überschritten. Bitte später erneut versuchen.' }
      # Das Frontend zeigt beim Login `message` an. Ein Hinweis auf „Passwort
      # vergessen“ hilft dem, der hier wegen eigener Vertipper landet.
      if request.env['rack.attack.matched'] == 'login/ip'
        body[:message] = 'Zu viele Anmeldeversuche von dieser Adresse. Bitte warte einige Minuten ' \
                         'oder setze dein Passwort über „Passwort vergessen“ zurück.'
      end

      [429,
       { 'Content-Type' => 'application/json', 'Retry-After' => retry_after.to_s },
       [body.to_json]]
    end
  end
end
