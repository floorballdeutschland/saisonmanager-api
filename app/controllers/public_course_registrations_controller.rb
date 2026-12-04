# Bestaetigen und Abmelden einer oeffentlichen Kursanmeldung ueber die Links
# aus den Mails. Der Link ist die Berechtigung. GET zeigt nur an und
# veraendert nichts (Mailprogramme rufen Links vorab ab), erst POST handelt.
class PublicCourseRegistrationsController < ApplicationController
  skip_before_action :authenticate_user

  # GET /api/v2/public/course_registrations/confirm/:token
  def show_confirm
    registration = RefereeCourseRegistrar.find_pending(
      params[:token], status: 'pending_email', digest_column: :email_confirmation_token_digest,
                      expiry_column: :email_confirmation_expires_at
    )
    render_info(registration)
  end

  # POST /api/v2/public/course_registrations/confirm/:token
  def confirm
    result = RefereeCourseRegistrar.confirm_email(params[:token])
    return render json: { error: result.error }, status: :not_found unless result.success?

    render json: { status: result.registration.status }
  end

  # GET /api/v2/public/course_registrations/claim/:token
  # Link an die hinterlegte Adresse eines Schiris. Gezeigt wird sein eigener
  # Name, nie der aus dem Formular.
  def show_claim
    registration = RefereeCourseRegistrar.find_by_claim_token(params[:token])
    referee = registration && Referee.find_by(id: registration.referee_claim_referee_id, merged_into_id: nil)
    return render_info(nil) if referee.nil?

    render_info(registration, name: "#{referee.vorname} #{referee.nachname}", takeover: takeover(registration))
  end

  # POST /api/v2/public/course_registrations/claim/:token
  def claim
    result = RefereeCourseRegistrar.claim_for_referee(params[:token])
    # Ungueltiger Link 404 wie bei der Bestaetigung; 422 nur fuer eine
    # Ablehnung mit eigener Begruendung (schon angemeldet), die die Seite zeigt.
    unless result.success?
      status = result.error == RefereeCourseRegistrar::INVALID_LINK ? :not_found : :unprocessable_entity
      return render json: { error: result.error }, status: status
    end

    render json: { status: result.registration.status }
  end

  # GET /api/v2/public/course_registrations/cancel/:token
  def show_cancel
    registration = RefereeCourseRegistrar.find_by_cancel_token(params[:token])
    return render_info(nil) if registration.nil?

    deadline = registration.referee_course.cancellation_deadline
    render_info(registration, late: deadline.present? && Time.current > deadline)
  end

  # POST /api/v2/public/course_registrations/cancel/:token
  def cancel
    result = RefereeCourseRegistrar.cancel_by_token(params[:token])
    return render json: { error: result.error }, status: :unprocessable_entity unless result.success?

    render json: { status: result.registration.status, late_cancellation: result.registration.late_cancellation? }
  end

  private

  # Was beim Zuordnen aus dem Formular uebernommen wird, damit der Schiri es vor
  # dem Klick sieht. Alles andere aus dem Formular faellt beim Zuordnen weg
  # (RefereeCourseRegistrar#assign_claim).
  def takeover(registration)
    fields = registration.referee_course.fields.index_by { |f| f.id.to_s }
    answers = registration.custom_answers.to_h.filter_map do |key, value|
      next if value.blank? || fields[key].nil?

      { label: fields[key].label, value: value }
    end
    { remarks: registration.remarks.presence, desired_license_level: registration.desired_license_level&.name,
      answers: answers }
  end

  def render_info(registration, extra = {})
    return render json: { error: 'Der Link ist ungültig oder abgelaufen' }, status: :not_found if registration.nil?

    course = registration.referee_course
    render json: {
      name: "#{registration.vorname} #{registration.nachname}",
      status: registration.status,
      course: course.offer_hash.slice(:id, :title, :course_type, :format, :sessions, :starts_on, :contact_email)
    }.merge(extra)
  end
end
