require 'test_helper'

# Paket 3: oeffentliche Kursseite und Anmeldung ohne Konto.
class PublicRefereeCoursesTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @setting = create(:setting, referee_course_processes: { 'courses_enabled' => true })
    @go = create(:game_operation)
    @lv = @go.state_association
    @other_lv = create(:state_association)
    @club = create(:club, state_association: @lv)
    @course = RefereeCourse.create!(
      title: 'G-Kurs Kassel', course_type: 'g', state_association: @lv, status: 'published',
      max_participants: 10, sessions: [{ 'starts_at' => 30.days.from_now.iso8601, 'online_url' => 'https://zoom.example/x' }]
    )
    @hidden = RefereeCourse.create!(title: 'Intern', course_type: 'g', state_association: @lv, status: 'published',
                                    public: false)
    @foreign = RefereeCourse.create!(title: 'Fremd', course_type: 'f', state_association: @other_lv,
                                     status: 'published', format: 'online')
  end

  def person(extra = {})
    { vorname: 'Neu', nachname: 'Ling', geburtsdatum: '2000-03-04', email: 'neu@example.org', club_id: @club.id,
      consent: true }.merge(extra)
  end

  # Raw-Token aus der eingereihten Mail (letztes Argument des Mailer-Aufrufs).
  def token_from_last_mail(action)
    job = enqueued_jobs.reverse.find { |j| j[:args].include?(action) }
    job[:args].last['args'].last
  end

  test 'Liste ohne Login, nur oeffentliche Kurse, ohne Online-Link, filterbar nach LV' do
    get '/api/v2/public/referee_courses'
    assert_response :success
    body = response.parsed_body
    assert body['enabled']
    assert_equal [@course.id, @foreign.id].sort, body['courses'].pluck('id').sort
    assert_nil body['courses'].find { |c| c['id'] == @course.id }['sessions'].first['online_url']

    get '/api/v2/public/referee_courses', params: { state_association_id: @lv.id }
    assert_equal [@course.id], response.parsed_body['courses'].pluck('id')
    get '/api/v2/public/referee_courses', params: { course_format: 'online' }
    assert_equal [@foreign.id], response.parsed_body['courses'].pluck('id')

    get "/api/v2/public/referee_courses/#{@hidden.id}"
    assert_response :not_found
  end

  test 'Vereinsauswahl ohne deaktivierte Vereine' do
    gone = create(:club, state_association: @lv, deactivated_at: 1.day.ago)
    get '/api/v2/public/referee_courses/clubs'
    assert_response :success
    ids = response.parsed_body.pluck('id')
    assert_includes ids, @club.id
    assert_not_includes ids, gone.id
  end

  test 'Schalter aus: Liste leer, Anmeldung nicht moeglich' do
    @setting.update!(referee_course_processes: { 'courses_enabled' => false })
    get '/api/v2/public/referee_courses'
    assert_equal false, response.parsed_body['enabled']
    post "/api/v2/public/referee_courses/#{@course.id}/registrations", params: { registration: person }, as: :json
    assert_response :not_found
  end

  test 'neue Person: erst die Bestaetigung plant ein, Abmeldelink in der Bestaetigung' do
    assert_enqueued_emails 1 do
      post "/api/v2/public/referee_courses/#{@course.id}/registrations", params: { registration: person }, as: :json
    end
    assert_response :created
    reg = RefereeCourseRegistration.last
    assert_equal 'pending_email', reg.status
    assert_equal 'public', reg.source
    assert_equal '2026-10', reg.consent_version
    assert reg.consent_ip.present?
    assert_equal 0, @course.registrations.seated.count

    token = token_from_last_mail('confirm_email')
    get "/api/v2/public/course_registrations/confirm/#{token}"
    assert_response :success
    assert_equal 'pending_email', reg.reload.status, 'GET darf nicht bestaetigen'

    assert_enqueued_emails 1 do
      post "/api/v2/public/course_registrations/confirm/#{token}"
    end
    assert_equal 'registered', reg.reload.status
    assert reg.cancel_token_digest.present?

    cancel_token = token_from_last_mail('registered')
    get "/api/v2/public/course_registrations/cancel/#{cancel_token}"
    assert_response :success
    post "/api/v2/public/course_registrations/cancel/#{cancel_token}"
    assert_response :success
    assert_equal 'cancelled_by_participant', reg.reload.status
  end

  test 'ohne Einwilligung keine Anmeldung' do
    post "/api/v2/public/referee_courses/#{@course.id}/registrations",
         params: { registration: person(consent: false) }, as: :json
    assert_response :unprocessable_entity
  end

  test 'abgelaufener Bestaetigungslink' do
    post "/api/v2/public/referee_courses/#{@course.id}/registrations", params: { registration: person }, as: :json
    token = token_from_last_mail('confirm_email')
    RefereeCourseRegistration.last.update_columns(email_confirmation_expires_at: 1.minute.ago)
    post "/api/v2/public/course_registrations/confirm/#{token}"
    assert_response :not_found
  end

  test 'Bestandsschiri mit seiner hinterlegten Adresse: direkt zugeordnet' do
    referee = create(:referee, vorname: 'Ada', nachname: 'Muster', geburtsdatum: Date.new(1999, 5, 6),
                               email: 'ada@hinterlegt.example', lizenznummer: 4711, club: @club)
    post "/api/v2/public/referee_courses/#{@course.id}/registrations",
         params: { registration: person(lizenznummer: '4711', geburtsdatum: '1999-05-06',
                                        email: ' ADA@hinterlegt.example ') }, as: :json
    assert_response :created
    reg = RefereeCourseRegistration.last
    assert_equal referee.id, reg.referee_id
    assert_equal 'ada@hinterlegt.example', reg.email
    assert_equal 'Ada', reg.vorname
    assert_equal 'confirmed_existing', reg.identity_match

    mail = RefereeCourseMailer.confirm_email(reg, 'x')
    assert_equal ['ada@hinterlegt.example'], mail.to
  end

  test 'Lizenznummer und Geburtsdatum mit fremder Adresse: Hinweis fuer die RSK, Link an die eingegebene' do
    referee = create(:referee, vorname: 'Ada', nachname: 'Muster', geburtsdatum: Date.new(1999, 5, 6),
                               email: 'ada@hinterlegt.example', lizenznummer: 4711, club: @club)
    post "/api/v2/public/referee_courses/#{@course.id}/registrations",
         params: { registration: person(lizenznummer: '4711', geburtsdatum: '1999-05-06',
                                        email: 'andere@example.org') }, as: :json
    assert_response :created
    reg = RefereeCourseRegistration.last
    assert_nil reg.referee_id
    assert_equal 'andere@example.org', reg.email
    assert_equal 'Neu', reg.vorname
    assert_equal 'needs_review', reg.identity_match
    assert_equal referee.id, reg.match_candidates.first['id']
    assert_equal '4711', reg.stated_lizenznummer
  end

  def register_with_foreign_address(extra = {})
    post "/api/v2/public/referee_courses/#{@course.id}/registrations",
         params: { registration: person({ lizenznummer: '4711', geburtsdatum: '1999-05-06',
                                          email: 'andere@example.org' }.merge(extra)) }, as: :json
    assert_response :created
    RefereeCourseRegistration.last
  end

  def create_ada(extra = {})
    create(:referee, { vorname: 'Ada', nachname: 'Muster', geburtsdatum: Date.new(1999, 5, 6),
                       email: 'ada@hinterlegt.example', lizenznummer: 4711, club: @club }.merge(extra))
  end

  test 'fremde Adresse: Zuordnungslink an die hinterlegte Adresse, ohne Angaben aus dem Formular' do
    referee = create_ada
    assert_enqueued_emails 2 do
      register_with_foreign_address(telefon: '0170 999')
    end
    reg = RefereeCourseRegistration.last
    assert_equal referee.id, reg.referee_claim_referee_id
    assert reg.referee_claim_token_digest.present?

    mail = RefereeCourseMailer.referee_claim(reg, referee, 'tok')
    assert_equal ['ada@hinterlegt.example'], mail.to
    text = mail.text_part.decoded + mail.html_part.decoded
    assert_includes text, '/kurs-anmeldung/zuordnen/tok'
    assert_includes text, '4711'
    assert_includes text, 'Hallo Ada'
    %w[Neu Ling andere@example.org 0170 zoom.example].each { |w| assert_not_includes text, w }
  end

  test 'Zuordnung: GET aendert nichts, POST legt die Anmeldung auf das Profil und bestaetigt sie' do
    referee = create_ada
    user = create(:user, referee_id: referee.id)
    reg = register_with_foreign_address
    entered_token = token_from_last_mail('confirm_email')
    claim_token = token_from_last_mail('referee_claim')

    get "/api/v2/public/course_registrations/claim/#{claim_token}"
    assert_response :success
    assert_equal 'Ada Muster', response.parsed_body['name']
    assert_nil reg.reload.referee_id

    assert_enqueued_emails 1 do
      post "/api/v2/public/course_registrations/claim/#{claim_token}"
    end
    assert_response :success
    reg.reload
    assert_equal referee.id, reg.referee_id
    assert_equal user.id, reg.user_id
    assert_equal 'confirmed_existing', reg.identity_match
    assert_equal [], reg.match_candidates
    assert_equal 'ada@hinterlegt.example', reg.email
    assert_equal 'Ada', reg.vorname
    assert_equal 'registered', reg.status
    assert reg.referee_claimed_at.present?
    assert_nil reg.referee_claim_token_digest

    # Der Link an die eingegebene Adresse und der Zuordnungslink sind verbraucht.
    post "/api/v2/public/course_registrations/confirm/#{entered_token}"
    assert_response :not_found
    post "/api/v2/public/course_registrations/claim/#{claim_token}"
    assert_response :not_found
  end

  test 'nur die eingegebene Adresse bestaetigt: kein Profil, Hinweis bleibt' do
    create_ada
    reg = register_with_foreign_address
    post "/api/v2/public/course_registrations/confirm/#{token_from_last_mail('confirm_email')}"
    assert_response :success
    reg.reload
    assert_nil reg.referee_id
    assert_equal 'needs_review', reg.identity_match
    assert_equal 'andere@example.org', reg.email
  end

  test 'erst eingegebene Adresse, dann Schiri: laufende Anmeldung wird zugeordnet, alter Abmeldelink verfaellt' do
    referee = create_ada
    reg = register_with_foreign_address
    claim_token = token_from_last_mail('referee_claim')
    post "/api/v2/public/course_registrations/confirm/#{token_from_last_mail('confirm_email')}"
    old_cancel = token_from_last_mail('registered')
    assert_equal 'registered', reg.reload.status

    post "/api/v2/public/course_registrations/claim/#{claim_token}"
    assert_response :success
    assert_equal referee.id, reg.reload.referee_id
    assert_equal 'registered', reg.status
    new_cancel = token_from_last_mail('registered')
    assert_not_equal old_cancel, new_cancel

    get "/api/v2/public/course_registrations/cancel/#{old_cancel}"
    assert_response :not_found
    get "/api/v2/public/course_registrations/cancel/#{new_cancel}"
    assert_response :success
  end

  test 'Zuordnung: ungepruefte Formularangaben fallen weg, Bemerkung, Antworten und Stufe bleiben und stehen vorher da' do
    other_club = create(:club, state_association: @lv)
    level = RefereeLicenseLevel.create!(name: 'G-Stufe')
    field = RefereeCourseField.create!(referee_course: @course, label: 'Trikotgroesse', field_type: 'text')
    @course.update!(license_level_ids: [level.id])
    referee = create_ada
    reg = register_with_foreign_address(
      club_id: other_club.id, telefon: '0170 999', guardian_name: 'Eva', guardian_email: 'eva@example.org',
      remarks: 'vegetarisch', desired_license_level_id: level.id, custom_answers: { field.id.to_s => 'L' }
    )
    assert_equal other_club.id, reg.billing_club_id
    claim_token = token_from_last_mail('referee_claim')

    get "/api/v2/public/course_registrations/claim/#{claim_token}"
    assert_response :success
    takeover = response.parsed_body['takeover']
    assert_equal 'vegetarisch', takeover['remarks']
    assert_equal 'G-Stufe', takeover['desired_license_level']
    assert_equal [{ 'label' => 'Trikotgroesse', 'value' => 'L' }], takeover['answers']

    post "/api/v2/public/course_registrations/claim/#{claim_token}"
    assert_response :success
    reg.reload
    assert_equal referee.id, reg.referee_id
    assert_equal @club.id, reg.club_id
    assert_equal @club.id, reg.billing_club_id
    assert_nil reg.billing_address
    assert_nil reg.telefon
    assert_nil reg.guardian_name
    assert_nil reg.guardian_email
    assert_equal 'vegetarisch', reg.remarks
    assert_equal level.id, reg.desired_license_level_id
    assert_equal({ field.id.to_s => 'L' }, reg.custom_answers)
  end

  test 'Zuordnung: anderer zahlender Verein mit Vereinsbestaetigung wartet wieder auf den Verein' do
    @lv.update!(course_club_confirmation_required: true)
    other_club = create(:club, state_association: @lv)
    referee = create_ada
    reg = register_with_foreign_address(club_id: other_club.id)
    claim_token = token_from_last_mail('referee_claim')
    post "/api/v2/public/course_registrations/confirm/#{token_from_last_mail('confirm_email')}"
    reg.reload.update_columns(status: 'registered', club_confirmed_at: Time.current)

    post "/api/v2/public/course_registrations/claim/#{claim_token}"
    assert_response :success
    reg.reload
    assert_equal referee.id, reg.referee_id
    assert_equal @club.id, reg.billing_club_id
    assert_equal 'pending_club', reg.status
    assert_nil reg.club_confirmed_at
  end

  test 'Bestaetigung bricht ab, wenn die Zeile zwischen Laden und Sperre zugeordnet wurde' do
    create_ada
    register_with_foreign_address
    entered_token = token_from_last_mail('confirm_email')
    claim_token = token_from_last_mail('referee_claim')
    stale = RefereeCourseRegistrar.find_pending(entered_token, status: 'pending_email',
                                                               digest_column: :email_confirmation_token_digest,
                                                               expiry_column: :email_confirmation_expires_at)
    assert_equal 'pending_email', stale.status
    # Zwischen Laden und Sperre ordnet der Schiri die Anmeldung zu.
    assert RefereeCourseRegistrar.claim_for_referee(claim_token).success?
    status_after_claim = RefereeCourseRegistration.find(stale.id).status

    result = RefereeCourseRegistrar.stub(:find_pending, stale) { RefereeCourseRegistrar.confirm_email(entered_token) }
    assert_not result.success?
    assert_equal status_after_claim, RefereeCourseRegistration.find(stale.id).status
    assert RefereeCourseRegistration.exists?(stale.id)
  end

  test 'Zuordnung abgelehnt, wenn der Schiri inzwischen angemeldet ist: 422 mit Begruendung' do
    referee = create_ada
    reg = register_with_foreign_address
    claim_token = token_from_last_mail('referee_claim')
    @course.registrations.create!(referee: referee, vorname: 'Ada', nachname: 'Muster', source: 'portal',
                                  geburtsdatum: referee.geburtsdatum, status: 'registered', skip_required_answers: true)
    post "/api/v2/public/course_registrations/claim/#{claim_token}"
    assert_response :unprocessable_entity
    assert_match(/schon eine Anmeldung/, response.parsed_body['error'])
    assert_nil reg.reload.referee_id
  end

  test 'Zuordnungslink abgelaufen oder ungueltig' do
    create_ada
    reg = register_with_foreign_address
    claim_token = token_from_last_mail('referee_claim')
    reg.update_columns(referee_claim_expires_at: 1.minute.ago)
    get "/api/v2/public/course_registrations/claim/#{claim_token}"
    assert_response :not_found
    post "/api/v2/public/course_registrations/claim/#{claim_token}"
    assert_response :not_found
    assert_nil reg.reload.referee_id
    post '/api/v2/public/course_registrations/claim/falsch'
    assert_response :not_found
  end

  test 'Schiri schon angemeldet: kein Zuordnungslink' do
    referee = create_ada
    @course.registrations.create!(referee: referee, vorname: 'Ada', nachname: 'Muster',
                                  geburtsdatum: referee.geburtsdatum, status: 'registered', skip_required_answers: true)
    assert_enqueued_emails 1 do
      register_with_foreign_address
    end
    assert_nil RefereeCourseRegistration.last.referee_claim_token_digest
  end

  test 'Treffer und Nicht-Treffer: gleiche Antwort, Mail an die eingegebene Adresse ohne Schiri-Daten' do
    create(:referee, vorname: 'Ada', nachname: 'Muster', geburtsdatum: Date.new(1999, 5, 6),
                     email: 'ada@hinterlegt.example', lizenznummer: 4711, club: create(:club, name: 'Hinterlegt FC'))
    probe = lambda do |datum|
      post "/api/v2/public/referee_courses/#{@course.id}/registrations",
           params: { registration: person(lizenznummer: '4711', geburtsdatum: datum, email: 'probe@example.org') },
           as: :json
      reg = RefereeCourseRegistration.last
      mails = enqueued_jobs.select { |j| j[:args].include?('confirm_email') }
      mail = RefereeCourseMailer.confirm_email(reg, 'x')
      { status: response.status, body: response.parsed_body, to: mail.to, subject: mail.subject,
        text: mail.text_part&.decoded || mail.body.decoded, mails: mails.size }
    end
    treffer = probe.call('1999-05-06')
    clear_enqueued_jobs
    kein_treffer = probe.call('1999-05-07')

    assert_equal [201, { 'status' => 'pending_email' }], [treffer[:status], treffer[:body]]
    assert_equal kein_treffer.slice(:status, :body, :to, :subject, :mails),
                 treffer.slice(:status, :body, :to, :subject, :mails)
    assert_equal ['probe@example.org'], treffer[:to]
    assert_equal 1, treffer[:mails]
    %w[Ada Muster hinterlegt Hinterlegt].each { |w| assert_not_includes treffer[:text], w }
  end

  test 'falsches Geburtsdatum zur Lizenznummer: neue Person mit Hinweis, gleiche Antwort' do
    referee = create(:referee, vorname: 'Ada', nachname: 'Muster', geburtsdatum: Date.new(1999, 5, 6),
                               email: 'ada@hinterlegt.example', lizenznummer: 4711)
    post "/api/v2/public/referee_courses/#{@course.id}/registrations",
         params: { registration: person(vorname: 'Ada', nachname: 'Muster', lizenznummer: '4711',
                                        geburtsdatum: '1999-05-07', email: 'ada@neu.example') }, as: :json
    assert_response :created
    assert_equal({ 'status' => 'pending_email' }, response.parsed_body)
    reg = RefereeCourseRegistration.last
    assert_nil reg.referee_id
    assert_equal 'needs_review', reg.identity_match
    assert_equal [referee.id], reg.match_candidates.pluck('id')
  end

  test 'Zwilling wird nicht als Kandidat vorgeschlagen' do
    create(:referee, vorname: 'Luke', nachname: 'Stephan', geburtsdatum: Date.new(2005, 1, 30))
    post "/api/v2/public/referee_courses/#{@course.id}/registrations",
         params: { registration: person(vorname: 'Niclas', nachname: 'Stephan', geburtsdatum: '2005-01-30') },
         as: :json
    assert_equal 'new_person', RefereeCourseRegistration.last.identity_match
  end

  test 'unter 16: erst E-Mail, dann Einwilligung der Erziehungsberechtigten' do
    young = person(vorname: 'Kim', geburtsdatum: 12.years.ago.to_date.iso8601)
    post "/api/v2/public/referee_courses/#{@course.id}/registrations", params: { registration: young }, as: :json
    assert_response :unprocessable_entity

    post "/api/v2/public/referee_courses/#{@course.id}/registrations",
         params: { registration: young.merge(guardian_name: 'Eva', guardian_email: 'eva@example.org') }, as: :json
    assert_response :created
    token = token_from_last_mail('confirm_email')
    assert_enqueued_emails 1 do
      post "/api/v2/public/course_registrations/confirm/#{token}"
    end
    reg = RefereeCourseRegistration.last
    assert_equal 'pending_guardian', reg.status
    assert reg.email_confirmed_at.present?

    guardian_token = token_from_last_mail('guardian_consent')
    post "/api/v2/public/course_guardian_consents/#{guardian_token}"
    assert_equal 'registered', reg.reload.status
  end

  test 'RSK bestaetigt einen Hinweis-Fall als neue Person' do
    reg = @course.registrations.create!(vorname: 'A', nachname: 'B', geburtsdatum: Date.new(2000, 1, 1),
                                        identity_match: 'needs_review', skip_required_answers: true)
    login_admin
    patch "/api/v2/admin/referee_courses/#{@course.id}/registrations/#{reg.id}",
          params: { registration: { identity_match: 'new_person' } }, as: :json
    assert_response :success
    assert_equal 'new_person', reg.reload.identity_match
  end

  test 'Loeschfrist: alte Anmeldungen ohne Schiri und nie bestaetigte fallen weg' do
    old_course = RefereeCourse.create!(title: 'Alt', course_type: 'g', state_association: @lv,
                                       sessions: [{ 'starts_at' => 14.months.ago.iso8601 }])
    gone = old_course.registrations.create!(vorname: 'A', nachname: 'B', geburtsdatum: Date.new(2000, 1, 1),
                                            skip_required_answers: true)
    kept_referee = old_course.registrations.create!(vorname: 'C', nachname: 'D', geburtsdatum: Date.new(2000, 1, 1),
                                                    referee: create(:referee), skip_required_answers: true)
    unconfirmed = @course.registrations.create!(vorname: 'E', nachname: 'F', geburtsdatum: Date.new(2000, 1, 1),
                                                status: 'pending_email', email_confirmation_expires_at: 10.days.ago,
                                                skip_required_answers: true)
    fresh = @course.registrations.create!(vorname: 'G', nachname: 'H', geburtsdatum: Date.new(2000, 1, 1),
                                          skip_required_answers: true)

    ids = RefereeCourseRegistrationPurge.scopes.values.flat_map { |s| s.pluck(:id) }
    assert_equal [gone.id, unconfirmed.id].sort, ids.sort
    assert_not_includes ids, kept_referee.id
    assert_not_includes ids, fresh.id
  end

  test 'Lizenznummer-Probe ohne Pflichtangaben verraet nichts' do
    create(:referee, geburtsdatum: Date.new(1999, 5, 6), email: 'ada@hinterlegt.example', lizenznummer: 4711)
    probe = lambda do |datum|
      post "/api/v2/public/referee_courses/#{@course.id}/registrations",
           params: { registration: { lizenznummer: '4711', geburtsdatum: datum, consent: true } }, as: :json
      [response.status, response.parsed_body]
    end
    assert_equal probe.call('1999-05-06'), probe.call('1999-05-07')
    assert_equal 0, RefereeCourseRegistration.count
  end

  test 'bereits angemeldeter Schiri: gleiche Antwort, keine neue Zeile, keine Mail' do
    referee = create(:referee, vorname: 'Ada', nachname: 'M', geburtsdatum: Date.new(1999, 5, 6),
                               email: 'ada@hinterlegt.example', lizenznummer: 4711)
    @course.registrations.create!(referee: referee, vorname: 'Ada', nachname: 'M', geburtsdatum: referee.geburtsdatum,
                                  status: 'registered', skip_required_answers: true)
    assert_no_enqueued_emails do
      post "/api/v2/public/referee_courses/#{@course.id}/registrations",
           params: { registration: person(lizenznummer: '4711', geburtsdatum: '1999-05-06',
                                          email: 'ada@hinterlegt.example') }, as: :json
    end
    assert_response :created
    assert_equal 1, @course.registrations.count

    # Geschlossene Anmeldung: dieselbe 422 wie fuer alle anderen
    @course.update!(registration_deadline: 1.day.ago)
    post "/api/v2/public/referee_courses/#{@course.id}/registrations",
         params: { registration: person(lizenznummer: '4711', geburtsdatum: '1999-05-06') }, as: :json
    assert_response :unprocessable_entity
    assert_match(/Anmeldeschluss/, response.parsed_body['error'])
  end

  test 'nie bestaetigte Anmeldung sperrt nicht: erneut anmelden ersetzt sie, Portal geht auch' do
    post "/api/v2/public/referee_courses/#{@course.id}/registrations", params: { registration: person }, as: :json
    post "/api/v2/public/referee_courses/#{@course.id}/registrations", params: { registration: person }, as: :json
    assert_response :created
    assert_equal 1, @course.registrations.where(status: 'pending_email').count

    referee = create(:referee, vorname: 'Ada', nachname: 'M', geburtsdatum: Date.new(1999, 5, 6),
                               email: 'ada@hinterlegt.example', lizenznummer: 4711)
    post "/api/v2/public/referee_courses/#{@course.id}/registrations",
         params: { registration: person(lizenznummer: '4711', geburtsdatum: '1999-05-06',
                                        email: 'ada@hinterlegt.example') }, as: :json
    stale_token = token_from_last_mail('confirm_email')
    portal = @course.registrations.create!(referee: referee, vorname: 'Ada', nachname: 'M',
                                           geburtsdatum: referee.geburtsdatum, status: 'registered',
                                           source: 'portal', skip_required_answers: true)
    assert portal.persisted?

    post "/api/v2/public/course_registrations/confirm/#{stale_token}"
    assert_response :not_found
    assert_equal 1, @course.registrations.where(referee: referee).count
  end

  test 'Bestaetigungslink nach Kursabsage ist ungueltig' do
    post "/api/v2/public/referee_courses/#{@course.id}/registrations", params: { registration: person }, as: :json
    token = token_from_last_mail('confirm_email')
    @course.update_columns(status: 'cancelled')
    get "/api/v2/public/course_registrations/confirm/#{token}"
    assert_response :not_found
    post "/api/v2/public/course_registrations/confirm/#{token}"
    assert_response :not_found
  end

  private

  def login_admin
    admin = create(:user, :admin)
    post '/api/v2/login', params: { username: admin.user_name, password: 'password123' }
    assert_response :success
  end
end
