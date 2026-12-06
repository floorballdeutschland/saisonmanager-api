# Oeffentliche Kursseite: Angebot ohne Login, Anmeldung ohne Konto.
#
# Die Liste ist bewusst ohne API-Key erreichbar: Sie ist zum Einbetten auf den
# Verbandsseiten gedacht (statische Seite unter /kurse-einbettung/), enthaelt
# nur oeffentliche Angaben und keinen Online-Link. Gedrosselt wird ueber
# Rack::Attack.
#
# Anmeldung ohne Konto (RefereeCourseRegistrar mit confirm_email):
# - Der Bestaetigungslink geht immer an die eingegebene Adresse, und die Mail
#   enthaelt nur die eingegebenen Angaben.
# - Direkt dem Bestandsschiri zugeordnet wird nur, wenn Lizenznummer,
#   Geburtsdatum UND die eingegebene Adresse zum Schiri passen: Dann landet der
#   Link ohnehin in seinem Postfach. So kann niemand fremde Schiris anmelden.
# - Passen Lizenznummer und Geburtsdatum, die Adresse aber nicht, wird es wie
#   eine neue Person behandelt; der Schiri steht als Hinweis fuer die RSK an der
#   Anmeldung (needs_review). Zusaetzlich bekommt seine HINTERLEGTE Adresse
#   einen eigenen Link (RefereeCourseRegistrar#request_referee_claim, ohne
#   Angaben aus dem Formular). Nur sein Klick dort legt die Anmeldung auf sein
#   Profil (confirmed_existing, seine Stammdaten und Adresse):
#   - Bestaetigt nur die eingegebene Adresse, bleibt es eine Anmeldung ohne
#     Profil mit Hinweis fuer die RSK.
#   - Klickt nur der Schiri, gilt das als Bestaetigung der Anmeldung (sein
#     Postfach ist geprueft); der Link an die eingegebene Adresse verfaellt.
#   - Bestaetigt erst die eingegebene Adresse und klickt dann der Schiri, wird
#     die laufende Anmeldung zugeordnet; der Abmeldelink geht neu an ihn, der
#     alte verliert seine Wirkung.
#   Ist der Schiri fuer den Kurs schon angemeldet, geht kein Zuordnungslink raus.
# - Sonst ist es eine neue Person. Moegliche Bestandsschiris landen als Hinweis
#   fuer die RSK an der Anmeldung (RefereeIdentityMatcher).
# Antwort und Mail an die eingegebene Adresse sind in allen Faellen gleich,
# damit sich nicht abfragen laesst, ob eine Lizenznummer zu einem
# Geburtsdatum passt.
class PublicRefereeCoursesController < ApplicationController
  skip_before_action :authenticate_user

  CONSENT_VERSION = '2026-10'.freeze

  before_action :set_course, only: %i[show register]

  # GET /api/v2/public/referee_courses?state_association_id=&course_format=&course_type=
  def index
    return render json: { enabled: false, courses: [], state_associations: [] } unless Setting.referee_courses_enabled?

    courses = offers
    courses = filter_by_state_association(courses, params[:state_association_id].to_i) if
      params[:state_association_id].present?
    courses = courses.select { |c| c.format == params[:course_format] } if params[:course_format].present?
    courses = courses.select { |c| c.course_type == params[:course_type] } if params[:course_type].present?
    levels = RefereeLicenseLevel.where(id: courses.flat_map(&:license_level_ids)).index_by(&:id)

    render json: {
      enabled: true,
      consent_version: CONSENT_VERSION,
      state_associations: StateAssociation.where(id: offers.flat_map(&:managing_state_association_ids))
                                          .order(:name).map { |sa| { id: sa.id, name: sa.name } },
      courses: courses.map { |c| c.offer_hash(levels_by_id: levels) }
    }
  end

  # GET /api/v2/public/referee_courses/clubs
  # Vereinsauswahl fuer das Anmeldeformular: aktive Vereine, nur Name und LV.
  def clubs
    list = Club.where(deactivated_at: nil).order(:name)
    render json: list.map { |c| { id: c.id, name: c.name, state_association_id: c.state_association_id } }
  end

  # GET /api/v2/public/referee_courses/:id
  def show
    render json: @course.offer_hash.merge(consent_version: CONSENT_VERSION)
  end

  # POST /api/v2/public/referee_courses/:id/registrations
  def register
    input = params.require(:registration)
    unless ActiveModel::Type::Boolean.new.cast(input[:consent])
      return render json: { error: 'Bitte der Datenverarbeitung zustimmen' }, status: :unprocessable_entity
    end

    # Pflichtangaben pruefen, BEVOR nach der Lizenznummer gesucht wird: Die
    # Antwort darf nicht verraten, ob Nummer und Geburtsdatum zusammenpassen.
    input_error = submitted_input_error(input)
    return render json: { error: input_error }, status: :unprocessable_entity if input_error

    # Ebenso vor der Suche: Bei geschlossener Anmeldung bekaeme sonst nur ein
    # schon angemeldeter Schiri eine 201, alle anderen eine 422.
    closed = RefereeCourseRegistrar.new(@course).closed_reason
    return render json: { error: closed }, status: :unprocessable_entity if closed

    person = person_attrs(input)
    if person[:referee]
      # Schon angemeldet? Gleiche Antwort wie sonst, aber keine neue Zeile und
      # keine Mail.
      if @course.registrations.blocking.exists?(referee_id: person[:referee].id)
        return render json: { status: 'pending_email' }, status: :created
      end

      @course.registrations.where(referee_id: person[:referee].id, status: 'pending_email').destroy_all
    else
      replace_stale_pending(person)
    end

    attrs = person.merge(
      desired_license_level_id: input[:desired_license_level_id], remarks: input[:remarks],
      custom_answers: answers_param || {},
      consent_version: CONSENT_VERSION, consent_at: Time.current, consent_ip: request.remote_ip
    )
    registrar = RefereeCourseRegistrar.new(@course)
    result = registrar.register(attrs, source: 'public', confirm_email: true)
    return render json: { error: result.error }, status: :unprocessable_entity unless result.success?

    registrar.request_referee_claim(result.registration, @claim_referee) if @claim_referee

    render json: { status: 'pending_email' }, status: :created
  end

  private

  def offers
    @offers ||= RefereeCourse.upcoming_offers.where(public: true)
                             .includes(:state_association, :hosting_club, :fields).ordered
                             .to_a.select(&:process_enabled?)
  end

  # Ein LV sieht seine eigenen, gemeinsam mit ihm veranstaltete und bundesweite
  # Kurse. Unterverbaende zaehlen mit (Verbandsbaum).
  def filter_by_state_association(courses, sa_id)
    ids = StateAssociation.ids_under([sa_id]) | [sa_id]
    courses.select { |c| c.national? || c.managing_state_association_ids.intersect?(ids) }
  end

  def set_course
    @course = RefereeCourse.upcoming_offers.where(public: true).find_by(id: params[:id])
    return if @course&.process_enabled?

    render json: { error: 'Kurs nicht gefunden' }, status: :not_found
  end

  # Nur aus den eingegebenen Angaben, nie aus dem Bestand: gleiche Pruefung fuer
  # Bestandsschiris und neue Personen.
  def submitted_input_error(input)
    return 'Bitte Vor- und Nachnamen angeben' if input[:vorname].blank? || input[:nachname].blank?

    birth = parse_date(input[:geburtsdatum])
    return 'Bitte ein gültiges Geburtsdatum angeben' if birth.nil?
    return 'Bitte eine gültige E-Mail-Adresse angeben' unless input[:email].to_s.strip.match?(URI::MailTo::EMAIL_REGEXP)

    start = @course.starts_on || Time.zone.today
    age = start.year - birth.year - (start < birth + (start.year - birth.year).years ? 1 : 0)
    if age < RefereeCourseRegistrar::GUARDIAN_AGE &&
       (input[:guardian_name].blank? || !input[:guardian_email].to_s.strip.match?(URI::MailTo::EMAIL_REGEXP))
      return 'Für Personen unter 16 braucht es Name und E-Mail der Erziehungsberechtigten'
    end

    nil
  end

  # Eine liegengebliebene, nie bestaetigte Anmeldung derselben Person ersetzen.
  def replace_stale_pending(person)
    @course.registrations.where(status: 'pending_email', geburtsdatum: parse_date(person[:geburtsdatum]))
           .where('lower(email) = ? AND lower(vorname) = ?', person[:email].to_s.strip.downcase,
                  person[:vorname].to_s.strip.downcase)
           .destroy_all
  end

  def answers_param
    raw = params.dig(:registration, :custom_answers)
    return nil if raw.nil?

    raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
  end

  def person_attrs(input)
    base = {
      vorname: input[:vorname], nachname: input[:nachname], geburtsdatum: input[:geburtsdatum], email: input[:email],
      telefon: input[:telefon], club_id: input[:club_id].presence, billing_address: input[:club_id].present? ? nil : input[:billing_address],
      guardian_name: input[:guardian_name], guardian_email: input[:guardian_email],
      stated_lizenznummer: input[:lizenznummer].to_s.strip.presence
    }
    referee = known_referee(base[:stated_lizenznummer], base[:geburtsdatum])
    if referee && same_address?(referee.email, base[:email])
      return base.merge(referee: referee, identity_match: 'confirmed_existing',
                        user_id: User.where(referee_id: referee.id).pick(:id),
                        vorname: referee.vorname, nachname: referee.nachname, geburtsdatum: referee.geburtsdatum,
                        email: referee.email, club_id: base[:club_id] || referee.club_id,
                        billing_address: nil)
    end

    hints = RefereeIdentityMatcher.hints(vorname: base[:vorname], nachname: base[:nachname],
                                         geburtsdatum: parse_date(base[:geburtsdatum]), email: base[:email])
    # Nummer und Geburtsdatum passen, die Adresse nicht: nur als Hinweis, die
    # RSK ordnet zu. Die Anmeldung bleibt an der eingegebenen Adresse.
    if referee
      @claim_referee = referee
      hints = [RefereeIdentityMatcher.hint(referee)] + hints.reject { |h| h['id'] == referee.id }
      hints = hints.first(RefereeIdentityMatcher::HINT_LIMIT)
    end
    base.merge(identity_match: hints.any? ? 'needs_review' : 'new_person', match_candidates: hints)
  end

  def same_address?(stored, entered)
    stored.to_s.strip.casecmp?(entered.to_s.strip)
  end

  # Nur mit Lizenznummer, passendem Geburtsdatum und hinterlegter Adresse. Eine
  # nach einer Zusammenlegung aufgegebene Nummer fuehrt zum Master.
  def known_referee(lizenznummer, geburtsdatum)
    return nil if lizenznummer.blank? || !lizenznummer.match?(/\A\d+\z/)

    date = parse_date(geburtsdatum)
    return nil if date.nil?

    referee = Referee.canonical_for_lizenznummer(lizenznummer.to_i)
    return nil if referee.nil? || referee.geburtsdatum != date || referee.email.blank?

    referee
  end

  def parse_date(value)
    Date.iso8601(value.to_s)
  rescue Date::Error
    nil
  end
end
