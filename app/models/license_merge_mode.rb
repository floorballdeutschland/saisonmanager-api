# Eigener Modus für das Zusammenführen und Trennen von Spielerprofilen (api#1065,
# Vorarbeit zu #891).
#
# Während `merge_into!` und `unmerge_from!` laufen, schreiben beide Profile ihre
# Lizenzen als Ganzes neu, und die Dublette setzt alle Lizenzen auf „gelöscht“.
# Der Abgleich der Erst-/Zweitlizenz aus #891 darf darauf nicht reagieren: keine
# Mails, keine Auflösung eines Paars, keine Umwandlung an der Dublette. Er fragt
# deshalb `LicenseMergeMode.active?` ab.
#
# Eigene CurrentAttributes-Klasse statt `Current`: `Current` hält nur
# Zwischenspeicher eines Requests, dies ist ein Schalter mit Wirkung.
class LicenseMergeMode < ActiveSupport::CurrentAttributes
  attribute :active

  def self.run(&)
    set(active: true, &)
  end

  def self.active?
    active.present?
  end
end
