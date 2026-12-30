# Be sure to restart your server when you modify this file.

# Handle Cross-Origin Resource Sharing (CORS) in order to accept cross-origin AJAX requests.
# Read more: https://github.com/cyu/rack-cors

# Erlaubte Herkuenfte, je Umgebung. Als Modul und nicht als Literal im
# Middleware-Block, damit ein Test die Produktionsliste pruefen kann, ohne die
# Anwendung in production zu starten.
module CorsOrigins
  # saisonmanager.org ist raus: Die Domain leitet dauerhaft (301) auf .de um --
  # Stand 11.09.2026, nachgesehen in saisonmanager-docker,
  # nginx/config/saisonmanager.prod.conf (`server_name saisonmanager.org`).
  # Dort laeuft also keine Seite mehr, die als Herkunft auftreten koennte.
  # Wird der Redirect je zurueckgenommen, faellt das hier nicht auf: Kein Test
  # prueft eine fremde Konfiguration, der Browser meldet nur CORS.
  #
  # sr.floorball.de ist der externe Schiedsrichter-Lizenzcheck (user/referees/:id).
  PRODUCTION = %w[https://saisonmanager.de https://sr.floorball.de].freeze

  # Der lokale Angular-Dev-Server. In production hat er nichts verloren: Wegen
  # `credentials: true` duerfte sonst jede Seite, die auf einem Rechner unter
  # localhost:4200 laeuft, mit dem Anmeldecookie dieses Rechners Antworten lesen.
  LOCAL = %w[http://localhost:4200].freeze

  def self.for(env)
    env.to_s == 'production' ? PRODUCTION : PRODUCTION + LOCAL
  end
end

Rails.application.config.middleware.insert_before 0, Rack::Cors do
  allow do
    origins(*CorsOrigins.for(Rails.env))

    resource '*',
             headers: :any,
             credentials: true,
             # content-disposition: Dateiname beim Download (Zustimmung der
             # Person, #1063), sonst nur bei gleicher Herkunft lesbar.
             expose: %w[access-token expiry token-type uid client content-disposition],
             methods: %i[get post put patch delete options head]
  end

  # Lesende Overlay-Endpunkte fuer jede Herkunft (feedback#82). Vereine bauen
  # eigene Einblendungen, etwa auf ihrer Website oder als Browser-Quelle in
  # OBS/Streamlabs (dort lokal als Datei, Origin `null`). Ohne diesen Block
  # blockte der Browser die Antwort, obwohl das Token gueltig war.
  #
  # Unbedenklich, weil der Zugang allein am Token im Query-String haengt und
  # nicht an einem Cookie: Ohne `credentials` gibt der Browser einer fremden
  # Seite keine Antwort auf eine Anfrage mit Cookies heraus, und die
  # Overlay-Endpunkte lesen ohnehin keine. Eine fremde Seite liest also
  # nichts, was sie nicht mit dem Token auch per curl bekaeme.
  #
  # Nur GET. Vor dem Schreiben schuetzt das nicht allein: CORS sperrt nur das
  # LESEN einer Antwort, eine "einfache" Anfrage (Formular, text/plain) fuehrt
  # der Browser ohne Vorabcheck aus. Deshalb nimmt
  # PublicOverlayController#set_state nur JSON an; JSON verlangt den
  # Vorabcheck, und den verweigert dieser Block fuer POST.
  #
  # Steht NACH dem ersten Block: rack-cors nimmt den ersten passenden. Fuer
  # die eigenen Herkuenfte gilt also weiter der Block oben.
  allow do
    origins '*'

    resource '/api/v2/public/overlay/*',
             headers: :any,
             credentials: false,
             methods: %i[get options head]
  end
end
