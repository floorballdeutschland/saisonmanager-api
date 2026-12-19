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
end
