# Mails rund um die Anmeldung zu Schiedsrichterkursen. Alle Vorlagen sind im
# EmailTemplateCatalog gefuehrt und in der Verwaltung editierbar.
#
# Empfaenger ist die angemeldete Person; ohne eigene Adresse (vom Verein
# angemeldet) die Erziehungsberechtigten, sonst das Konto, das angemeldet hat.
# Antworten gehen an die Kontaktadresse des Kurses.
class RefereeCourseMailer < ApplicationMailer
  def self.recipient(registration)
    registration.email.presence ||
      registration.guardian_email.presence ||
      registration.registered_by_user&.email.presence
  end

  # cancel_token: nur bei Anmeldungen ohne Konto, dann mit Abmeldelink.
  def registered(registration, cancel_token = nil)
    @cancel_link = "#{FrontendUrl.base}/kurs-anmeldung/abmelden/#{cancel_token}" if cancel_token
    course_mail(registration, waitlisted: registration.status == 'waitlisted')
  end

  # Oeffentliche Anmeldung: Adresse bestaetigen, erst danach gilt sie.
  def confirm_email(registration, raw_token)
    setup(registration)
    @link = "#{FrontendUrl.base}/kurs-anmeldung/bestaetigen/#{raw_token}"
    templated_mail(
      to: registration.email,
      subject: "Bitte Anmeldung bestätigen: #{@course.title}",
      default_reply_to: @course.contact_email.presence,
      placeholders: placeholders.merge(link: @link)
    )
  end

  # An die hinterlegte Adresse eines Schiris: Auf seine Lizenznummer liegt eine
  # oeffentliche Anmeldung mit einer anderen Adresse vor. Bewusst nur Kurs,
  # Termine, Lizenznummer und Eingangszeit: Name, Adresse und alles Weitere aus
  # dem Formular koennen von einer fremden Person stammen und gehoeren nicht an
  # den Schiri. Wer sich selbst angemeldet hat, erkennt die Anmeldung an Kurs
  # und Zeitpunkt.
  def referee_claim(registration, referee, raw_token)
    @course = registration.referee_course
    @first_name = referee.vorname
    @lizenznummer = referee.lizenznummer.to_s
    @submitted_at = registration.created_at.in_time_zone('Europe/Berlin').strftime('%d.%m.%Y %H:%M')
    # Ohne Online-Link: Die Anmeldung ist noch nicht bestaetigt.
    @sessions = Array(@course.sessions).map { |s| session_line(s.except('online_url')) }
    @link = "#{FrontendUrl.base}/kurs-anmeldung/zuordnen/#{raw_token}"
    templated_mail(
      to: referee.email,
      subject: "Kursanmeldung auf deine Lizenznummer: #{@course.title}",
      default_reply_to: @course.contact_email.presence,
      placeholders: { first_name: @first_name.to_s, course_title: @course.title, dates: @sessions.join("\n"),
                      lizenznummer: @lizenznummer, submitted_at: @submitted_at, link: @link }
    )
  end

  # Selbstanmeldung, die noch auf den zahlenden Verein wartet. Eigene Vorlage,
  # damit eine angepasste Bestaetigungsvorlage nie einen Platz zusagt.
  def awaiting_club(registration, cancel_token = nil)
    @cancel_link = "#{FrontendUrl.base}/kurs-anmeldung/abmelden/#{cancel_token}" if cancel_token
    setup(registration)
    @club = registration.billing_club || registration.club
    templated_mail(
      to: self.class.recipient(registration),
      subject: "Anmeldung eingegangen: #{@course.title}",
      default_reply_to: @course.contact_email.presence,
      placeholders: placeholders.merge(club: @club&.name.to_s)
    )
  end

  def promoted(registration)
    course_mail(registration)
  end

  def cancelled(registration)
    course_mail(registration)
  end

  def course_cancelled(registration)
    course_mail(registration)
  end

  # An den zahlenden Verein: Selbstanmeldung bestaetigen (Verbandseinstellung
  # course_club_confirmation_required).
  def club_confirmation_request(registration, recipients)
    setup(registration)
    @club = registration.billing_club
    @link = "#{FrontendUrl.base}/verein/schiri-kurse"
    @fee = registration.fee_cents && format('%.2f', registration.fee_cents / 100.0).tr('.', ',')
    templated_mail(
      to: recipients,
      subject: "Kursanmeldung bestätigen: #{@name}, #{@course.title}",
      default_reply_to: @course.contact_email.presence,
      placeholders: placeholders.merge(link: @link, club: @club&.name.to_s, fee: @fee.to_s)
    )
  end

  # An die Person: Der Verein uebernimmt die Kosten nicht.
  def club_declined(registration)
    setup(registration)
    @club = registration.billing_club
    @reason = registration.club_decline_reason
    templated_mail(
      to: self.class.recipient(registration),
      subject: "Anmeldung nicht bestätigt: #{@course.title}",
      default_reply_to: @course.contact_email.presence,
      placeholders: placeholders.merge(club: @club&.name.to_s, reason: @reason.to_s)
    )
  end

  # An die Erziehungsberechtigten: Einwilligung per Link. Erst danach ist die
  # Anmeldung eingeplant.
  def guardian_consent(registration, raw_token)
    setup(registration)
    @link = "#{FrontendUrl.base}/kurs-einwilligung/#{raw_token}"
    @guardian_name = registration.guardian_name
    templated_mail(
      to: registration.guardian_email,
      subject: "Einwilligung zur Anmeldung: #{@course.title}",
      default_reply_to: @course.contact_email.presence,
      placeholders: placeholders.merge(link: @link, guardian_name: @guardian_name.to_s)
    )
  end

  private

  def course_mail(registration, waitlisted: false)
    setup(registration)
    @waitlisted = waitlisted
    templated_mail(
      to: self.class.recipient(registration),
      subject: "#{subject_prefix}: #{@course.title}",
      default_reply_to: @course.contact_email.presence,
      placeholders: placeholders
    )
  end

  def setup(registration)
    @registration = registration
    @course = registration.referee_course
    @name = "#{registration.vorname} #{registration.nachname}"
    @first_name = registration.vorname
    @sessions = Array(@course.sessions).map { |s| session_line(s) }
    @online = Array(@course.sessions).any? { |s| s['online_url'].present? }
    @cancellation_deadline = @course.cancellation_deadline&.in_time_zone('Europe/Berlin')&.strftime('%d.%m.%Y %H:%M')
  end

  def subject_prefix
    {
      'registered' => registered_subject,
      'promoted' => 'Platz frei geworden',
      'cancelled' => 'Abmeldung bestätigt',
      'course_cancelled' => 'Kurs abgesagt'
    }.fetch(action_name, 'Schiedsrichterkurs')
  end

  def registered_subject
    @waitlisted ? 'Warteliste' : 'Anmeldung bestätigt'
  end

  def placeholders
    { first_name: @first_name.to_s, name: @name, course_title: @course.title,
      dates: @sessions.join("\n"), cancellation_deadline: @cancellation_deadline.to_s,
      cancel_link: @cancel_link.to_s }
  end

  # Ein Termin als Textzeile. Den Online-Link bekommen nur Angemeldete, also nur
  # in diesen Mails und nie auf der oeffentlichen Seite.
  def session_line(session)
    starts = Time.iso8601(session['starts_at'].to_s).in_time_zone('Europe/Berlin')
    line = starts.strftime('%d.%m.%Y %H:%M')
    if session['ends_at'].present?
      line += " bis #{Time.iso8601(session['ends_at'].to_s).in_time_zone('Europe/Berlin').strftime('%H:%M')}"
    end
    place = [session['location'].presence, session['online_url'].presence].compact.join(', ')
    place.present? ? "#{line}, #{place}" : line
  rescue ArgumentError
    session['starts_at'].to_s
  end
end
