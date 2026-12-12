require 'base64'
require 'erb'
require 'json'
require 'net/http'
require 'stringio'
require 'time'

require_relative 'errors'

module GraphMail
  # Delivery Method für ActionMailer: verschickt die fertige Mail als MIME über
  # `POST /users/{absender}/sendMail` (api#771).
  #
  # Warum MIME und nicht das JSON-Format: Die Mail verlässt Rails genau so, wie
  # ActionMailer sie gebaut hat, mit Message-ID, Anhängen, Kalenderdatei und
  # Kodierung. Im Handtest (Kommentare in api#771) sind Bcc, Anhänge bis 5 MB,
  # Umlaute, ICS-Anhänge und die Message-ID so unverändert angekommen.
  #
  # Ablauf und Fehlerbehandlung:
  #
  # | Schritt               | Fall                                         | Fehler          |
  # |-----------------------|----------------------------------------------|-----------------|
  # | Absender prüfen       | From ist nicht GRAPH_SENDER                  | PermanentError  |
  # | Token holen           | siehe GraphMail::Token                       | Transient/Perm. |
  # | Verbindung aufbauen   | Timeout, abgelehnt, DNS, TLS                 | TransientError  |
  # | Anfrage schreiben     | WriteTimeout oder Abriss vor dem letzten Byte| TransientError  |
  # | Antwort               | 2xx                                          | erfolgreich     |
  # | Antwort               | 401                                          | neues Token, einmal |
  # | Antwort               | 429, 503                                     | TransientError  |
  # | Antwort               | ReadTimeout, Abriss, 500, 502, 504, Sonstige | AmbiguousError  |
  # | Antwort               | jeder andere Fehler nach dem Absenden        | AmbiguousError  |
  # | Antwort               | übrige 4xx                                   | PermanentError  |
  #
  # TransientError wird hier gleich bis zu zweimal wiederholt, mit kurzer
  # Pause. Das ist gefahrlos, weil bei diesen Fehlern sicher nichts
  # verschickt wurde, und gibt auch den synchronen Versandwegen
  # (`deliver_now` in Cron-Läufen und im Request) eine Wiederholung. Was dann
  # noch scheitert, wiederholt bei `deliver_later` der RetryingMailDeliveryJob.
  #
  # PermanentError und AmbiguousError gehen sofort an Sentry, bevor sie
  # geworfen werden. Mehrere Cron-Dienste fangen Versandfehler ab und
  # schreiben sie nur ins Log; ein abgelaufenes Secret oder eine Mail mit
  # unklarer Zustellung bliebe dort sonst unbemerkt. Sentry meldet dasselbe
  # Fehlerobjekt nur einmal, ein späteres capture_exception (Job-Integration,
  # Rails.error.report) erzeugt also keine zweite Meldung.
  class Delivery
    GRAPH_HOST = 'graph.microsoft.com'.freeze

    OPEN_TIMEOUT = 10
    # Großzügig: Eine Mail mit 5-MB-Anhang ist als Anfrage gut 9 MB groß.
    WRITE_TIMEOUT = 60
    READ_TIMEOUT = 60

    # Versuche in der Delivery Method selbst, also höchstens zwei
    # Wiederholungen. Die Pause richtet sich nach Retry-After, aber höchstens
    # MAX_INLINE_WAIT Sekunden: Ein Request mit `deliver_now` wartet sonst zu
    # lange. Längere Drosselungen übernimmt der Job mit seinen Abständen.
    INLINE_ATTEMPTS = 3
    DEFAULT_INLINE_WAIT = 2
    MAX_INLINE_WAIT = 5

    # Fehler beim Verbindungsaufbau: Bis dahin ist nichts gesendet.
    CONNECT_ERRORS = [Timeout::Error, IOError, SystemCallError, SocketError, OpenSSL::SSL::SSLError].freeze

    # Fehler während der Anfrage. Ob sie vorübergehend oder unklar sind,
    # entscheidet, ob die Anfrage schon vollständig geschrieben war (siehe
    # #post): Bricht die Verbindung mitten im Hochladen ab, etwa bei einer
    # Mail mit großem Anhang, kann Graph nichts verarbeitet haben.
    REQUEST_ERRORS = [Timeout::Error, IOError, SystemCallError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse].freeze

    attr_accessor :settings

    def initialize(settings = {})
      @settings = settings.to_h.transform_keys(&:to_sym)
    end

    def deliver!(mail)
      sender = settings.fetch(:sender)
      check_sender!(mail, sender)
      payload = encode(mail)

      attempt = 0
      begin
        attempt += 1
        send_once(payload, mail, sender)
      rescue TransientError => e
        raise if attempt >= INLINE_ATTEMPTS

        pause([e.retry_after || DEFAULT_INLINE_WAIT, MAX_INLINE_WAIT].min)
        retry
      end
    rescue PermanentError, AmbiguousError => e
      report(e)
      raise
    end

    private

    # Graph sendet nur als das Postfach, für das die App berechtigt ist. Ein
    # anderer Absender (etwa aus einer gepflegten Mailvorlage) scheiterte bei
    # Graph mit einer wenig sprechenden 403. Hier ist die Ursache klar
    # benannt, und es geht keine Anfrage raus.
    def check_sender!(mail, sender)
      from = Array(mail.from).map { |address| address.to_s.downcase }
      return if from == [sender.downcase]

      raise PermanentError,
            "Absender #{from.join(', ').presence || '(leer)'} ist über Graph nicht erlaubt, nur #{sender}. " \
            "Absender in der Mailvorlage (#{mailer_label(mail)}) prüfen."
    end

    # Das Mail-Gem lässt Bcc beim Kodieren standardmäßig weg
    # (Mail::BccField#include_in_headers ist false). Graph liest die
    # Empfänger aber aus dem MIME, ohne den Header bekäme die Blindkopie an
    # die SBK nichts. Graph entfernt den Header vor der Zustellung, im
    # Handtest geprüft. Danach wird der Zustand zurückgesetzt, damit die
    # Mail für Observer und Log unverändert bleibt.
    def encode(mail)
      bcc = mail[:bcc]
      previous = bcc&.include_in_headers
      bcc.include_in_headers = true if bcc
      Base64.strict_encode64(mail.encoded)
    ensure
      bcc.include_in_headers = previous if bcc
    end

    def send_once(payload, mail, sender, renew_token: true)
      token = Token.fetch(settings)
      response = post(payload, token, mail, sender)
      code = response.code.to_i

      case code
      when 200..299
        response
      when 401
        Token.invalidate(settings, token)
        unless renew_token
          raise PermanentError, "Graph lehnt das Token ab (HTTP 401#{graph_error(response)}). Rechte der App prüfen."
        end

        send_once(payload, mail, sender, renew_token: false)
      when 429, 503
        raise TransientError.new("Graph drosselt oder ist überlastet (HTTP #{code})",
                                 retry_after: retry_after(response))
      when 400..499
        raise PermanentError, "Graph lehnt die Mail ab (HTTP #{code}#{graph_error(response)}, #{mailer_label(mail)})"
      else
        raise ambiguous(mail, sender, "HTTP #{code}#{graph_error(response)}")
      end
    end

    def post(payload, token, mail, sender)
      http = Net::HTTP.new(GRAPH_HOST, 443)
      http.use_ssl = true
      http.open_timeout = OPEN_TIMEOUT
      http.write_timeout = WRITE_TIMEOUT
      http.read_timeout = READ_TIMEOUT
      # Net::HTTP wiederholt POST ohnehin nicht, aber ausdrücklich ist besser.
      http.max_retries = 0

      begin
        http.start
      rescue *CONNECT_ERRORS => e
        raise TransientError, "Graph nicht erreichbar (#{e.class}: #{e.message})"
      end

      request = Net::HTTP::Post.new(
        "/v1.0/users/#{ERB::Util.url_encode(sender)}/sendMail",
        'Authorization' => "Bearer #{token}",
        'Content-Type' => 'text/plain',
        'Content-Length' => payload.bytesize.to_s
      )
      # Als Stream statt als String, damit sich nach einem Fehler sagen lässt,
      # ob die Anfrage vollständig hinausging: Net::HTTP liest den Stream
      # stückweise in die Verbindung. Ist er nicht bis zum Ende gelesen, fehlt
      # Graph ein Teil der Anfrage, und die Mail ist sicher nicht verschickt.
      body = StringIO.new(payload)
      request.body_stream = body

      begin
        http.request(request)
      rescue Net::WriteTimeout, Net::OpenTimeout => e
        # WriteTimeout: Ein Schreibvorgang kam nicht zu Ende, die Anfrage ist
        # also unvollständig. OpenTimeout: Net::HTTP hat die Verbindung neu
        # aufbauen wollen und keine bekommen, gesendet ist also nichts.
        raise TransientError, "Anfrage an Graph nicht vollständig gesendet (#{e.class})"
      rescue *REQUEST_ERRORS => e
        # Abriss, bevor das letzte Byte geschrieben war: sicher nicht verschickt.
        # Umgekehrt gilt ein Fehler beim letzten Stück als unklar, obwohl auch
        # dort die Anfrage noch unvollständig sein kann: lieber eine Mail zu
        # wenig als eine doppelt.
        raise TransientError, "Anfrage an Graph nicht vollständig gesendet (#{e.class})" unless body.eof?

        raise ambiguous(mail, sender, e.class.name)
      rescue StandardError => e
        # Alles Unerwartete, etwa ein Fehler beim Entpacken der Antwort. Nach
        # dem letzten Byte unklar, davor sicher nicht verschickt. Beides geht
        # als GraphMail-Fehler an Sentry und an die Aufrufer, die
        # Versandfehler abfangen, statt als roher Fehler durchzuschlagen.
        raise PermanentError, "Unerwarteter Fehler vor dem vollständigen Senden (#{e.class})" unless body.eof?

        raise ambiguous(mail, sender, e.class.name)
      end
    ensure
      begin
        http.finish if http&.started?
      rescue IOError
        nil
      end
    end

    def ambiguous(mail, sender, reason)
      AmbiguousError.new(
        "Zustellung unklar (#{reason}), nicht wiederholt, um keine Doppelzustellung zu riskieren. " \
        "In den Gesendeten Elementen von #{sender} nach Message-ID <#{mail.message_id}> suchen " \
        "(#{mailer_label(mail)})."
      )
    end

    # Sekunden aus Retry-After, als Zahl oder als HTTP-Datum. Für Outlook ist
    # der Header nicht dokumentiert; fehlt er, gilt DEFAULT_INLINE_WAIT.
    def retry_after(response)
      value = response['Retry-After'].to_s.strip
      return nil if value.empty?
      return value.to_i if value.match?(/\A\d+\z/)

      [(Time.httpdate(value) - Time.now).ceil, 0].max
    rescue ArgumentError
      nil
    end

    # Fehlercode und Meldung aus der Graph-Antwort. Mailadressen werden
    # unkenntlich gemacht, damit keine Empfänger in Sentry landen.
    def graph_error(response)
      error = JSON.parse(response.body.to_s)['error'] || {}
      code = error['code'].to_s
      message = error['message'].to_s.gsub(/[^\s<>"',;()]+@[^\s<>"',;()]+/, '[Adresse]')[0, 300]
      parts = [code, message].reject(&:empty?)
      parts.empty? ? '' : ": #{parts.join(' – ')}"
    rescue JSON::ParserError, TypeError, NoMethodError
      ''
    end

    def mailer_label(mail)
      klass = mail['X-Mailer-Class']&.value
      action = mail['X-Mailer-Action']&.value
      klass ? "#{klass}##{action}" : 'Mailer unbekannt'
    end

    def report(error)
      Rails.logger.error("GraphMail: #{error.class}: #{error.message}")
      Sentry.capture_exception(error) if defined?(Sentry) && Sentry.initialized?
    end

    # Eigene Methode, damit Tests die Pause überspringen können.
    def pause(seconds)
      sleep(seconds) if seconds.positive?
    end
  end
end
