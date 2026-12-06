# Anmelden, Abmelden und Nachruecken bei Schiedsrichterkursen, gemeinsam fuer
# Schiri-Portal, Vereinsanmeldung und (spaeter) das oeffentliche Formular. Die
# Verwaltung (Admin::RefereeCourseRegistrationsController) traegt weiter direkt
# ein, nutzt aber das Nachruecken.
#
# Regeln:
# - Anmelden nur, solange der Kurs veroeffentlicht ist, die Anmeldung im System
#   laeuft und das Fenster offen ist (registration_opens_at bis
#   registration_deadline).
# - Mindestalter am ersten Kurstag (RefereeCourseRegistration#age_at_course).
# - Unter GUARDIAN_AGE braucht eine neue Person (ohne Schiri-Datensatz) die
#   Einwilligung der Erziehungsberechtigten: Die Anmeldung steht auf
#   `pending_guardian`, haelt keinen Platz und wird erst mit der Bestaetigung
#   eingeplant. Bestandsschiris sind ueber ihren Verein schon im System.
# - Ist der Kurs voll, landet die Anmeldung auf der Warteliste. Wird ein Platz
#   frei, rueckt die aelteste Wartelisten-Anmeldung nach (#promote_waitlist).
class RefereeCourseRegistrar
  GUARDIAN_AGE = 16
  GUARDIAN_TOKEN_VALIDITY = 14.days
  # Oeffentliche Anmeldung: so lange gilt der Bestaetigungslink.
  EMAIL_TOKEN_VALIDITY = 3.days
  # So lange gilt der Link an die hinterlegte Adresse eines Schiris, mit dem er
  # eine oeffentliche Anmeldung seinem Profil zuordnet (#request_referee_claim).
  CLAIM_TOKEN_VALIDITY = 7.days
  # Anmeldungen, die ein Schiri noch uebernehmen kann.
  CLAIMABLE_STATUSES = %w[pending_email pending_guardian pending_club registered waitlisted].freeze
  INVALID_LINK = 'Der Link ist ungültig oder abgelaufen'.freeze

  Error = Class.new(StandardError)

  # Kurse, fuer die eine Anmeldung noch bestaetigt werden kann.
  OPEN_COURSE_STATUSES = %w[published registration_closed].freeze
  NOT_PENDING_CLUB = 'Diese Anmeldung wartet nicht auf den Verein'.freeze

  Result = Struct.new(:registration, :error, :guardian_token, keyword_init: true) do
    def success?
      error.nil?
    end
  end

  def initialize(course)
    @course = course
  end

  # Ob gerade angemeldet werden kann; nil oder der Grund.
  def closed_reason(now: Time.current)
    return 'Für diesen Kurs gibt es keine Anmeldung im System' if @course.registration_mode != 'open'
    return 'Die Anmeldung ist nicht geöffnet' unless @course.status == 'published'
    if @course.registration_opens_at && now < @course.registration_opens_at
      return "Die Anmeldung beginnt erst am #{@course.registration_opens_at.in_time_zone('Europe/Berlin').strftime('%d.%m.%Y %H:%M')}"
    end
    return 'Der Anmeldeschluss ist vorbei' if @course.registration_deadline && now > @course.registration_deadline

    nil
  end

  # attrs: Personendaten und Antworten (siehe RefereeCourseRegistration).
  # source: 'portal', 'club' oder 'public'.
  # confirm_email: Die Anmeldung gilt erst nach Klick auf den Link in der
  # Bestaetigungsmail (oeffentliches Formular). Bis dahin haelt sie keinen
  # Platz; geprueft wird alles Uebrige trotzdem sofort.
  def register(attrs, source:, registered_by: nil, confirm_email: false)
    reason = closed_reason
    return Result.new(error: reason) if reason

    registration = nil
    guardian_token = nil
    email_token = nil
    RefereeCourse.transaction do
      # Sperre auf dem Kurs: Zwei gleichzeitige Anmeldungen duerfen nicht beide
      # den letzten Platz bekommen.
      @course.lock!
      registration = @course.registrations.new(attrs.merge(source: source, registered_by_user: registered_by))
      error = age_error(registration)
      raise Error, error if error

      if confirm_email
        raise Error, 'Bitte eine E-Mail-Adresse angeben' if registration.email.blank?
        if needs_guardian?(registration) && (registration.guardian_name.blank? || registration.guardian_email.blank?)
          raise Error, 'Für Personen unter 16 braucht es Name und E-Mail der Erziehungsberechtigten'
        end

        email_token = SecureRandom.urlsafe_base64(32)
        registration.assign_attributes(status: 'pending_email',
                                       email_confirmation_token_digest: digest(email_token),
                                       email_confirmation_expires_at: Time.current + EMAIL_TOKEN_VALIDITY)
      elsif needs_guardian?(registration)
        raise Error, 'Für Personen unter 16 braucht es Name und E-Mail der Erziehungsberechtigten' if
          registration.guardian_name.blank? || registration.guardian_email.blank?

        guardian_token = SecureRandom.urlsafe_base64(32)
        registration.assign_attributes(status: 'pending_guardian',
                                       guardian_token_digest: digest(guardian_token),
                                       guardian_token_expires_at: guardian_token_expiry)
      else
        registration.status = placement_status(registration)
      end
      registration.save!
    end
    if email_token
      RefereeCourseMailer.confirm_email(registration, email_token).deliver_later
    else
      notify_registered(registration, guardian_token)
    end
    Result.new(registration: registration, guardian_token: guardian_token)
  rescue Error => e
    Result.new(error: e.message)
  rescue ActiveRecord::RecordInvalid => e
    Result.new(error: e.record.errors.full_messages.to_sentence)
  end

  # Abmeldung durch die Person selbst oder ihren Verein. Nach der Abmeldefrist
  # geht es weiter, die Gebuehr bleibt aber faellig (late_cancellation?).
  def cancel(registration, by_organizer: false)
    return Result.new(error: 'Die Anmeldung ist bereits abgemeldet') if registration.cancelled?
    return Result.new(error: 'Der Kurs hat schon stattgefunden') unless @course.editable? && @course.status != 'held'

    was_seated = RefereeCourseRegistration::SEAT_STATUSES.include?(registration.status)
    registration.skip_required_answers = true
    registration.update!(status: by_organizer ? 'cancelled_by_organizer' : 'cancelled_by_participant',
                         cancelled_at: Time.current, guardian_token_digest: nil, held_seat_at_cancel: was_seated)
    RefereeCourseMailer.cancelled(registration).deliver_later if RefereeCourseMailer.recipient(registration)
    promote_waitlist if was_seated
    Result.new(registration: registration)
  end

  # Bestaetigung der E-Mail-Adresse (oeffentliche Anmeldung). Unter 16 folgt
  # danach die Einwilligung der Erziehungsberechtigten, sonst wird eingeplant.
  def self.confirm_email(raw_token)
    registration = find_pending(raw_token, status: 'pending_email', digest_column: :email_confirmation_token_digest,
                                           expiry_column: :email_confirmation_expires_at)
    return Result.new(error: 'Der Link ist ungültig oder abgelaufen') if registration.nil?

    registrar = new(registration.referee_course)
    guardian_token = nil
    duplicate = false
    RefereeCourse.transaction do
      registration.referee_course.lock!
      # Zwischen Laden und Sperre kann die Zeile anders bestaetigt oder einem
      # Schiri zugeordnet worden sein (#claim_for_referee): neu lesen und pruefen.
      registration.lock!
      if registration.status != 'pending_email' || registration.email_confirmation_token_digest.blank?
        raise Error, 'Der Link ist ungültig oder abgelaufen'
      end

      registration.skip_required_answers = true
      attrs = { email_confirmed_at: Time.current, email_confirmation_token_digest: nil }
      if registrar.needs_guardian?(registration)
        guardian_token = SecureRandom.urlsafe_base64(32)
        attrs.merge!(status: 'pending_guardian', guardian_token_digest: Digest::SHA256.hexdigest(guardian_token),
                     guardian_token_expires_at: Time.current + GUARDIAN_TOKEN_VALIDITY)
      else
        attrs[:status] = registrar.placement_status(registration)
      end
      # Inzwischen anders angemeldet (Portal, Verein, zweites Formular)? Dann
      # ist diese Zeile ueberfluessig.
      duplicate = registration.same_person_scope.blocking.exists?
      registration.update!(attrs) unless duplicate
    end
    if duplicate
      registration.destroy!
      return Result.new(error: 'Diese Person ist für den Kurs bereits angemeldet')
    end

    registrar.notify_registered(registration, guardian_token)
    Result.new(registration: registration)
  rescue Error => e
    Result.new(error: e.message)
  end

  # Oeffentliche Anmeldung mit Lizenznummer und Geburtsdatum eines Schiris, aber
  # einer anderen als der hinterlegten Adresse: Die hinterlegte Adresse bekommt
  # einen Link, mit dem der Schiri die Anmeldung seinem Profil zuordnet. Ist er
  # fuer den Kurs schon angemeldet, gibt es nichts zuzuordnen und keine Mail.
  def request_referee_claim(registration, referee)
    return if referee.email.blank?
    return if @course.registrations.blocking.where(referee_id: referee.id).exists?

    raw = SecureRandom.urlsafe_base64(32)
    registration.update_columns(referee_claim_token_digest: digest(raw), referee_claim_referee_id: referee.id,
                                referee_claim_expires_at: Time.current + CLAIM_TOKEN_VALIDITY)
    RefereeCourseMailer.referee_claim(registration, referee, raw).deliver_later
  rescue StandardError => e
    Rails.logger.warn("RefereeCourseRegistrar: Zuordnungsmail fuer Anmeldung #{registration.id} fehlgeschlagen: " \
                      "#{e.message}")
  end

  def self.find_by_claim_token(raw_token)
    return nil if raw_token.blank?

    RefereeCourseRegistration.where(status: CLAIMABLE_STATUSES, referee_id: nil)
                             .where('referee_course_registrations.referee_claim_expires_at > ?', Time.current)
                             .joins(:referee_course)
                             .where(referee_courses: { status: OPEN_COURSE_STATUSES })
                             .find_by(referee_claim_token_digest: Digest::SHA256.hexdigest(raw_token))
  end

  # Der Schiri bestaetigt ueber seine hinterlegte Adresse: Die Anmeldung kommt
  # auf sein Profil, mit seinen Stammdaten und seiner Adresse, wie bei einer
  # direkten Zuordnung. Wartete sie noch auf die Bestaetigung der eingegebenen
  # Adresse (oder der Erziehungsberechtigten), gilt sein Klick als Bestaetigung,
  # denn er kommt aus seinem eigenen Postfach. Der Link an die eingegebene
  # Adresse und ein dorthin geschickter Abmeldelink verlieren damit ihre
  # Wirkung; den neuen Abmeldelink bekommt die hinterlegte Adresse.
  def self.claim_for_referee(raw_token)
    registration = find_by_claim_token(raw_token)
    return Result.new(error: INVALID_LINK) if registration.nil?

    referee = Referee.find_by(id: registration.referee_claim_referee_id, merged_into_id: nil)
    return Result.new(error: INVALID_LINK) if referee.nil? || referee.email.blank?

    registrar = new(registration.referee_course)
    replaced = false
    held_seat = false
    RefereeCourse.transaction do
      registration.referee_course.lock!
      registration.lock!
      raise Error, INVALID_LINK unless registration.referee_id.nil? && CLAIMABLE_STATUSES.include?(registration.status)
      if registration.referee_course.registrations.blocking.where(referee_id: referee.id).exists?
        raise Error, 'Für diesen Kurs liegt schon eine Anmeldung von dir vor'
      end

      held_seat = RefereeCourseRegistration::SEAT_STATUSES.include?(registration.status)
      replaced = registrar.assign_claim(registration, referee)
      registration.save!
    end
    replaced ? registrar.notify_registered(registration, nil) : registrar.notify_claimed(registration)
    registrar.promote_waitlist if held_seat && !RefereeCourseRegistration::SEAT_STATUSES.include?(registration.status)
    Result.new(registration: registration)
  rescue Error => e
    Result.new(error: e.message)
  rescue ActiveRecord::RecordNotUnique
    Result.new(error: 'Für diesen Kurs liegt schon eine Anmeldung von dir vor')
  end

  # Nach der Zuordnung einer schon laufenden Anmeldung: Bestaetigung samt neuem
  # Abmeldelink an die hinterlegte Adresse.
  def notify_claimed(registration)
    cancel_token = issue_cancel_token(registration)
    if registration.status == 'pending_club'
      RefereeCourseMailer.awaiting_club(registration, cancel_token).deliver_later
    else
      RefereeCourseMailer.registered(registration, cancel_token).deliver_later
    end
  rescue StandardError => e
    Rails.logger.warn("RefereeCourseRegistrar: Mail fuer Anmeldung #{registration.id} fehlgeschlagen: #{e.message}")
  end

  # Uebernimmt Profil, Stammdaten, Adresse und Verein des Schiris (wie
  # confirmed_existing). Was aus dem Formular nur die anmeldende Person
  # betrifft und ungeprueft ist, faellt weg: Telefon, Erziehungsberechtigte,
  # Rechnungsadresse und der eingegebene Verein (zahlen soll der Verein des
  # Schiris). Bemerkung, Antworten und gewuenschte Stufe bleiben; die zeigt der
  # Zuordnungslink vor dem Klick an (PublicCourseRegistrationsController).
  # Liefert true, wenn die Anmeldung neu eingeplant wurde (dann volle
  # Benachrichtigung wie nach einer Bestaetigung).
  def assign_claim(registration, referee)
    club_changed = registration.billing_club_id != referee.club_id
    registration.skip_required_answers = true
    registration.assign_attributes(
      referee: referee, user_id: User.where(referee_id: referee.id).pick(:id), identity_match: 'confirmed_existing',
      match_candidates: [], vorname: referee.vorname, nachname: referee.nachname, geburtsdatum: referee.geburtsdatum,
      email: referee.email, club_id: referee.club_id, billing_club_id: referee.club_id, billing_address: nil,
      telefon: nil, guardian_name: nil, guardian_email: nil, cancel_token_digest: nil,
      referee_claim_token_digest: nil, referee_claimed_at: Time.current
    )
    registration.assign_attributes(club_confirmed_at: nil, club_confirmed_by_user_id: nil) if club_changed

    if %w[pending_email pending_guardian pending_club].include?(registration.status)
      registration.assign_attributes(email_confirmed_at: registration.email_confirmed_at || Time.current,
                                     email_confirmation_token_digest: nil, guardian_token_digest: nil)
      registration.status = placement_status(registration)
    elsif club_changed && club_confirmation_required?(registration)
      # Schon eingeplant, aber ein anderer Verein zahlt jetzt und muss
      # bestaetigen: Die Anmeldung wartet wieder auf ihn.
      registration.status = 'pending_club'
    else
      return false
    end
    true
  end

  # Abmeldung ueber den Link aus der Bestaetigungsmail (Anmeldung ohne Konto).
  def self.cancel_by_token(raw_token)
    registration = find_by_cancel_token(raw_token)
    return Result.new(error: 'Der Link ist ungültig') if registration.nil?

    new(registration.referee_course).cancel(registration)
  end

  def self.find_by_cancel_token(raw_token)
    return nil if raw_token.blank?

    RefereeCourseRegistration.active.find_by(cancel_token_digest: Digest::SHA256.hexdigest(raw_token))
  end

  def self.find_pending(raw_token, status:, digest_column:, expiry_column:)
    return nil if raw_token.blank?

    # Nur fuer Kurse, die noch bevorstehen: Nach Absage oder Durchfuehrung darf
    # ein alter Link (E-Mail oder Eltern) niemanden mehr einplanen.
    RefereeCourseRegistration.where(status: status)
                             .where("referee_course_registrations.#{expiry_column} IS NULL OR " \
                                    "referee_course_registrations.#{expiry_column} > ?", Time.current)
                             .joins(:referee_course)
                             .where(referee_courses: { status: OPEN_COURSE_STATUSES })
                             .find_by(digest_column => Digest::SHA256.hexdigest(raw_token))
  end

  # Einwilligung der Erziehungsberechtigten. Danach regulaer einplanen.
  def self.confirm_guardian(raw_token)
    registration = find_by_guardian_token(raw_token)
    return Result.new(error: 'Der Link ist ungültig oder abgelaufen') if registration.nil?

    registrar = new(registration.referee_course)
    RefereeCourse.transaction do
      registration.referee_course.lock!
      registration.skip_required_answers = true
      registration.update!(status: registrar.placement_status(registration),
                           guardian_confirmed_at: Time.current,
                           guardian_token_digest: nil)
    end
    registrar.notify_registered(registration, nil)
    Result.new(registration: registration)
  end

  # Nur fuer Kurse, die noch bevorstehen: Nach einer Absage oder Durchfuehrung
  # darf ein alter Link niemanden mehr einplanen.
  def self.find_by_guardian_token(raw_token)
    find_pending(raw_token, status: 'pending_guardian', digest_column: :guardian_token_digest,
                            expiry_column: :guardian_token_expires_at)
  end

  # Freie Plaetze an die Warteliste vergeben, aelteste Anmeldung zuerst. Laeuft
  # nach jeder Abmeldung und wenn die Verwaltung die Hoechstzahl anhebt oder
  # einen Status aendert. Nur fuer Kurse, die noch bevorstehen.
  def promote_waitlist
    return [] unless %w[published registration_closed].include?(@course.status)

    promoted = []
    RefereeCourse.transaction do
      @course.lock!
      while seat_available?
        next_up = @course.registrations.where(status: 'waitlisted').order(:created_at, :id).first
        break if next_up.nil?

        next_up.skip_required_answers = true
        next_up.update!(status: 'registered')
        promoted << next_up
      end
    end
    promoted.each { |r| RefereeCourseMailer.promoted(r).deliver_later if RefereeCourseMailer.recipient(r) }
    promoted
  end

  def seat_available?
    @course.max_participants.nil? || @course.registrations.seated.count < @course.max_participants
  end

  # Anmeldungen ohne Konto (oeffentlich) bekommen mit der Bestaetigung einen
  # Abmeldelink; Portal und Verein melden in ihrer Ansicht ab.
  # Wohin eine bestaetigte Anmeldung kommt: zur Bestaetigung an den zahlenden
  # Verein (Verbandseinstellung), sonst auf einen Platz oder die Warteliste.
  def placement_status(registration)
    return 'pending_club' if club_confirmation_required?(registration)

    seat_available? ? 'registered' : 'waitlisted'
  end

  # Selbstanmeldungen (Portal, oeffentlich), bei denen ein Verein zahlt, muss
  # dieser Verein bestaetigen, wenn der Landesverband des Kurses das so
  # eingestellt hat (bundesweite Kurse: der LV des Vereins). Meldet der Verein
  # selbst an oder traegt die RSK ein, entfaellt der Schritt.
  def club_confirmation_required?(registration)
    return false unless %w[portal public].include?(registration.source)

    # Vor dem ersten Speichern ist billing_club noch nicht aus club abgeleitet
    # (before_validation), daher der Rueckfall.
    club = registration.billing_club || registration.club
    return false if club.nil?

    sa = @course.state_association || club.state_association
    sa&.effective_course_club_confirmation_required.present?
  end

  # Der zahlende Verein bestaetigt: jetzt auf einen Platz oder die Warteliste.
  # Nur solange der Kurs bevorsteht. Kurs und Anmeldung werden gesperrt und der
  # Status danach erneut geprueft: Ein Doppelklick oder zwei Vereinsmanager
  # setzten die Person sonst beim zweiten Mal auf die Warteliste, und eine
  # inzwischen abgemeldete oder abgelehnte Anmeldung kaeme zurueck.
  def confirm_club(registration, user:)
    error = club_decision_error(registration)
    return Result.new(error: error) if error

    RefereeCourse.transaction do
      @course.lock!
      registration.lock!
      raise Error, NOT_PENDING_CLUB unless registration.status == 'pending_club'

      registration.skip_required_answers = true
      registration.update!(status: seat_available? ? 'registered' : 'waitlisted',
                           club_confirmed_at: Time.current, club_confirmed_by_user: user)
    end
    notify_registered(registration, nil)
    Result.new(registration: registration)
  rescue Error => e
    Result.new(error: e.message)
  end

  # Der Verein lehnt ab (zahlt nicht). Die Person erfaehrt es mit Grund und
  # wendet sich bei Bedarf an die Kursverantwortlichen; eine Selbstzahler-
  # Anmeldung gibt es nicht (Entscheidung 11.10.).
  def decline_club(registration, user:, reason:)
    error = club_decision_error(registration)
    return Result.new(error: error) if error
    return Result.new(error: 'Bitte einen Grund angeben') if reason.to_s.strip.blank?

    RefereeCourse.transaction do
      registration.lock!
      raise Error, NOT_PENDING_CLUB unless registration.status == 'pending_club'

      registration.update_columns(status: 'declined_by_club', cancelled_at: Time.current,
                                  club_decline_reason: reason.to_s.strip, club_confirmed_by_user_id: user&.id,
                                  updated_at: Time.current)
    end
    RefereeCourseMailer.club_declined(registration).deliver_later if RefereeCourseMailer.recipient(registration)
    Result.new(registration: registration)
  rescue Error => e
    Result.new(error: e.message)
  end

  def notify_registered(registration, guardian_token)
    if guardian_token
      RefereeCourseMailer.guardian_consent(registration, guardian_token).deliver_later
    elsif registration.status == 'pending_club'
      recipients = (registration.billing_club || registration.club)&.notification_emails.to_a
      RefereeCourseMailer.club_confirmation_request(registration, recipients).deliver_later if recipients.any?
      if RefereeCourseMailer.recipient(registration)
        cancel_token = issue_cancel_token(registration) if registration.source == 'public'
        RefereeCourseMailer.awaiting_club(registration, cancel_token).deliver_later
      end
    elsif RefereeCourseMailer.recipient(registration)
      cancel_token = issue_cancel_token(registration) if registration.source == 'public'
      RefereeCourseMailer.registered(registration, cancel_token).deliver_later
    end
  rescue StandardError => e
    Rails.logger.warn("RefereeCourseRegistrar: Mail fuer Anmeldung #{registration.id} fehlgeschlagen: #{e.message}")
  end

  def needs_guardian?(registration)
    return false if registration.referee_id.present?

    age = registration.age_at_course
    age.present? && age < GUARDIAN_AGE
  end

  def issue_cancel_token(registration)
    raw = SecureRandom.urlsafe_base64(32)
    registration.update_columns(cancel_token_digest: digest(raw))
    raw
  end

  private

  def club_decision_error(registration)
    return NOT_PENDING_CLUB unless registration.status == 'pending_club'
    return 'Der Kurs nimmt keine Anmeldungen mehr an' unless OPEN_COURSE_STATUSES.include?(@course.status)

    nil
  end

  def age_error(registration)
    return nil if @course.min_age.nil? || registration.geburtsdatum.nil?

    age = registration.age_at_course
    "Mindestalter für diesen Kurs: #{@course.min_age} Jahre" if age && age < @course.min_age
  end

  def guardian_token_expiry
    [Time.current + GUARDIAN_TOKEN_VALIDITY, @course.registration_deadline].compact.min
  end

  def digest(raw)
    Digest::SHA256.hexdigest(raw)
  end
end
