class SessionsController < ApplicationController
  skip_before_action :authenticate_user, only: %i[login logout lost_password forgot_username]
  skip_before_action :verify_authenticity_token, only: %i[login logout lost_password forgot_username]

  # Hinweis für Nutzer, die ihre E-Mail-Adresse ins Login-Feld tippen. Die
  # Entscheidung fällt rein syntaktisch am @ und ohne Datenbankzugriff, damit
  # sich daraus nicht ablesen lässt, welche Adressen im System existieren.
  EMAIL_LOGIN_HINT = 'Bitte melde dich mit deinem Benutzernamen an, nicht mit deiner E-Mail-Adresse.'.freeze

  # Wartezeit zwischen zwei Benutzernamen-Erinnerungen an dieselbe Adresse. Der
  # Endpunkt ist offen und verschickt Mail an eine frei wählbare Adresse; ohne
  # Bremse ließe sich damit ein fremdes Postfach zumüllen.
  #
  # Sie begrenzt bewusst nur pro Zieladresse. Das Gesamtvolumen begrenzt der
  # IP-Throttle 'mail-trigger/ip' in config/initializers/rack_attack.rb, beides
  # gehört zusammen.
  #
  # Getragen wird die Wartezeit vom Rails.cache. Auf Prod ist das seit der
  # Umstellung auf Puma-Worker ein geteilter Redis (siehe
  # config/environments/production.rb), die Bremse greift also
  # prozessuebergreifend und ueberdauert einen API-Deploy -- "up -d" erzeugt
  # einen laufenden Redis nicht neu. Nicht ueberdauern tut sie einen
  # Redis-Neustart oder einen Neustart des Servers: Der Container laeuft ohne
  # Persistenz. Und unter Speicherdruck kann ein Eintrag verdraengt werden,
  # denn allkeys-lru entscheidet nach Zugriffszeit und nicht nach Standzeit. Vorher lag sie im prozesslokalen
  # :memory_store: Mit mehreren Workern haette sich die erlaubte Menge lautlos
  # um deren Anzahl vervielfacht, und jeder Neustart haette die Wartezeit
  # zurueckgesetzt. Genau davor warnte dieser Kommentar frueher --
  # config/initializers/shared_cache_required.rb sorgt jetzt dafuer, dass die
  # Kombination gar nicht erst startet.
  FORGOT_USERNAME_INTERVAL = 5.minutes

  # Sperre je Benutzername (und Netz) gegen Passwortraten, siehe
  # LoginFailureCounter. Gleicher Text fuer beide Toepfe und fuer unbekannte
  # Namen.
  # Ohne feste Dauer: Die Netzgrenze sperrt 15 Minuten, die Namensgrenze bis zu
  # einer Stunde, und die Meldung soll beide nicht unterscheidbar machen.
  LOGIN_LOCKED_MESSAGE = 'Zu viele fehlgeschlagene Anmeldeversuche. Bitte warte eine Weile ' \
                         'oder setze dein Passwort über „Passwort vergessen“ zurück.'.freeze

  # POST /login
  def login
    username = params[:username].to_s.downcase
    password = params[:password]

    # Vor bcrypt zaehlen, nicht danach: siehe LoginFailureCounter.
    # `request.ip` und nicht `remote_ip`: dieselbe Quelle wie `req.ip` im
    # Rack::Attack-Topf 'login/ip', beide lesen allein X-Forwarded-For.
    # Das Konto nur fuer das Geraete-Cookie nachschlagen, ohne bcrypt; unbekannte
    # Namen gehen denselben Weg.
    device_nonce = LoginDevice.known_nonce(cookies.encrypted[LoginDevice::COOKIE], login_candidate(username))
    unless LoginFailureCounter.register_attempt(username, ip: request.ip, device_nonce:)
      return render json: { success: false, message: LOGIN_LOCKED_MESSAGE }, status: :too_many_requests
    end

    user = User.login(username, password)
    LoginFailureCounter.reset(username, ip: request.ip, device_nonce:) if user

    if user&.archived?
      render json: { success: false, message: 'Dieses Benutzerkonto wurde archiviert.' }, status: :unauthorized
    elsif user
      cookies.signed[:user_id] = session_cookie(user)
      remember_login_device(user)

      render json: { success: true, user: user.login_hash }
    elsif username.include?('@')
      render json: { success: false, message: EMAIL_LOGIN_HINT }, status: :unauthorized
    else
      render json: { success: false }, status: :unauthorized
    end
  end

  def logout
    cookies.delete :user_id
    render json: { success: true }, status: :ok
  end

  def lost_password
    cookies.delete :user_id

    # Ohne diesen Hinweis läuft eine eingetippte E-Mail-Adresse ins Leere: Die
    # Suche geht ausschließlich über den Benutzernamen, die Antwort ist aber
    # (bewusst) immer success, sodass niemand merkt, dass keine Mail rausgeht.
    if params[:username].to_s.include?('@')
      return render json: { success: false, message: EMAIL_LOGIN_HINT }, status: :unprocessable_entity
    end

    # Archivierte Konten erhalten keine Reset-Mail, ein Login ist ohnehin gesperrt.
    # Benutzername kleinschreibungsneutral suchen (wie beim Login), damit auch
    # Bestandsnamen mit Großbuchstaben eine Reset-Mail erhalten.
    user = User.where('LOWER(user_name) = ?', params[:username].to_s.downcase).first
    # Kurz nach dem letzten Versand keinen neuen Link ausstellen, sonst wird der
    # Link der ersten Mail ungültig (User#request_password_reset, atomar). Die
    # Antwort bleibt gleich, damit sie nichts über das Konto verrät.
    user.request_password_reset if user && !user.archived?

    render json: { success: true }, status: :ok
  end

  # POST /forgot_username
  # Schickt alle Benutzernamen, die an einer Adresse hängen, an diese Adresse.
  # Notwendig, weil die E-Mail-Adresse keine Login-Kennung ist: Wer nur seine
  # Adresse kennt, kommt sonst nicht einmal bis „Passwort vergessen“.
  #
  # Eine Adresse kann bewusst an mehreren Konten hängen (Vereins-Sammelpostfach,
  # Schiri- und Vereinsmanager-Konto derselben Person), deshalb listet die Mail
  # alle Namen auf statt nur den ersten.
  def forgot_username
    cookies.delete :user_id

    email = params[:email].to_s.strip.downcase
    unless email.match?(URI::MailTo::EMAIL_REGEXP)
      return render json: { success: false, message: 'Bitte gib eine gültige E-Mail-Adresse ein.' },
                    status: :unprocessable_entity
    end

    # Immer success, egal ob die Adresse existiert oder gerade die Wartezeit
    # greift – sonst wäre der Endpunkt ein Verzeichnis aller hinterlegten
    # Adressen. Aus demselben Grund ist auch kein 429 nach außen sichtbar.
    send_username_reminder(email) unless reminder_throttled?(email)

    render json: { success: true }, status: :ok
  end

  private

  def reminder_throttled?(email)
    cache_key = "forgot_username/#{Digest::SHA256.hexdigest(email)}"
    return true if Rails.cache.read(cache_key).present?

    Rails.cache.write(cache_key, true, expires_in: FORGOT_USERNAME_INTERVAL)
    false
  end

  def send_username_reminder(email)
    # Archivierte Konten bleiben außen vor, ihr Login ist ohnehin gesperrt.
    # Sind alle Konten der Adresse archiviert, geht gar keine Mail raus.
    #
    # Sortierung über LOWER, weil ein blankes ORDER BY der Collation folgt und
    # Bestandsnamen mit Großbuchstaben dann vor allen kleingeschriebenen landen.
    user_names = User.not_archived
                     .where('LOWER(email) = ?', email)
                     .order(Arel.sql('LOWER(user_name)'))
                     .pluck(:user_name)
    return if user_names.empty?

    UserMailer.forgot_username(email, user_names).deliver_later
  end

  def login_candidate(username)
    return nil if username.blank?

    User.where('LOWER(user_name) = ?', username).first
  end

  # Lax und nicht Strict: Frontend und API liegen auf derselben Site, ein Link
  # von aussen in die Verwaltung soll die Anmeldung aber behalten. `secure` nur
  # in production (das umfasst Staging), lokal laeuft die API ueber http.
  # Den Ablauf bettet Rails zusaetzlich in den signierten Wert ein, ein
  # aufbewahrtes Cookie verfaellt also auch serverseitig nach 7 Tagen.
  def session_cookie(user)
    { value: user.id, httponly: true, expires: 7.days,
      secure: Rails.env.production?, same_site: :lax }
  end

  # Siehe LoginDevice.
  def remember_login_device(user)
    cookies.encrypted[LoginDevice::COOKIE] = {
      value: LoginDevice.issue(cookies.encrypted[LoginDevice::COOKIE], user),
      httponly: true, secure: Rails.env.production?, same_site: :lax,
      expires: LoginDevice::TTL.from_now
    }
  end
end
