require 'test_helper'

class GfLicenseRequestNumberTest < ActiveSupport::TestCase
  test 'eine Zählung für beide Arten, mindestens vierstellig' do
    assert_equal 'ZLA-0042', GfLicenseRequest.new(id: 42, kind: 'second_license').number
    assert_equal 'ZLA-0043', GfLicenseRequest.new(id: 43, kind: 'swap').number
    assert_equal 'ZLA-10000', GfLicenseRequest.new(id: 10_000, kind: 'swap').number
  end
end
