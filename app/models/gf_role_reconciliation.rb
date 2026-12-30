# Schalter für den Abgleich der Erst-/Zweitlizenz (api#891).
#
#   skip              – kein Abgleich (Datenmigrationen, die bewusst ohne ihn
#                       schreiben; danach läuft der Bestandsabgleich)
#   suppress_mails    – Abgleich ja, Mails nein (Rake- und Skriptläufe)
#
# Mails gehen außerdem nur aus Anfragen eines Nutzers (User.current_user) und
# nur, wenn sie in den Einstellungen eingeschaltet sind
# (`Setting.gf_role_mails_enabled?`). Das Deployment läuft mit abgeschalteten
# Mails, danach der Bestandsabgleich, erst dann werden sie eingeschaltet.
class GfRoleReconciliation < ActiveSupport::CurrentAttributes
  attribute :skip_flag, :suppress_mails_flag

  def self.without_reconciliation(&)
    set(skip_flag: true, &)
  end

  def self.without_mails(&)
    set(suppress_mails_flag: true, &)
  end

  def self.skip?
    skip_flag.present?
  end

  def self.mails?
    suppress_mails_flag.blank? && User.current_user.present? && Setting.gf_role_mails_enabled?
  end

  # Abgleich für alle Personen mit Lizenzen dieser Mannschaften, ohne Mails
  # (Umstufung einer Liga oder Mannschaft, api#891 Abschnitt 2). Gibt die Zahl
  # der geänderten Profile zurück und protokolliert sie.
  def self.reconcile_team_ids!(team_ids, reason:)
    changed = 0
    without_mails do
      Player.where(
        'EXISTS (SELECT 1 FROM jsonb_array_elements(licenses) AS l ' \
        "WHERE (l->>'team_id')::int = ANY (ARRAY[?]::int[]))", Array(team_ids).map(&:to_i)
      ).find_each do |player|
        changed += 1 if player.reconcile_gf_roles!
      end
    end
    Rails.logger.info("GfRoleReconciliation #{reason}: #{changed} Profile geändert (Teams #{Array(team_ids).size})")
    # Für Skripte, die den Abgleich nur über Callbacks auslösen (#1079,
    # leagues:set_continuation_types).
    ActiveSupport::Notifications.instrument('reconciled.gf_roles', changed:, reason:)
    changed
  end
end
