require 'openssl'
require 'securerandom'
require 'date'

module Staging
  # Rechenregeln der Staging-Pseudonymisierung (siehe Staging::Pseudonymization).
  #
  # Alles ist über ein HMAC mit einem Zufalls-Salt abgeleitet, das je Lauf neu
  # entsteht und nirgends gespeichert wird. Dadurch gilt:
  #
  # - Derselbe echte Nachname ergibt innerhalb eines Laufs überall denselben
  #   Ersatznamen (Spielerprofil, Spielbericht-Schnappschuss, Schiri, Kurs).
  #   Geschwister bleiben Geschwister, Dublettenprüfungen finden auf Staging
  #   dieselben Treffer wie auf Prod.
  # - Dieselbe Person (Vorname, Nachname, Geburtsdatum) bekommt überall
  #   dasselbe neue Geburtsdatum. Das Jahr bleibt, damit Jahrgänge und
  #   Altersklassen stimmen.
  # - Ohne das Salt führt kein Weg vom Ersatz zurück zum echten Wert.
  class Pseudonymizer
    EMAIL_DOMAIN = 'staging.saisonmanager.de'.freeze

    # Stamm x Endung ergibt 50 x 16 = 800 mögliche Nachnamen.
    STEMS = %w[
      Ahl Bach Bern Bir Brand Brem Dorn Eber Eich Falk Feld Fels Gries Grün Hag
      Hein Hoh Holl Horn Kalt Kess Kirch Kron Lang Lau Lind Lohm Mar Mehr Mol
      Nord Ober Ost Pell Rau Ried Rosen Roth Sand Schön Sieb Stein Tann Thal Ul
      Wald Wend Wies Wolf Zell
    ].freeze
    SUFFIXES = %w[er mann berg feld hof bach dorf horst brink kamp wald hagen stedt meier ke ner].freeze

    UMLAUTS = { 'ä' => 'ae', 'ö' => 'oe', 'ü' => 'ue', 'ß' => 'ss' }.freeze

    def initialize(salt: SecureRandom.hex(32))
      @salt = salt
      @last_names = {}
    end

    # Ersatz für einen Nachnamen. Doppelnamen werden je Teil ersetzt
    # ("Müller-Lüdenscheidt" -> "Lindmann-Kessberg").
    def last_name(real)
      return real if real.blank?

      real.to_s.split('-', -1).map { |part| part.strip.empty? ? part : last_name_part(part.strip) }.join('-')
    end

    # Neues Geburtsdatum im selben Jahr. `identity` bestimmt, wer dasselbe Datum
    # bekommt (in der Regel Vorname und Nachname). Ein Wert, der sich nicht als
    # Datum lesen lässt, wird zu nil: Durchreichen hieße, ihn echt zu lassen.
    def birthdate(real, *identity)
      return real if real.blank?

      date = to_date(real)
      return nil if date.nil?

      days = Date.leap?(date.year) ? 366 : 365
      key = [*identity.map { |v| normalize(v) }, date.iso8601].join('|')
      Date.new(date.year, 1, 1) + (number('birthdate', key) % days)
    end

    # Mailadresse einer Person aus Vorname und Ersatz-Nachname. Das Kürzel aus
    # der echten Adresse hält Adressen eindeutig (zwei "Anna Lindmann" bleiben
    # unterscheidbar) und dieselbe echte Adresse ergibt dieselbe neue.
    def person_email(real, first_name, fake_last_name)
      return real if real.blank?

      local = [slug(first_name).presence || 'person', slug(fake_last_name).presence || 'x', short(real)].join('.')
      "#{local}@#{EMAIL_DOMAIN}"
    end

    # Mailadresse ohne Personenbezug, etwa für Vereins- und Teampostfächer.
    def generic_email(real, label)
      return real if real.blank?

      "#{label}.#{short(real)}@#{EMAIL_DOMAIN}"
    end

    # "Vorname Nachname" -> Vorname bleibt, alles danach wird ersetzt (auch ein
    # zweiter Nachname oder ein Zusatz wie "(Kassenwart)").
    def full_name(real)
      return real if real.blank?

      first, *rest = real.to_s.strip.split(/\s+/)
      return last_name(first) if rest.empty?

      [first, *rest.map { |t| last_name(t) }].join(' ')
    end

    # Vorname einer Angabe "Vorname Nachname" (für die Mailadresse).
    def first_token(real)
      real.to_s.strip.split(/\s+/).first
    end

    # Namensfelder in Freitextform, wie sie im Spielbericht stehen:
    #   "12345 Nachname, Vorname"  (referee1_string)
    #   "Nachname, Vorname"        (time_keeper_string, coach1_string)
    #   "Vorname Nachname / Vorname Nachname" (referee_names, Ansetzungstext)
    #   "Nachname, Vorname / Nachname, Vorname"
    def name_string(real)
      return real if real.blank?

      real.to_s.split(SEPARATOR).map do |part|
        part.match?(SEPARATOR_ONLY) || part.strip.empty? ? part : name_part(part)
      end.join
    end

    private

    SEPARATOR = %r{(\s*(?:/|;|&|\+|\bund\b)\s*)}
    SEPARATOR_ONLY = %r{\A\s*(?:/|;|&|\+|\bund\b)\s*\z}
    private_constant :SEPARATOR, :SEPARATOR_ONLY

    # Ein Name: "12345 Nachname, Vorname", "Nachname, Vorname" oder
    # "Vorname Nachname". Haben alle Teile zwischen den Kommas mindestens zwei
    # Wörter ("Max Müller, Hans Meier"), ist es eine Liste ganzer Namen.
    def name_part(part)
      segments = part.split(',')
      if segments.size > 1 && segments.all? { |seg| seg.sub(/\A\s*\d+\s+/, '').split.size >= 2 }
        return segments.map { |seg| seg.strip.empty? ? seg : seg.sub(/\S.*\S|\S/) { |n| full_name(n) } }.join(',')
      end

      m = part.match(/\A(\s*\d+\s+)?([^,]+),(.*)\z/m)
      return full_name(part) unless m

      "#{m[1]}#{last_name(m[2].strip)},#{m[3]}"
    end

    def last_name_part(part)
      @last_names[normalize(part)] ||= begin
        n = number('last_name', normalize(part))
        "#{STEMS[n % STEMS.size]}#{SUFFIXES[(n / STEMS.size) % SUFFIXES.size]}"
      end
    end

    def short(real)
      OpenSSL::HMAC.hexdigest('SHA256', @salt, "email:#{normalize(real)}")[0, 6]
    end

    def number(purpose, value)
      OpenSSL::HMAC.hexdigest('SHA256', @salt, "#{purpose}:#{value}")[0, 15].to_i(16)
    end

    def normalize(value)
      value.to_s.strip.unicode_normalize(:nfc).downcase
    end

    def slug(value)
      s = normalize(value).gsub(/[äöüß]/, UMLAUTS)
      I18n.transliterate(s).gsub(/[^a-z0-9]+/, '')
    end

    def to_date(value)
      case value
      when Date then value
      when /\A\d{1,2}\.\d{1,2}\.\d{4}/ then Date.strptime(value, '%d.%m.%Y')
      when String then Date.iso8601(value[0, 10])
      end
    rescue ArgumentError
      nil
    end
  end
end
