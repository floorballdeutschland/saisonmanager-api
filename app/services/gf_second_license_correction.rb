# Korrigierter Zweitlizenz-Antrag zu einer schon beantragten Lizenz (#1063,
# Festlegung 02.01.2027). Kostenpflichtig ist nur der Lizenzantrag; ein Fehler
# im Zweitlizenz-Antrag (Rolle, Adresse, versehentliche Ablehnung) soll den
# Verein nicht zwingen, die Lizenz zurückzuziehen. Der neue Antrag ersetzt den
# abgelehnten oder noch offenen und holt alle Zustimmungen neu ein.
class GfSecondLicenseCorrection
  GONE = 'Der Antrag lässt sich nicht mehr korrigieren. Bitte die Seite neu laden.'.freeze
  REPLACED_REASON = 'Durch einen korrigierten Zweitlizenz-Antrag ersetzt'.freeze
  # Jeder neue Antrag fragt Person und Vereine erneut per Mail; die Grenze von
  # „Erneut senden“ (GfConsentResend) soll sich so nicht umgehen lassen: Deren
  # Vermerke ziehen mit, und jede Korrektur mit Mail zählt als ein Versand.
  DAILY_LIMIT = 5
  NOT_NEEDED = 'Ein Zweitlizenz-Antrag ist nicht mehr nötig: Im Wettbewerb besteht keine andere Lizenz mehr. ' \
               'Über den Lizenzantrag entscheidet jetzt die SBK.'.freeze
  ADMIN_OVERRIDE = 'Korrektur durch die Administration'.freeze

  # Der neue Antrag nach erfolgreichem #call.
  attr_reader :request

  def initialize(previous, user:, ph:, role:, email: nil, consent_form: false)
    @previous = previous
    @user = user
    @ph = ph
    @role = role.presence
    @email = email
    @consent_form = consent_form
  end

  # Absagetext oder nil. Der Block prüft die Adresse der Person
  # (GfPersonEmailParams) und gibt Absagetext oder nil zurück.
  def call(&address_check)
    replaced = @previous.open?
    error = nil
    Player.transaction(requires_new: true) do
      @player = Player.lock.find(@previous.player_id)
      @previous.lock!
      replaced = @previous.open?
      error = refusal(&address_check) || replace!
      raise ActiveRecord::Rollback if error
    end
    return error if error

    GfLicenseRequestNotifier.after_commit do
      GfLicenseRequestNotifier.closed(@previous.reload) if replaced
      GfLicenseRequestNotifier.created(@request.reload)
    end
    nil
  end

  private

  def admin?
    @ph[:admin].present?
  end

  def flow
    @flow ||= GfLicenseRequestFlow.new(@player, user: @user, ph: @ph)
  end

  def license
    @license ||= @player.license_by_id(@previous.license_id)
  end

  def season_id
    license['season_id']
  end

  def refusal
    return GONE unless correctable?
    return 'Bitte Erst- oder Zweitlizenz wählen.' unless PlayerGfRoles::GF_ROLES.include?(@role)
    return 'Für diese Lizenz gab es heute schon mehrere Anträge. Bitte später erneut versuchen.' if too_many?

    @team = Team.find_by(id: license['team_id'])
    @existing = @team && flow.existing_license(@team, season_id)
    return @previous.open? ? GONE : NOT_NEEDED unless @existing

    flow.third_license_reason(@team, season_id) || blocked_reason || carry_email ||
      yield(flow, @team, @player.gf_team_of(@existing), license['guardian_email'])
  end

  # Ohne neue Adresse gilt die bisherige weiter, auch wenn sie nicht die aus dem
  # Profil ist. Nicht mehr, wenn sie einer sorgeberechtigten Person gehört und
  # die Person inzwischen volljährig ist. Gibt immer nil zurück.
  def carry_email
    return if @email.present? || @consent_form

    consent = previous_person_consent
    email = consent&.email.presence
    return if email.nil? || consent.outgrown_guardian_link?

    @email = email unless flow.person_email_refusal(email, @team, @player.gf_team_of(@existing))
    nil
  end

  def previous_person_consent
    @previous.consents.find { |c| c.party == 'person' }
  end

  # Nur solange die Lizenz beantragt ist und an diesem Antrag hängt; eine
  # Lizenz aus vergangener Saison nicht mehr.
  def correctable?
    return false unless license && license[GfLicenseRequest::LICENSE_KEY].to_s == @previous.id.to_s
    return false unless @previous.open? || @previous.status == 'rejected'
    return false if season_id.to_i < Setting.current_season_id.to_i

    @player.gf_base_status(license) == License::REQUESTED
  end

  def too_many?
    return false if admin?

    GfLicenseRequest.second_licenses.where(player_id: @player.id, license_id: @previous.license_id)
                    .where(created_at: 24.hours.ago..).count >= DAILY_LIMIT ||
      (!@consent_form && previous_sendings.size >= GfConsentResend::LIMIT)
  end

  def previous_sendings
    GfConsentResend.recent(@previous, previous_person_consent)
  end

  # Wie beim ersten Antrag; die Frist misst der Tag des Lizenzantrags. Hatte der
  # Admin die Sperren für diese Lizenz schon übergangen, gilt das weiter.
  def blocked_reason
    return nil if @previous.data['override_reason'].present?

    applied = License.application_time(license, licenses: @player.licenses)
    reason = flow.blocked_reasons(@team, @existing, season_id, exclude_request_id: @previous.id,
                                                               measured_on: applied && Setting.berlin_date(applied))
                 .join(' ').presence
    return reason unless reason && admin?

    @override = ADMIN_OVERRIDE
    nil
  end

  def replace!
    @previous.close!('withdrawn', by: @user&.id, reason: REPLACED_REASON) if @previous.open?
    @request = flow.create_second_license_request!(license, @team, @existing, @role,
                                                   guardian_email: license['guardian_email'],
                                                   explicit_email: @email, consent_form: @consent_form)
    return 'Für diese Person ist im Wettbewerb bereits ein Zweitlizenz-Antrag offen.' unless @request

    @request.update!(data: carried_data)
    @player.save!(validate: false)
    nil
  end

  def carried_data
    data = @previous.data.slice('express_league_id', 'override_reason')
    data['override_reason'] ||= @override if @override
    data['express_notified_before'] = true if @previous.express_announced?
    data.merge('resends' => carried_sendings).compact_blank
  end

  def carried_sendings
    return {} if admin?

    sendings = previous_sendings
    sendings += [Time.current.iso8601] unless @consent_form
    consent = @request.consents.find { |c| c.party == 'person' }
    consent && sendings.any? ? { consent.id.to_s => sendings } : {}
  end
end
