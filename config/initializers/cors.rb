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
             expose: %w[access-token expiry token-type uid client],
             methods: %i[get post put patch delete options head]
  end
end
