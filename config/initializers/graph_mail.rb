# Mailversand über Microsoft Graph (api#771), siehe lib/graph_mail.rb.
#
# Die Delivery Method wird in jeder Umgebung registriert, benutzt wird sie nur,
# wenn config/environments/production.rb sie per MAIL_TRANSPORT=graph wählt.
# Die Einstellungen kommen aus ENV (.env der API über dotenv-rails), nicht aus
# config.action_mailer.graph_settings: Diesen Setter gibt es erst nach der
# Registrierung, je nach Ladereihenfolge gäbe es sonst einen NoMethodError.
require Rails.root.join('lib/graph_mail').to_s

ActiveSupport.on_load(:action_mailer) do
  add_delivery_method :graph, GraphMail::Delivery, GraphMail::Transport.settings
end
