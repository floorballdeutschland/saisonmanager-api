# frozen_string_literal: true

# Bekannte Geraete fuer die Anmeldesperre (#934, OWASP „device cookie").
#
# Die Namensgrenze (LoginFailureCounter) sperrt ein Konto ueberall. Wer Versuche
# aus fuenf Netzen schickt (fuenf IPv6-/64 sind billig), sperrte den Inhaber sonst
# bis zu eine Stunde aus, auch mit richtigem Passwort. Ein Browser, in dem sich der
# Inhaber schon erfolgreich angemeldet hat, ist deshalb von der Namensgrenze
# ausgenommen. Die Grenze je Netz gilt dort weiter.
#
# Damit eine Kopie des Cookies keinen Dauerfreibrief gibt:
# - je Ausgabe eine Zufalls-Nonce, also je Browser ein eigener Wert;
# - gebunden per HMAC an Konto-ID und Passwortstand: Ein neu gesetztes Passwort
#   (auch ueber „Passwort vergessen") entwertet alle bisherigen Cookies, ein neues
#   Konto mit demselben Namen erbt nichts;
# - Ablauf nach TTL serverseitig geprueft, nicht nur ueber `Expires`;
# - eigener Fehlversuchszaehler je Nonce: Nach FAIL_LIMIT Fehlversuchen gilt das
#   Cookie wieder als unbekannt, und die Namensgrenze greift;
# - verschluesselt, damit sich nicht ablesen laesst, welche Konten auf dem Geraet
#   angemeldet waren, und in Produktion nur ueber HTTPS.
class LoginDevice
  COOKIE = :sm_login_known
  TTL = 180.days
  MAX_ACCOUNTS = 10
  FAIL_LIMIT = 10
  FAIL_WINDOW = 1.hour

  class << self
    # Die Nonce eines gueltigen Eintrags fuer dieses Konto, sonst nil.
    def known_nonce(entries, user)
      return nil unless user

      entry = Array(entries).find { |e| e.is_a?(Hash) && e['u'] == user.id }
      return nil unless entry && entry['n'].present? && entry['t'].to_i > TTL.ago.to_i
      return nil unless ActiveSupport::SecurityUtils.secure_compare(entry['h'].to_s, mac(user, entry))

      entry['n']
    end

    # Die Eintraege nach einer gelungenen Anmeldung: ein frischer fuer dieses Konto,
    # die uebrigen bleiben, hoechstens MAX_ACCOUNTS.
    def issue(entries, user)
      entry = { 'u' => user.id, 'n' => SecureRandom.hex(16), 't' => Time.current.to_i }
      entry['h'] = mac(user, entry)
      others = Array(entries).select { |e| e.is_a?(Hash) && e['u'] != user.id }
      (others + [entry]).last(MAX_ACCOUNTS)
    end

    def failure_key(nonce)
      "login-failures/device/#{nonce}"
    end

    private

    def mac(user, entry)
      OpenSSL::HMAC.hexdigest('SHA256', secret,
                              "#{entry['u']}\n#{entry['n']}\n#{entry['t']}\n#{user.password_digest}")
    end

    def secret
      Rails.application.key_generator.generate_key('login-device', 32)
    end
  end
end
