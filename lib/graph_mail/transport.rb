require 'date'

require_relative 'errors'

module GraphMail
  # Auswahl des Versandwegs aus ENV. Wird in config/environments/production.rb
  # aufgerufen, ein Fehler dort verhindert den Start. Das ist Absicht: Eine
  # unvollständige Graph-Konfiguration soll beim Deploy auffallen und nicht
  # erst an der ersten Mail, die dann verloren ist.
  module Transport
    # Werte, ohne die :graph nicht startet. Ohne sie ginge keine einzige Mail
    # raus.
    #
    # GRAPH_SECRET_EXPIRES_ON gehört bewusst nicht dazu: Fehlt das Datum oder
    # ist es ungültig, funktioniert der Versand trotzdem. Ein Startabbruch
    # nähme dafür die ganze API vom Netz, etwa nach einem versehentlich
    # gelöschten Eintrag beim nächsten Neustart. Stattdessen steht der
    # Systemzustand auf gelb, und der tägliche Lauf schickt eine Warnmail
    # (SystemHealth::SecretCheck).
    REQUIRED_ENV = %w[GRAPH_TENANT_ID GRAPH_CLIENT_ID GRAPH_CLIENT_SECRET GRAPH_SENDER].freeze

    # Der eine Absender aller Mails. ApplicationMailer setzt ihn als From,
    # EmailTemplate lässt in Vorlagen nur ihn zu, und GRAPH_SENDER muss ihn
    # nennen: Die App darf nur als dieses Postfach senden, und die Delivery
    # Method lehnt jeden anderen Absender ab. Stünde in GRAPH_SENDER etwas
    # anderes, startete die API, und jede Mail scheiterte.
    SYSTEM_SENDER = 'system@saisonmanager.de'.freeze

    module_function

    # :smtp oder :graph.
    #
    # SMTP_ADDRESS gewinnt immer: Damit schickt Staging seine Mails an Mailpit,
    # auch wenn dort versehentlich MAIL_TRANSPORT=graph samt echten Zugangsdaten
    # steht. Staging darf nie echt versenden.
    #
    # Ohne MAIL_TRANSPORT bleibt alles wie vor der Umstellung (:smtp über
    # Office 365). Ein unbekannter Wert bricht ab, statt still auf SMTP zu
    # fallen.
    def delivery_method(env = ENV)
      return :smtp if present?(env['SMTP_ADDRESS'])

      case env['MAIL_TRANSPORT'].to_s.strip.downcase
      when '', 'smtp'
        :smtp
      when 'graph'
        validate!(env)
        if secret_expires_on(env).nil?
          warn '[GraphMail] GRAPH_SECRET_EXPIRES_ON fehlt oder ist kein Datum (JJJJ-MM-TT). ' \
               'Der Versand läuft, aber die Warnung vor dem Ablauf des Secrets ist aus.'
        end
        :graph
      else
        raise ConfigurationError,
              "MAIL_TRANSPORT=#{env['MAIL_TRANSPORT'].inspect} ist unbekannt. Erlaubt: leer, smtp oder graph."
      end
    end

    def validate!(env = ENV)
      missing = REQUIRED_ENV.reject { |key| present?(env[key]) }
      if missing.any?
        raise ConfigurationError,
              "MAIL_TRANSPORT=graph, aber es fehlen: #{missing.join(', ')}. Werte in die .env der API eintragen."
      end

      return if env['GRAPH_SENDER'].to_s.strip.casecmp?(SYSTEM_SENDER)

      raise ConfigurationError,
            "GRAPH_SENDER=#{env['GRAPH_SENDER'].to_s.strip.inspect} weicht vom Absender aller Mails ab. " \
            "Erlaubt ist nur #{SYSTEM_SENDER}."
    end

    # Einstellungen für die Delivery Method. Wird bei der Registrierung gelesen,
    # also einmal beim Start, wie die SMTP-Einstellungen auch.
    def settings(env = ENV)
      {
        tenant_id: env['GRAPH_TENANT_ID'].to_s.strip,
        client_id: env['GRAPH_CLIENT_ID'].to_s.strip,
        client_secret: env['GRAPH_CLIENT_SECRET'].to_s.strip,
        sender: env['GRAPH_SENDER'].to_s.strip
      }
    end

    # Ablaufdatum des Client-Secrets, für Systemzustand und Frühwarnung. Nil,
    # wenn nicht gesetzt oder kein gültiges Datum (der Start geht trotzdem
    # weiter, siehe REQUIRED_ENV).
    def secret_expires_on(env = ENV)
      value = env['GRAPH_SECRET_EXPIRES_ON'].to_s.strip
      return nil unless value.match?(/\A\d{4}-\d{2}-\d{2}\z/)

      Date.iso8601(value)
    rescue Date::Error
      nil
    end

    def present?(value)
      !value.to_s.strip.empty?
    end
  end
end
