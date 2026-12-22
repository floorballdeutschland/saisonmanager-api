# Zweitlizenz- und Tauschanträge (#1063): Anträge ohne vollständige
# Zustimmungen verfallen nach `second_license_request_expiry_days` (Vorgabe 14
# Tage), spätestens mit der Antragsfrist. Täglich per Cron:
#
#   bundle exec rake gf:expire_second_license_requests
namespace :gf do
  desc 'Offene Zweitlizenz- und Tauschanträge ohne vollständige Zustimmungen verfallen lassen (#1063)'
  task expire_second_license_requests: :environment do
    expired = GfLicenseRequestFlow.expire_due!
    expired.each { |request| GfLicenseRequestNotifier.closed(request) }
    puts "Verfallen: #{expired.size}"
  end
end
