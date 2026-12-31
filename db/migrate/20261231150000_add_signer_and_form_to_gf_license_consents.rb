# Zustimmung der Person bzw. der Sorgeberechtigten (#1087): wer zugestimmt hat
# und der Stand des hochgeladenen Formulars (Notweg ohne Mail-Adresse).
class AddSignerAndFormToGfLicenseConsents < ActiveRecord::Migration[7.2]
  def change
    change_table :gf_license_consents, bulk: true do |t|
      t.string :signer_name
      t.string :second_signer_name
      t.string :custody
      t.string :document_status
      t.datetime :document_uploaded_at
      t.datetime :document_reviewed_at
      t.integer :document_reviewed_by
      t.string :document_reject_reason
    end
  end
end
