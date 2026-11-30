require 'test_helper'

# LoginDevice (#934): Die Pruefungen am Eintrag selbst. Die Integrationstests in
# login_throttle_test.rb erreichen sie nicht zuverlaessig: Ein abgelaufenes Cookie
# schickt schon Rack::Test nicht mehr mit, und ein unverschluesseltes scheitert
# bereits an der Entschluesselung.
class LoginDeviceTest < ActiveSupport::TestCase
  setup do
    @user = create(:user)
    @entries = LoginDevice.issue([], @user)
  end

  test 'ein frisch ausgegebener Eintrag ist gueltig' do
    assert_equal @entries.first['n'], LoginDevice.known_nonce(@entries, @user)
  end

  test 'ein Eintrag mit falschem HMAC gilt nicht' do
    @entries.first['h'] = '0' * 64

    assert_nil LoginDevice.known_nonce(@entries, @user)
  end

  test 'ein Eintrag eines anderen Kontos gilt nicht' do
    assert_nil LoginDevice.known_nonce(@entries, create(:user))
  end

  test 'ein Eintrag mit umgeschriebener Konto-ID gilt nicht' do
    anderer = create(:user)
    @entries.first['u'] = anderer.id

    assert_nil LoginDevice.known_nonce(@entries, anderer)
  end

  test 'nach Ablauf gilt der Eintrag nicht mehr, serverseitig geprueft' do
    travel(LoginDevice::TTL + 1.day) do
      assert_nil LoginDevice.known_nonce(@entries, @user)
    end
  end

  test 'ein neues Passwort entwertet den Eintrag' do
    @user.update!(password: 'NeuesPasswort1')

    assert_nil LoginDevice.known_nonce(@entries, @user.reload)
  end

  test 'eine Ausgabe ersetzt den Eintrag desselben Kontos und begrenzt die Zahl' do
    andere = Array.new(LoginDevice::MAX_ACCOUNTS + 2) { create(:user) }
    eintraege = andere.reduce(@entries) { |acc, u| LoginDevice.issue(acc, u) }
    eintraege = LoginDevice.issue(eintraege, @user)

    assert_equal LoginDevice::MAX_ACCOUNTS, eintraege.size
    assert_equal(1, eintraege.count { |e| e['u'] == @user.id })
  end
end
