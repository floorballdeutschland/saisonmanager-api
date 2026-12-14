# Mailversand über Microsoft Graph (api#771).
#
# Liegt in lib/ und wird von config/initializers/graph_mail.rb ausdrücklich
# geladen, nicht über den Autoloader: Die Delivery Method wird beim Start bei
# ActionMailer registriert, und config/environments/production.rb braucht die
# Auswahl des Versandwegs, bevor der Autoloader überhaupt bereitsteht. Eine
# neu geladene Klasse (Reload in development) passte außerdem nicht mehr zu
# der beim Start registrierten.
#
# Bausteine:
# - GraphMail::Transport: Auswahl des Versandwegs aus ENV, Start-Prüfung
# - GraphMail::Token:     Zugriffstoken per Client Credentials, mit Cache
# - GraphMail::Delivery:  die Delivery Method für ActionMailer
require_relative 'graph_mail/errors'
require_relative 'graph_mail/transport'
require_relative 'graph_mail/token'
require_relative 'graph_mail/delivery'
