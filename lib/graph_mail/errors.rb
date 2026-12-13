# Fehlerklassen des Graph-Mailversands, siehe lib/graph_mail.rb.
module GraphMail
  # Basisklasse aller Versandfehler über Graph. Steht in
  # User::MAIL_TRANSPORT_ERRORS, damit synchrone Versandwege sie abfangen.
  class Error < StandardError; end

  # Sicher nicht verschickt, ein späterer Versuch kann gelingen: Graph oder
  # der Anmeldedienst nicht erreichbar, Drosselung (429), Dienst überlastet
  # (503). Wird wiederholt, erst kurz in der Delivery Method, dann vom
  # RetryingMailDeliveryJob.
  class TransientError < Error
    attr_reader :retry_after

    def initialize(message = nil, retry_after: nil)
      super(message)
      @retry_after = retry_after
    end
  end

  # Sicher nicht verschickt, ein weiterer Versuch scheitert genauso:
  # abgelaufenes oder falsches Secret, fehlendes Recht, abgelehnte Mail,
  # falscher Absender. Wird nicht wiederholt.
  class PermanentError < Error; end

  # Offen, ob die Mail verschickt wurde: Die Anfrage war vollständig
  # abgeschickt, die Antwort blieb aus oder war ein 500, 502 oder 504.
  # Wird NICHT wiederholt, sonst droht dieselbe Mail doppelt. Die Kopie in
  # den Gesendeten Elementen des Absenders zeigt, ob sie raus ist; die
  # Fehlermeldung nennt die Message-ID dafür.
  class AmbiguousError < Error; end

  # Unvollständige oder widersprüchliche Konfiguration beim Start.
  class ConfigurationError < StandardError; end
end
