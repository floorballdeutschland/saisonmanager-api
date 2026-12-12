require 'json'
require 'net/http'
require 'uri'

require_relative 'errors'

module GraphMail
  # Zugriffstoken für Graph per Client Credentials.
  #
  # ActionMailer legt für jede Mail eine neue Instanz der Delivery Method an.
  # Der Cache liegt deshalb auf Klassenebene, geschützt durch einen Mutex: Der
  # Mail-Thread des RetryingMailDeliveryJob und die Puma-Threads mit
  # `deliver_now` senden gleichzeitig. Wer auf ein neues Token wartet, wartet
  # mit Absicht: Ohne Token könnte er ohnehin nicht senden, und so holt nur ein
  # Thread das Token statt fünf.
  #
  # Das Secret steht in keiner Fehlermeldung und keinem Log.
  class Token
    LOGIN_HOST = 'login.microsoftonline.com'.freeze
    SCOPE = 'https://graph.microsoft.com/.default'.freeze

    # So lange vor dem Ablauf wird das Token erneuert. Ein Token gilt rund
    # eine Stunde; mit dem Abstand läuft keine Anfrage mit einem Token los,
    # das unterwegs abläuft.
    REFRESH_MARGIN = 300

    OPEN_TIMEOUT = 10
    READ_TIMEOUT = 15
    WRITE_TIMEOUT = 15

    # Fehlercodes des Anmeldedienstes mit einem Hinweis, was zu tun ist.
    # Kommen bei einem dauerhaften Fehler in die Meldung, damit niemand die
    # Codes erst nachschlagen muss.
    HINTS = {
      7_000_222 => 'Client-Secret abgelaufen: neues Secret in Entra erzeugen, GRAPH_CLIENT_SECRET und GRAPH_SECRET_EXPIRES_ON eintragen',
      7_000_215 => 'Client-Secret ungültig: GRAPH_CLIENT_SECRET prüfen (Wert, nicht die Secret-ID)',
      700_016 => 'App nicht gefunden: GRAPH_CLIENT_ID und GRAPH_TENANT_ID prüfen',
      90_002 => 'Mandant nicht gefunden: GRAPH_TENANT_ID prüfen'
    }.freeze

    @mutex = Mutex.new
    @cache = {}

    class << self
      # Gültiges Token aus dem Cache oder frisch geholt.
      def fetch(settings)
        key = cache_key(settings)
        @mutex.synchronize do
          entry = @cache[key]
          return entry[:token] if entry && entry[:refresh_at] > now

          entry = request_token(settings)
          @cache[key] = entry
          entry[:token]
        end
      end

      # Verwirft das Token nach einem 401. Nur, wenn es noch das gecachte ist:
      # Hat ein anderer Thread inzwischen ein neues geholt, bleibt das stehen.
      def invalidate(settings, token)
        key = cache_key(settings)
        @mutex.synchronize do
          @cache.delete(key) if @cache[key] && @cache[key][:token] == token
        end
      end

      # Für Tests.
      def reset!
        @mutex.synchronize { @cache.clear }
      end

      private

      def cache_key(settings)
        [settings.fetch(:tenant_id), settings.fetch(:client_id)]
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def request_token(settings)
        uri = URI("https://#{LOGIN_HOST}/#{URI.encode_www_form_component(settings.fetch(:tenant_id))}/oauth2/v2.0/token")
        started = now
        response = post_form(uri, settings)
        handle(response, started)
      end

      def post_form(uri, settings)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = true
        http.open_timeout = OPEN_TIMEOUT
        http.read_timeout = READ_TIMEOUT
        http.write_timeout = WRITE_TIMEOUT
        http.max_retries = 0

        request = Net::HTTP::Post.new(uri)
        request.set_form_data(
          'client_id' => settings.fetch(:client_id),
          'client_secret' => settings.fetch(:client_secret),
          'scope' => SCOPE,
          'grant_type' => 'client_credentials'
        )
        http.start { |connection| connection.request(request) }
      rescue Timeout::Error, IOError, SystemCallError, SocketError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse => e
        # Beim Token kann keine Mail doppelt rausgehen, jeder Netzwerkfehler
        # ist also gefahrlos zu wiederholen.
        raise TransientError, "Graph-Anmeldung nicht erreichbar (#{e.class}: #{e.message})"
      end

      def handle(response, started)
        code = response.code.to_i
        body = parse(response.body)

        if code == 200 && body['access_token'].to_s != ''
          expires_in = body['expires_in'].to_i
          expires_in = 3599 if expires_in <= 0
          return { token: body['access_token'], refresh_at: started + [expires_in - REFRESH_MARGIN, 60].max }
        end

        if code == 429 || code >= 500
          raise TransientError, "Graph-Anmeldung vorübergehend gestört (HTTP #{code}#{describe(body)})"
        end

        raise PermanentError, "Graph-Anmeldung abgelehnt (HTTP #{code}#{describe(body)})"
      end

      # Nur Fehlerart und AADSTS-Nummern, nicht der Freitext: Der enthält
      # Zeitstempel und Trace-IDs, die jede Meldung in Sentry einzeln machen.
      def describe(body)
        error = body['error'].to_s
        codes = Array(body['error_codes']).map(&:to_i)
        parts = []
        parts << error unless error.empty?
        parts << codes.map { |c| "AADSTS#{c}" }.join(', ') if codes.any?
        hints = codes.filter_map { |c| HINTS[c] }
        parts << hints.join('; ') if hints.any?
        parts.empty? ? '' : ": #{parts.join(' – ')}"
      end

      def parse(raw)
        JSON.parse(raw.to_s)
      rescue JSON::ParserError
        {}
      end
    end
  end
end
