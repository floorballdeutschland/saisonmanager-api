require 'test_helper'

# Zustimmung der Person bzw. der Sorgeberechtigten zum Zweitlizenz- und
# Tauschantrag (#1087): Mail-Pflicht, Name und Sorgerecht auf der Link-Seite,
# Formular mit Bestätigung durch die SBK, Sichtbarkeit, Löschfrist.
class GfPersonConsentTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    travel_to(Time.zone.local(2025, 11, 3, 12))
    create(:setting, current_season_id: '18')
    Setting.current.update!(gf_license_requests_enabled: true)
    Setting.flush_current_cache
    AgeClass.seed_defaults!
    @go = create(:game_operation, state_association: create(:state_association, sbk_email: 'sbk-lv@example.org'))
    @go2 = create(:game_operation, state_association: create(:state_association, sbk_email: 'sbk-zwei@example.org'))
    @club_a = create(:club, game_operation: @go2, contact_email: 'verein-a@example.org')
    @club_b = create(:club, game_operation: @go, contact_email: 'verein-b@example.org')
    @rl = create(:league, game_operation: @go2, league_modus: 'league', league_class_id: 'rl')
    @vl = create(:league, game_operation: @go, league_modus: 'league', league_class_id: 'vl')
    @team_a = create(:team, league: @rl, club: @club_a, name: 'Team A')
    @team_b = create(:team, league: @vl, club: @club_b, name: 'Team B')
    @admin = create(:user, :admin)
    @sbk = create(:user, :sbk_scoped, game_operation_id: @go.id)
    @sbk2 = create(:user, :sbk_scoped, game_operation_id: @go2.id)
    @vm_a = create(:user, :vm, club_id: @club_a.id)
    @vm_b = create(:user, :vm, club_id: @club_b.id)
  end

  def login_as(user)
    post '/api/v2/login', params: { username: user.user_name, password: 'password123' }, as: :json
    assert_response :success
  end

  def member(**attrs)
    create(:player, email: 'person@example.org', birthdate: Date.new(1999, 5, 1),
                    clubs: [{ 'club_id' => @club_a.id, 'home_club' => true, 'created_at' => 1.year.ago.iso8601 },
                            { 'club_id' => @club_b.id, 'home_club' => false, 'created_at' => 1.month.ago.iso8601 }],
                    with_licenses: [{ team: @team_a, status: License::APPROVED }], **attrs)
  end

  def minor(**)
    member(birthdate: Date.new(2008, 9, 1), **)
  end

  def request_second(player, **extra)
    post "/api/v2/user/players/#{player.id}/request_license",
         params: { team_id: @team_b.id, gf_requested_role: 'zweitlizenz' }.merge(extra), as: :json
  end

  # Antrag durch Verein B, die Zustimmung der Person steht aus.
  def pending_request(player, **extra)
    login_as(@vm_b)
    request_second(player, **extra)
    assert_response :success, response.body
    GfLicenseRequest.order(:id).last
  end

  def person(request)
    request.consents.reload.find { |c| c.party == 'person' }
  end

  def decide(consent, decision = 'approve', **extra)
    post '/api/v2/public/gf_consent', params: { token: consent.issue_token!, decision: }.merge(extra), as: :json
  end

  def pdf
    Rack::Test::UploadedFile.new(StringIO.new('%PDF-1.4'), 'application/pdf', original_filename: 'z.pdf')
  end

  def upload(consent, **extra)
    post "/api/v2/user/gf_license_consents/#{consent.id}/upload", params: { file: pdf }.merge(extra)
  end

  def review(consent, accept, reason: nil, version: consent.reload.document_version)
    post "/api/v2/admin/gf_license_consents/#{consent.id}/review_form",
         params: { accept:, reason:, document_uploaded_at: version }, as: :json
  end

  def refused(pattern)
    assert_response :unprocessable_entity
    assert_match pattern, response.parsed_body['message']
  end

  def mails_to(action)
    enqueued_jobs.select { |j| j[:args][0] == 'GfLicenseRequestMailer' && j[:args][1] == action.to_s }
  end

  # Kombination A (Erstlizenz) / B (Zweitlizenz), für den Tausch.
  def pair_for(player)
    request = pending_request(player)
    request.consents.each do |c|
      GfLicenseRequestFlow.new(request.player, user: @admin, ph: { admin: [0] }).decide_consent!(c, true)
    end
    login_as(@admin)
    travel 1.second
    post "/api/v2/admin/players/#{player.id}/handle_license_request",
         params: { license_id: request.license_id, license_status_id: License::APPROVED }, as: :json
    assert_response :success, response.body
    GfLicensePair.active_for(player.id, 18, false)
  end

  def request_swap(player, pair, **extra)
    login_as(@vm_b)
    post '/api/v2/user/gf_license_requests/swap',
         params: { player_id: player.id, license_id: pair.zweit_license_id, team_id: @team_b.id }.merge(extra), as: :json
  end

  # --- Mail-Pflicht ---------------------------------------------------------------

  test 'ohne Adresse kein Antrag, außer der Verein wählt das Formular' do
    player = member(email: nil)
    login_as(@vm_b)
    request_second(player)
    refused(/E-Mail-Adresse/)
    assert_equal 0, GfLicenseRequest.count

    request_second(player, gf_person_consent_form: true)
    assert_response :success
    assert_nil person(GfLicenseRequest.sole).email
  end

  test 'Tausch: Vorabfrage sagt, ob eine Adresse hinterlegt ist, ohne sie zu nennen' do
    player = member
    pair = pair_for(player)
    check = lambda do |user, team = @team_b|
      login_as(user)
      get "/api/v2/user/players/#{player.id}/gf_swap_check", params: { license_id: pair.zweit_license_id, team_id: team.id }
      assert_response :success
      response.parsed_body
    end
    assert_equal({ 'person_email_on_file' => true }, check.call(@vm_b))
    assert_equal({}, check.call(@vm_b, @team_a), 'fremde Mannschaft')
    assert_equal({}, check.call(@sbk), 'den Antrag stellt der Verein')

    player.reload.update_columns(email: 'verein-a@example.org')
    assert_equal({ 'person_email_on_file' => false }, check.call(@vm_b), 'Kontaktadresse eines Vereins zählt nicht')
    player.update_columns(email: nil)
    assert_equal({ 'person_email_on_file' => false }, check.call(@vm_b))

    Setting.current.update!(gf_license_requests_enabled: false)
    Setting.flush_current_cache
    assert_equal({}, check.call(@vm_b))
  end

  test 'Tausch kurz nach Mitternacht: Antragsdatum nach deutscher Zeit' do
    player = member
    pair = pair_for(player)
    travel_to(Time.utc(2026, 1, 1, 23, 14))
    request_swap(player, pair, gf_person_email: 'person@example.org')
    assert_response :success, response.body
    request = GfLicenseRequest.swaps.sole
    request.consents.order(:id).each do |c|
      refusal = GfLicenseRequestFlow.new(player.reload, user: @admin, ph: { admin: [0] }).decide_consent!(c.reload, true)
      assert_nil refusal
    end
    assert_equal '2026-01-02', pair.reload.events.find_by(kind: 'swap').data['requested_on']
  end

  test 'Tausch: Adresse Pflicht, angegebene Adresse oder Formular' do
    player = member
    pair = pair_for(player)
    player.reload.update_columns(email: nil)
    request_swap(player, pair)
    refused(/E-Mail-Adresse/)
    request_swap(player, pair, gf_person_email: 'verein-a@example.org')
    refused(/Kontaktadresse/)
    assert_equal 0, GfLicenseRequest.swaps.count

    request_swap(player, pair, gf_person_email: 'neu@example.org')
    assert_response :success, response.body
    swap = GfLicenseRequest.swaps.sole
    assert_equal 'neu@example.org', person(swap).email
    swap.destroy!

    request_swap(player, pair, gf_person_consent_form: true)
    assert_response :success
    assert_nil person(GfLicenseRequest.swaps.sole).email
  end

  test 'erneut beantragen durch den Verein: Adresse oder Formular' do
    player = member
    request = pending_request(player)
    travel 2.hours
    post "/api/v2/user/gf_license_requests/#{request.id}/withdraw", as: :json
    assert_response :success
    player.reload.update_columns(email: nil)
    path = "/api/v2/user/players/#{player.id}/reenable_license_request"
    travel 1.second
    post path, params: { license_id: request.license_id }, as: :json
    refused(/E-Mail-Adresse/)
    post path, params: { license_id: request.license_id, gf_person_email: 'neu@example.org' }, as: :json
    assert_response :success
    assert_equal 'neu@example.org', person(GfLicenseRequest.open.sole).email
  end

  # --- Link-Seite -------------------------------------------------------------------

  test 'volljährig: Zustimmung ohne Zusatzangaben' do
    consent = person(pending_request(member))
    post '/api/v2/public/gf_consent/view', params: { token: consent.issue_token! }, as: :json
    assert_equal false, response.parsed_body['minor']
    decide(consent)
    assert_response :success
    assert_equal ['given', nil, nil], consent.reload.values_at(:status, :signer_name, :custody)
  end

  test 'minderjährig: Name und Sorgerecht Pflicht; allein oder zusammenlebend genügt eine Zustimmung' do
    %w[sole joint_together].each do |custody|
      request = pending_request(minor, gf_person_email: 'eltern@example.org')
      consent = person(request)
      post '/api/v2/public/gf_consent/view', params: { token: consent.issue_token! }, as: :json
      assert response.parsed_body['minor']

      decide(consent, custody:)
      refused(/Vor- und Nachnamen/)
      decide(consent, custody:, signer_name: 'Muster')
      refused(/Vor- und Nachnamen/)
      decide(consent, signer_name: 'Kim Muster')
      refused(/sorgeberechtigt/)
      decide(consent, signer_name: 'Kim Muster', custody: 'egal')
      refused(/sorgeberechtigt/)
      assert_equal 'pending', consent.reload.status

      decide(consent, signer_name: ' Kim  Muster ', custody:)
      assert_response :success
      assert_equal ['given', 'Kim Muster', custody], consent.reload.values_at(:status, :signer_name, :custody)
      assert_not GfLicenseConsent.exists?(party: 'second_guardian')
    end
  end

  test 'getrennt lebend: zweite Person bekommt einen eigenen Link, erst mit ihr geht es weiter' do
    request = pending_request(minor, gf_person_email: 'eltern@example.org')
    consent = person(request)
    apart = { signer_name: 'Kim Muster', custody: 'joint_apart' }
    decide(consent, **apart)
    refused(/weiteren Sorgeberechtigten/)
    apart[:second_name] = 'Alex Beispiel'
    decide(consent, **apart)
    refused(/gültige E-Mail-Adresse/)
    decide(consent, **apart, second_email: 'Eltern+2@example.org')
    refused(/eigene E-Mail-Adresse/)
    decide(consent, **apart, second_email: 'verein-a@example.org')
    refused(/Kontaktadresse des Vereins/)
    assert_equal 'pending', consent.reload.status
    assert_equal 0, GfLicenseConsent.where(party: 'second_guardian').count

    clear_enqueued_jobs
    decide(consent, **apart, second_email: 'alex@example.org')
    assert_response :success
    second = request.consents.reload.find { |c| c.party == 'second_guardian' }
    assert_equal ['alex@example.org', 'Alex Beispiel', 'pending'], second.values_at(:email, :signer_name, :status)
    assert_enqueued_email_with GfLicenseRequestMailer, :person_consent, args: [second]
    mail = GfLicenseRequestMailer.person_consent(second)
    assert_match(/getrennt lebt/, (mail.html_part || mail).body.decoded.force_encoding('UTF-8'))

    home = request.consents.find { |c| c.party == 'home_club' }
    GfLicenseRequestFlow.new(request.player, user: @admin, ph: { admin: [0] }).decide_consent!(home, true)
    assert_not request.reload.club_consents_complete?
    assert_equal 'pending_consents', request.status

    post '/api/v2/public/gf_consent/view', params: { token: second.issue_token! }, as: :json
    assert response.parsed_body['second_guardian']
    assert_equal 'Alex Beispiel', response.parsed_body['signer_name']
    decide(second)
    refused(/Vor- und Nachnamen/)
    decide(second, signer_name: 'Alex Beispiel')
    assert_response :success
    assert request.reload.club_consents_complete?
  end

  test 'lehnt die zweite sorgeberechtigte Person ab, endet der Antrag' do
    request = pending_request(minor, gf_person_email: 'eltern@example.org')
    decide(person(request), signer_name: 'Kim Muster', custody: 'joint_apart', second_name: 'Alex Beispiel',
                            second_email: 'alex@example.org')
    decide(request.consents.reload.find { |c| c.party == 'second_guardian' }, 'reject')
    assert_response :success
    assert_equal 'rejected', request.reload.status
  end

  test 'Adresse der zweiten Person: Verein sendet an eine korrigierte, nicht an die der ersten' do
    request = pending_request(minor, gf_person_email: 'eltern@example.org')
    decide(person(request), signer_name: 'Kim Muster', custody: 'joint_apart', second_name: 'Alex Beispiel',
                            second_email: 'alxe@example.org')
    second = request.consents.reload.find { |c| c.party == 'second_guardian' }
    path = "/api/v2/user/gf_license_consents/#{second.id}/resend"
    post path, params: { email: 'eltern@example.org' }, as: :json
    refused(/eigene E-Mail-Adresse/)
    post path, params: { email: 'alex@example.org' }, as: :json
    assert_response :success
    assert_equal 'alex@example.org', second.reload.email
    upload(second, signer_name: 'Alex Beispiel')
    assert_response :forbidden, 'kein Formular für die zweite Person allein'
  end

  # --- Formular -----------------------------------------------------------------------

  test 'Formular: Upload lässt die Zustimmung offen, die entscheidende SBK bestätigt' do
    request = pending_request(minor, gf_person_consent_form: true)
    consent = person(request)
    [@vm_b, @admin].each do |user|
      login_as(user)
      get "/api/v2/#{user == @admin ? 'admin' : 'user'}/gf_license_requests"
      row = response.parsed_body.sole['consents'].find { |c| c['party'] == 'person' }
      assert_equal [true, true, true], row.values_at('may_upload', 'may_print_form', 'person_minor')
    end
    login_as(@vm_b)
    upload(consent, signer_name: 'Kim Muster')
    refused(/sorgeberechtigt/)
    upload(consent, signer_name: 'Kim Muster', custody: 'joint_apart')
    refused(/weiteren Sorgeberechtigten/)
    clear_enqueued_jobs
    upload(consent, signer_name: 'Kim Muster', custody: 'joint_apart', second_name: 'Alex Beispiel')
    assert_response :success, response.body
    assert_equal %w[pending pending], consent.reload.values_at(:status, :document_status)
    assert_nil consent.via
    assert_equal 'sbk-lv@example.org', mails_to(:form_review).sole[:args][3]['args'][1]
    row = response.parsed_body['consents'].find { |c| c['party'] == 'person' }
    assert_equal [false, false, true], row.values_at('may_upload', 'may_resend', 'may_download')

    upload(consent, signer_name: 'Kim Muster', custody: 'sole')
    refused(/zur Bestätigung/)
    post "/api/v2/user/gf_license_consents/#{consent.id}/resend", params: { email: 'x@example.org' }, as: :json
    refused(/zur Bestätigung/)
    review(consent, true)
    assert_response :forbidden, 'nicht der Verein selbst'
    login_as(@sbk2)
    review(consent, true)
    assert_response :forbidden, 'nicht die SBK des anderen Spielbetriebs'

    login_as(@sbk)
    get '/api/v2/admin/gf_license_requests'
    listed = response.parsed_body.sole['consents'].find { |c| c['party'] == 'person' }
    assert listed['may_review_form']
    assert_equal ['Kim Muster', 'Alex Beispiel'], listed.values_at('signer_name', 'second_signer_name')
    review(consent, true)
    assert_response :success, response.body
    assert_equal ['given', 'upload', @sbk.id, 'accepted'],
                 consent.reload.values_at(:status, :via, :decided_by, :document_status)
    assert_equal 0, GfLicenseConsent.where(party: 'second_guardian').count, 'beide stehen auf dem Formular'
    review(consent, true)
    refused(/nicht mehr zur Bestätigung/)
  end

  test 'Formular zurückweisen: nur mit Grund, Datei und Namen weg, Verein lädt neu hoch' do
    request = pending_request(member, gf_person_consent_form: true)
    consent = person(request)
    upload(consent, signer_name: 'Kim Muster')
    assert_response :success
    login_as(@sbk)
    review(consent, false)
    refused(/Grund/)
    clear_enqueued_jobs
    review(consent, false, reason: 'Unterschrift fehlt')
    assert_response :success
    consent = GfLicenseConsent.find(consent.id)
    assert_equal ['pending', 'rejected', nil, @sbk.id],
                 consent.values_at(:status, :document_status, :signer_name, :document_reviewed_by)
    assert_not consent.document.attached?
    assert_equal ['verein-b@example.org'], mails_to(:form_rejected).sole[:args][3]['args'][1]
    review(consent, true)
    refused(/nicht mehr zur Bestätigung/)
    assert_equal 'pending', consent.reload.status

    login_as(@vm_b)
    get '/api/v2/user/gf_license_requests'
    row = response.parsed_body.sole['consents'].find { |c| c['party'] == 'person' }
    assert_equal ['Unterschrift fehlt', true], row.values_at('document_reject_reason', 'may_upload')
    upload(consent, signer_name: 'Kim Muster')
    assert_response :success
    assert_equal ['pending', nil], consent.reload.values_at(:document_status, :document_reject_reason)
  end

  test 'Tausch: nur die SBK der höheren Ligaklasse und der Admin bestätigen' do
    player = member
    pair = pair_for(player)
    request_swap(player, pair, gf_person_consent_form: true)
    consent = person(GfLicenseRequest.swaps.sole)
    clear_enqueued_jobs
    upload(consent, signer_name: 'Kim Muster')
    assert_response :success
    assert_equal 'sbk-zwei@example.org', mails_to(:form_review).sole[:args][3]['args'][1]
    login_as(@sbk)
    assert_equal GfConsentForm.authority(consent.gf_license_request).name, listed(path: 'admin')['form_reviewer']
    review(consent, true)
    assert_response :forbidden, 'Verbandsliga ist die niedrigere Klasse'
    login_as(@sbk2)
    review(consent, true)
    assert_response :success
    assert_equal 'given', consent.reload.status
  end

  test 'Tausch: Formular bestätigen und zugleich zustimmen, die andere SBK entscheidet selbst' do
    player = member
    request_swap(player, pair_for(player), gf_person_consent_form: true)
    swap = GfLicenseRequest.swaps.sole
    consent = person(swap)
    upload(consent, signer_name: 'Kim Muster')
    clubs = swap.consents.select { |c| %w[home_club other_club].include?(c.party) }
    login_as(@sbk2)
    if clubs.any?
      assert_equal false, listed(path: 'admin')['may_accept_with_swap'], 'ein Verein fehlt noch'
      post "/api/v2/admin/gf_license_consents/#{consent.id}/review_form",
           params: { accept: true, with_swap: true, document_uploaded_at: consent.reload.document_version }, as: :json
      refused(/neu laden/)
      assert_equal %w[pending pending], consent.reload.values_at(:status, :document_status)
      clubs.each { |c| c.decide!(true) }
    end
    assert listed(path: 'admin')['may_accept_with_swap']

    clear_enqueued_jobs
    post "/api/v2/admin/gf_license_consents/#{consent.id}/review_form",
         params: { accept: true, with_swap: true, document_uploaded_at: consent.reload.document_version }, as: :json
    assert_response :success, response.body
    assert_equal 'given', consent.reload.status
    sbks = swap.consents.reload.select { |c| c.party == 'game_operation' }.to_h { |c| [c.game_operation_id, c.status] }
    assert_equal %w[given pending], sbks.values.sort
    assert_equal 'given', sbks[GfConsentForm.authority(swap).id]
    assert_equal 1, mails_to(:sbk_consent).size, 'nur die andere SBK wird noch gefragt'
    assert_equal 'pending_consents', swap.reload.status

    login_as(@sbk)
    post "/api/v2/admin/gf_license_consents/#{swap.consents.find { |c| c.status == 'pending' }.id}/decide",
         params: { given: true }, as: :json
    assert_response :success, response.body
    assert_equal 'approved', swap.reload.status
    login_as(@vm_b)
    get "/api/v2/user/team/#{@team_b.id}/licenses"
    row = response.parsed_body['current_requests'].find { |p| p['id'] == player.id }
    assert_equal [true, false], row.values_at('gf_swap_used', 'gf_swap_requested')
  end

  test 'Ablehnung über den Link: Lizenz bleibt beantragt, die Teamliste verlangt eine Korrektur' do
    [minor, member].each do |player|
      request = pending_request(player, gf_person_email: 'neu@example.org')
      login_as(@vm_b)
      get "/api/v2/user/team/#{@team_b.id}/licenses"
      row = response.parsed_body['current_requests'].find { |p| p['id'] == player.id }
      assert_equal false, row['gf_awaiting_correction']
      decide(person(request), 'reject', reason: 'privat')
      assert_response :success
      assert_equal 'rejected', request.reload.status
      status = player.reload.current_license_status(player.license_by_id(request.license_id))
      assert_equal License::REQUESTED, status['license_status_id']
      get "/api/v2/user/team/#{@team_b.id}/licenses"
      row = response.parsed_body['current_requests'].find { |p| p['id'] == player.id }
      assert_equal true, row['gf_awaiting_correction']
      assert_no_match(/privat/, row.to_json)
    end
  end

  test 'Tausch zwischen gleichen Ligaklassen: FD bestätigt und sieht den Antrag dafür' do
    @vl.update_columns(league_class_id: 'rl')
    fd = create(:game_operation, national: true)
    player = member
    pair = pair_for(player)
    request_swap(player, pair, gf_person_consent_form: true)
    consent = person(GfLicenseRequest.swaps.sole)
    upload(consent, signer_name: 'Kim Muster')
    login_as(create(:user, :sbk_scoped, game_operation_id: fd.id))
    get '/api/v2/admin/gf_license_requests'
    assert_equal 1, response.parsed_body.size
    get "/api/v2/user/gf_license_consents/#{consent.id}/document"
    assert_response :success
    review(consent, true)
    assert_response :success
  end

  # --- Sichtbarkeit --------------------------------------------------------------------

  test 'Namen sehen alle beteiligten Vereine, das Formular nur antragstellender Verein, SBK und Admin' do
    request = pending_request(minor, gf_person_consent_form: true)
    consent = person(request)
    upload(consent, signer_name: 'Kim Muster', custody: 'sole')
    { @vm_b => :success, @vm_a => :forbidden, @sbk => :success, @sbk2 => :success, @admin => :success }.each do |user, status|
      login_as(user)
      get "/api/v2/user/gf_license_consents/#{consent.id}/document"
      assert_response status, user.user_name
      get "/api/v2/user/gf_license_requests/#{request.id}/form"
      assert_response status, user.user_name
    end
    form = response.parsed_body
    assert_equal [request.id, true, 'Team B', 'Team A'],
                 [form['id'], form['minor'], form['team']['name'], form['existing_team']['name']]
    assert_equal '2008-09-01', form['player']['birthdate']
    assert_equal request.number, form['number']
    assert_match(/\AZLA-\d{4,}\z/, form['number'])
    team = request.team
    assert_equal [team.id, team.club.name, team.league_id, team.main_round_league.game_operation.name],
                 form['team'].values_at('id', 'club_name', 'league_id', 'game_operation_name')

    login_as(@vm_a)
    get '/api/v2/user/gf_license_requests'
    seen = response.parsed_body.sole['consents'].find { |c| c['party'] == 'person' }
    assert_equal ['Kim Muster', true], seen.values_at('signer_name', 'signed_by_guardian')
    assert_not seen.key?('custody'), 'Sorgerechts-Angabe nur für den Kreis des Formulars'
    login_as(@vm_b)
    get '/api/v2/user/gf_license_requests'
    assert_equal 'sole', response.parsed_body.sole['consents'].find { |c| c['party'] == 'person' }['custody']
    outsider = create(:user, :vm, club_id: create(:club).id)
    login_as(outsider)
    get '/api/v2/user/gf_license_requests'
    assert_empty response.parsed_body
    # Angaben an der Lizenz (Profil, Listen) ohne Namen.
    assert_not request.as_summary_json[:consents].first.key?(:signer_name)
  end

  test 'Aufgaben: hochgeladenes Formular zählt bei der SBK, nicht mehr beim Verein' do
    consent = person(pending_request(member, gf_person_consent_form: true))
    count = lambda do |user, key|
      UserTasks.new(User.find(user.id)).then { |t| t.send(key).first.size }
    end
    assert_equal [1, 0], [count.call(@vm_b, :gf_person_consent), count.call(@sbk, :gf_association_consent)]
    upload(consent, signer_name: 'Kim Muster')
    assert_equal [0, 1, 0], [count.call(@vm_b, :gf_person_consent), count.call(@sbk, :gf_association_consent),
                             count.call(@sbk2, :gf_association_consent)]
  end

  # --- Review 31.12.2026 --------------------------------------------------------------

  test 'Ablehnung der zweiten Person: Grund und Sorgerechtslage nicht in Lizenz, Antrag und Mail' do
    request = pending_request(minor, gf_person_email: 'eltern@example.org')
    decide(person(request), signer_name: 'Kim Muster', custody: 'joint_apart', second_name: 'Alex Beispiel',
                            second_email: 'alex@example.org')
    second = request.consents.reload.find { |c| c.party == 'second_guardian' }
    assert_no_match(/Weitere/, request.missing_text)
    shown = request.as_summary_json[:consents].select { |c| c[:party] == 'person' }
    assert_equal ['pending'], shown.pluck(:status), 'ein Eintrag, sonst verriete schon die Anzahl getrennte Eltern'
    assert_no_match(/Weitere/, request.as_summary_json.to_json)

    decide(second, 'reject', reason: 'privat')
    assert_response :success
    assert_equal 'Keine Zustimmung der Person bzw. der Sorgeberechtigten', request.reload.decision_reason
    history = request.player.reload.license_by_id(request.license_id)['history'].to_json
    assert_no_match(/privat|Weitere/, history)
    assert_no_match(/privat|second_guardian/, request.as_summary_json.to_json)
    assert_equal 'privat', second.reload.reason, 'an der Zustimmung für die Beteiligten'
  end

  test 'getrennt lebend: der andere Verein sieht einen Eintrag ohne Hinweis darauf, der Antragsteller beide' do
    request = pending_request(minor, gf_person_email: 'eltern@example.org')
    decide(person(request), signer_name: 'Kim Muster', custody: 'joint_apart', second_name: 'Alex Beispiel',
                            second_email: 'alex@example.org')
    persons = lambda do |user|
      login_as(user)
      get '/api/v2/user/gf_license_requests'
      response.parsed_body.sole['consents'].select { |c| %w[person second_guardian].include?(c['party']) }
    end
    seen = persons.call(@vm_a)
    assert_equal([%w[person pending Person]], seen.map { |c| c.values_at('party', 'status', 'label') })
    assert_no_match(/Alex|Weitere|second_guardian/, response.body)
    assert_equal %w[given pending], persons.call(@vm_b).pluck('status')

    decide(request.consents.reload.find { |c| c.party == 'second_guardian' }, signer_name: 'Alex Beispiel')
    assert_response :success
    assert_equal([['given', 'Kim Muster']], persons.call(@vm_a).map { |c| c.values_at('status', 'signer_name') })
    assert_no_match(/Alex|Weitere|second_guardian/, response.body)
  end

  test 'Formular mit zwei Unterschriften: der andere Verein sieht nur den ersten Namen' do
    request = pending_request(minor, gf_person_consent_form: true)
    upload(person(request), signer_name: 'Kim Muster', custody: 'joint_apart', second_name: 'Alex Beispiel')
    assert_response :success, response.body
    login_as(@vm_a)
    get '/api/v2/user/gf_license_requests'
    assert_match(/Kim Muster/, response.body)
    assert_no_match(/Alex Beispiel/, response.body)
    login_as(@vm_b)
    get '/api/v2/user/gf_license_requests'
    assert_match(/Alex Beispiel/, response.body)
  end

  test 'SBK ohne hinterlegte Adresse: das Formular geht an die SBK FD' do
    @go.state_association.update!(sbk_email: nil)
    request = pending_request(minor, gf_person_consent_form: true)
    perform_enqueued_jobs { upload(person(request), signer_name: 'Kim Muster', custody: 'sole') }
    assert_response :success, response.body
    assert_includes ActionMailer::Base.deliveries.flat_map { |m| Array(m.to) }, StateAssociation::SBK_FALLBACK_EMAIL
  end

  test 'SBK widerruft eine Ablehnung ohne Zweitlizenz-Antrag: die Meldung nennt den Weg' do
    player = minor
    Setting.current.update!(gf_license_requests_enabled: false)
    Setting.flush_current_cache
    login_as(@vm_b)
    post "/api/v2/user/players/#{player.id}/request_license", params: { team_id: @team_b.id }, as: :json
    assert_response :success, response.body
    license = player.reload.licenses.find { |l| l['team_id'].to_i == @team_b.id }
    lid = Player.license_entry_id(license)
    Setting.current.update!(gf_license_requests_enabled: true)
    Setting.flush_current_cache
    set = lambda do |status|
      travel 1.minute
      post "/api/v2/admin/players/#{player.id}/handle_license_request",
           params: { license_id: lid, license_status_id: status, reason: 'Versehen' }, as: :json
    end
    login_as(@sbk)
    set.call(License::DENIED)
    assert_response :success, response.body
    set.call(License::REQUESTED)
    assert_response :unprocessable_entity
    assert_match(/Bitte den Verein, sie erneut zu beantragen.*Admin/, response.parsed_body['message'])
    login_as(@admin)
    set.call(License::REQUESTED)
    assert_response :success, response.body
  end

  test 'Link an die Eltern gilt nicht mehr, wenn die Person inzwischen volljährig ist' do
    request = pending_request(minor(birthdate: Date.new(2007, 11, 5)), gf_person_email: 'eltern@example.org')
    consent = person(request)
    travel_to(Time.zone.local(2025, 11, 5, 12))
    %w[approve reject].each do |decision|
      decide(consent, decision)
      refused(/inzwischen volljährig/)
    end
    assert_equal 'pending', consent.reload.status

    path = "/api/v2/user/gf_license_consents/#{consent.id}/resend"
    login_as(@vm_b)
    post path, as: :json
    refused(/eigene Adresse/)
    post path, params: { email: 'selbst@example.org' }, as: :json
    assert_response :success
    decide(consent.reload)
    assert_response :success
    assert_equal 'given', consent.reload.status
  end

  test 'zweite sorgeberechtigte Person: Name bleibt Pflicht, auch nach dem 18. Geburtstag; nie die Adresse des Kindes' do
    player = minor(birthdate: Date.new(2007, 11, 5), email: 'kind@example.org')
    request = pending_request(player, gf_person_email: 'eltern@example.org')
    apart = { signer_name: 'Kim Muster', custody: 'joint_apart', second_name: 'Alex Beispiel' }
    decide(person(request), **apart, second_email: 'Kind@example.org')
    refused(/Adresse der\*des Spieler/)
    decide(person(request), **apart, second_email: 'alex@example.org')
    assert_response :success
    second = request.consents.reload.find { |c| c.party == 'second_guardian' }
    login_as(@vm_b)
    post "/api/v2/user/gf_license_consents/#{second.id}/resend", params: { email: 'kind@example.org' }, as: :json
    refused(/Adresse der\*des Spieler/)

    travel_to(Time.zone.local(2025, 11, 6, 12))
    decide(second)
    refused(/Vor- und Nachnamen/)
    decide(second, signer_name: 'Alex Beispiel')
    assert_response :success
  end

  test 'Formular gewählt: erneut senden nur mit ausdrücklicher Adresse, nicht durch die SBK' do
    request = pending_request(member, gf_person_consent_form: true)
    consent = person(request)
    post "/api/v2/user/gf_license_consents/#{consent.id}/resend", as: :json
    refused(/Formular gewählt/)
    login_as(@sbk)
    post "/api/v2/admin/gf_license_consents/#{consent.id}/resend", as: :json
    refused(/Formular gewählt/)
    get '/api/v2/admin/gf_license_requests'
    assert_equal false, response.parsed_body.sole['consents'].find { |c| c['party'] == 'person' }['may_resend']
    sbk = response.parsed_body.sole['consents'].select { |c| c['party'] == 'game_operation' }
    assert_equal [false], sbk.pluck('may_resend').uniq, 'SBK erst nach Person und Vereinen'
    assert_nil consent.reload.email
  end

  test 'Bestätigung gilt nur für das gesehene Formular' do
    request = pending_request(member, gf_person_consent_form: true)
    consent = person(request)
    upload(consent, signer_name: 'Kim Muster')
    seen = consent.reload.document_version
    login_as(@admin)
    review(consent, false, reason: 'unleserlich')
    travel 1.minute
    login_as(@vm_b)
    upload(consent, signer_name: 'Alex Beispiel')
    assert_response :success
    login_as(@sbk)
    [seen, nil].each do |version|
      [true, false].each do |accept|
        review(consent, accept, reason: 'x', version:)
        refused(/nicht mehr zur Bestätigung/)
      end
    end
    assert_equal %w[pending pending], consent.reload.values_at(:status, :document_status)
    review(consent, true)
    assert_response :success
  end

  test 'Upload gegen Link und erneutes Senden: veraltete Objekte überschreiben nichts' do
    request = pending_request(member)
    stale = person(request)
    login_as(@admin)
    upload(stale, signer_name: 'Kim Muster')
    assert_response :success
    error = GfConsentResend.new(stale, user: @vm_b, ph: { vm: [@club_b.id] }).call('neu@example.org')
    assert_match(/zur Bestätigung/, error.message)
    assert_equal 'pending', stale.reload.document_status

    stale = GfLicenseConsent.find(stale.id)
    GfLicenseConsent.where(id: stale.id).update_all(document_status: nil, signer_name: nil)
    stale.reload
    GfLicenseConsent.where(id: stale.id).update_all(document_status: 'pending', signer_name: 'Kim Muster')
    GfLicenseConsent.where(id: stale.id).update_all(token_digest: 'x')
    flow = GfLicenseRequestFlow.new(stale.gf_license_request.player, user: nil, ph: {})
    assert_nil flow.decide_consent!(stale, true, via: 'link')
    fresh = GfLicenseConsent.find(stale.id)
    assert_equal ['given', 'link', nil, nil], fresh.values_at(:status, :via, :document_status, :signer_name)
    assert_not fresh.document.attached?
  end

  # --- Umstellen auf das Formular, Adresse des Kindes ----------------------------------

  def use_form(consent)
    post "/api/v2/user/gf_license_consents/#{consent.id}/use_form", as: :json
  end

  def listed(party = 'person', path: 'user')
    get "/api/v2/#{path}/gf_license_requests"
    response.parsed_body.sole['consents'].find { |c| c['party'] == party }
  end

  test 'Verein stellt von der Mail auf das Formular um, der alte Link gilt nicht mehr' do
    consent = person(pending_request(member))
    token = consent.issue_token!
    stale = GfLicenseConsent.find(consent.id)
    assert_equal [true, false], listed.values_at('may_use_form', 'may_upload')
    [@vm_a, @sbk].each do |user|
      login_as(user)
      use_form(consent)
      assert_response :forbidden, user.user_name
    end

    login_as(@vm_b)
    use_form(consent)
    assert_response :success, response.body
    assert_equal ['pending', nil, nil], consent.reload.values_at(:status, :email, :token_digest)
    assert_equal [false, true, true], listed.values_at('may_use_form', 'may_upload', 'may_print_form')
    use_form(consent)
    refused(/nicht \(mehr\) auf das Formular/)
    post '/api/v2/public/gf_consent', params: { token:, decision: 'approve' }, as: :json
    assert_response :not_found
    flow = GfLicenseRequestFlow.new(stale.gf_license_request.player, user: nil, ph: {})
    assert_equal 'Dieser Link gilt nicht mehr.', flow.decide_consent!(stale, true, via: 'link')
    upload(consent, signer_name: 'Kim Muster')
    assert_response :success
    use_form(consent)
    refused(/nicht \(mehr\) auf das Formular/)
  end

  test 'getrennt lebend, zweite Person ohne brauchbare Adresse: beide unterschreiben auf dem Formular' do
    request = pending_request(minor, gf_person_email: 'eltern@example.org')
    consent = person(request)
    decide(consent, signer_name: 'Kim Muster', custody: 'joint_apart', second_name: 'Alex Beispiel',
                    second_email: 'tot@example.org')
    assert_equal true, listed['may_use_form']
    use_form(consent)
    assert_response :success
    assert_equal ['pending', nil, nil, nil], consent.reload.values_at(:status, :signer_name, :custody, :via)
    assert_not GfLicenseConsent.exists?(party: 'second_guardian')
    upload(consent, signer_name: 'Kim Muster', custody: 'joint_apart', second_name: 'Alex Beispiel')
    assert_response :success
    login_as(@sbk)
    review(consent, true)
    assert_response :success
    assert_equal 'Alex Beispiel', consent.reload.second_signer_name
  end

  test 'nach vollständiger Zustimmung über den Link kein Umstellen' do
    consent = person(pending_request(minor, gf_person_email: 'eltern@example.org'))
    decide(consent, signer_name: 'Kim Muster', custody: 'sole')
    use_form(consent)
    refused(/nicht \(mehr\) auf das Formular/)
    assert_equal 'given', consent.reload.status
  end

  test 'Hinweis für die SBK, wenn die Anfrage an die Adresse des Kindes ging' do
    player = minor(email: 'kind@example.org')
    consent = person(pending_request(player, gf_person_email: 'Kind@example.org'))
    assert_not listed.key?('player_address'), 'nicht für Vereine'
    login_as(@sbk)
    assert_equal true, listed(path: 'admin')['player_address']
    consent.update!(email: 'eltern@example.org')
    assert_equal false, listed(path: 'admin')['player_address']
    consent.update!(email: 'kind@example.org')
    player.reload.update_columns(birthdate: Date.new(1999, 5, 1))
    assert_equal false, listed(path: 'admin')['player_address'], 'volljährig: die eigene Adresse ist richtig'
  end

  # --- Mails --------------------------------------------------------------------------

  test 'Mails zum Formular nennen Antrag, Grund und Weg' do
    request = pending_request(member, gf_person_consent_form: true)
    consent = person(request)
    consent.update!(document_reject_reason: 'Unterschrift fehlt')
    body = ->(mail) { (mail.html_part || mail).body.decoded.force_encoding('UTF-8') }
    review = GfLicenseRequestMailer.form_review(consent, 'sbk@example.org')
    assert_match(/Formular zur Bestätigung/, review.subject)
    assert_match(/Antragsnummer: #{request.number}/, body.call(review))
    rejected = GfLicenseRequestMailer.form_rejected(consent, ['verein@example.org'])
    assert_match(/zurückgewiesen/, rejected.subject)
    assert_match(/Unterschrift fehlt/, body.call(rejected))
  end

  test 'jede Mail zum Antrag nennt die Antragsnummer' do
    request = pending_request(member, gf_person_consent_form: true)
    consent = person(request)
    consent.update!(email: 'person@example.org')
    to = 'sbk@example.org'
    mails = { person: GfLicenseRequestMailer.person_consent(consent), club: GfLicenseRequestMailer.club_consent(consent, [to]),
              sbk: GfLicenseRequestMailer.sbk_consent(consent, to),
              ready: GfLicenseRequestMailer.ready_for_decision(request, to),
              closed: GfLicenseRequestMailer.request_closed(request, [to]) }
    mails.each do |name, mail|
      body = (mail.html_part || mail).body.decoded.force_encoding('UTF-8')
      assert_includes body, "Antragsnummer: #{request.number}", name
    end
  end
end
