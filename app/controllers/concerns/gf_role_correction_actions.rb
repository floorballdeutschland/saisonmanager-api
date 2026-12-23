# Korrektur der Erst-/Zweitlizenz und nachträgliche Kennzeichnung eines Tauschs
# als Korrektur (#1061). Die Regeln stehen in GfRoleCorrection.
module GfRoleCorrectionActions
  extend ActiveSupport::Concern

  # POST admin/players/:id/set_gf_license_role mit `correction: true`, `gf_role`
  # und `reason`. Ob die SBK korrigieren darf, entscheidet GfRoleCorrection
  # (Zuständigkeit oder SBK der Erstzuordnung), nicht der Spielbetrieb der
  # einzelnen Lizenz.
  def correct_gf_license_role
    player = Player.find(params[:id])
    ph = current_user.permission_hash
    return render json: { message: 'Keine Berechtigung.' }, status: :forbidden if ph[:admin].blank? && ph[:sbk].blank?
    return render json: { message: 'Lizenz nicht gefunden.' }, status: :not_found unless player.license_by_id(params[:license_id])

    run_gf_correction(player, ph) do |correction|
      correction.correct(player.license_by_id(params[:license_id]), params[:gf_role], params[:reason])
    end
  end

  # PATCH admin/players/:id/gf_events/:entry_id/reclassify (nur Admin).
  def reclassify_gf_event
    player = Player.find(params[:id])
    ph = current_user.permission_hash
    return render json: { message: 'Keine Berechtigung.' }, status: :forbidden if ph[:admin].blank?

    run_gf_correction(player, ph) { |correction| correction.reclassify(params[:entry_id], params[:reason]) }
  end

  private

  def run_gf_correction(player, ph)
    correction = nil
    error = nil
    saved = false
    Player.transaction do
      player.lock!
      correction = GfRoleCorrection.new(player, user: current_user, ph:)
      error = yield(correction)
      raise ActiveRecord::Rollback if error

      saved = player.save
      raise ActiveRecord::Rollback unless saved
    end
    return render json: { message: error }, status: :unprocessable_entity if error
    return render json: { message: player.errors }, status: :unprocessable_entity unless saved

    GfRoleNotifier.deliver_correction(player, correction.notification, actor_ph: ph, actor: current_user)
    render json: { success: true }
  end
end
