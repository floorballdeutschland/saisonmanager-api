class ApplicationMailer < ActionMailer::Base
  include TemplatedMailer

  helper MailerHelper

  # Muss der Absender sein, als der Microsoft Graph senden darf (api#771).
  # Die Konstante stellt sicher, dass Mailer, Mailvorlagen und GRAPH_SENDER
  # dieselbe Adresse meinen.
  default from: GraphMail::Transport::SYSTEM_SENDER
  layout 'mailer'

  before_action :tag_mailer_headers

  private

  def tag_mailer_headers
    headers['X-Mailer-Class'] = self.class.name
    headers['X-Mailer-Action'] = action_name
  end
end
