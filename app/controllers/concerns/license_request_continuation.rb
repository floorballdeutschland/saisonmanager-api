# Lizenzantrag und Fortführungen, Prüfungen nach § 6 LZO (api#891
# Abschnitte 6 und 7). Ausgelagert aus PlayersController#request_license.
module LicenseRequestContinuation
  extend ActiveSupport::Concern

  private

  # Vorab-Antworten auf einen Lizenzantrag (api#891), true wenn gerendert:
  #   - Absage nach § 6.2 / § 6.3 / § 4.2 LZO (Admin darf übergehen; die
  #     Erteilung prüft noch einmal),
  #   - Antrag in einer Fortführung mit gespeichertem Vorrundenteam, an dem die
  #     Person schon eine aktive Lizenz hat: erteilt → nur Kopie, beantragt →
  #     Kopie nach der Erteilung vormerken.
  def license_request_answered?(ph, team)
    player = Player.find(params[:id])
    # Mitgliedschaft und Antragssperre vor den Grenzen: Die Absage nennt Teams
    # und Ligen der bestehenden Lizenzen, und die Kopie in einer Fortführung
    # entstünde sonst ohne diese Prüfungen (Review 23.12.2026).
    return true if license_request_person_refused?(ph, team, player)

    main = team.stored_main_round_team
    if ph[:admin].blank? && (message = GfLicenseLimits.new(player).request_blocked_reason(main))
      render json: { message: }, status: :unprocessable_entity
      return true
    end
    return false if main.id == team.id

    existing = player.license_for_team(main.id, season_id: main.league&.season_id)
    status = existing && LicenseEffectiveStatus.base_status_id(existing)
    return false unless License::ACTIVE_STATUSES.include?(status)

    continuation_copy!(player.id, team, main)
    true
  end

  def license_request_person_refused?(ph, team, player)
    message =
      if ph[:admin].blank? && !player_in_team_clubs?(player, team)
        'Der Spieler hat keine laufende Mitgliedschaft im Verein dieses Teams. ' \
          'Eine Lizenz kann nur für Vereinsmitglieder beantragt werden.'
      elsif player.application_blocked?
        'Für diesen Spieler besteht eine aktive Sperre. Es können keine Lizenzen beantragt werden.'
      end
    return false unless message

    render json: { message: }, status: :unprocessable_entity
    true
  end

  def continuation_copy!(player_id, team, main)
    copied = false
    Player.transaction do
      player = Player.lock.find(player_id)
      source = player.license_for_team(main.id, season_id: main.league&.season_id)
      if LicenseEffectiveStatus.base_status_id(source) == License::APPROVED
        copied = !player.active_license_for_team?(team.id)
        player.licenses << player.build_license_copy(source, team, current_user.id) if copied
      else
        source[PlayerLicenseCopies::COPY_TO_KEY] = (Array(source[PlayerLicenseCopies::COPY_TO_KEY]) | [team.id])
      end
      player.save!
    end
    render json: { success: true, copied:, pending_copy: !copied, preround_team: main.name }
  end

  # Antrag in einer Fortführung: Er entsteht am Vorrundenteam (Hauptrunde) und
  # wird nach der Erteilung an die Fortführung kopiert.
  def license_request_target(team)
    main = team.stored_main_round_team
    main.id == team.id ? [team, team.league, nil] : [main, main.league, team]
  end

  def copy_target_attributes(copy_target)
    copy_target ? { PlayerLicenseCopies::COPY_TO_KEY => [copy_target.id] } : {}
  end

  # Kontingent § 6.6 als Warnung (api#891 Abschnitt 10): nach einer Erteilung
  # oder Zuordnung, wenn die Lizenz in einer Kombination steht.
  def gf_quota_warnings(player, license_id)
    pair = GfLicensePair.active.where(player_id: player.id).find { |p| p.includes_license?(license_id) }
    GfQuotaWarning.new(pair).messages
  end
end
