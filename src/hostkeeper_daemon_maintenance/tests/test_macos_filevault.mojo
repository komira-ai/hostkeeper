# =============================================================================
# test_macos_filevault.mojo -- FileVault's readiness for the `macos` kind's restart, and the property list of the authenticated restart.
# =============================================================================
#
# The port of the readiness and property-list tests of crates/hostkeeper-daemon/src/maintenance_hook/macos/filevault_tests.rs; the
# install and restart flows of that file are `test_macos_apply`'s.
#
# Tests:
#   test_filevault_off_restarts_by_the_install_and_asks_nothing_more -- `Restart.BY_INSTALL` after one look. Catches the account
#       checked on a Mac that needs no authenticated restart.
#   test_a_fdesetup_that_fails_fails_the_look_with_its_step_named -- `fdesetup status`, `supportsauthrestart` and `list` each
#       failing, by exit code and by deadline, `macos_look_failed`. Catches a failed look read as FileVault off.
#   test_the_property_list_escapes_what_xml_would_read_otherwise -- the five escaped characters, a tab and non-ASCII kept, the exact
#       bytes. Catches a password that is read back as another one by `fdesetup`.
#   test_a_password_the_property_list_cannot_carry_is_refused_without_naming_it -- each control character, DEL, a C1 control, U+FFFE,
#       U+FFFF and bytes that are no UTF-8, the error holding none of the password. Catches a password written into a list that
#       XML would refuse or change.
#   test_the_property_list_never_prints_itself -- its text form says only that it is withheld. Catches a log line that holds it.
#   test_a_failed_authenticated_restart_says_its_step_and_exit_code_alone -- the one line said and the failure for a non-zero exit, a
#       deadline and a start that failed. Catches a password in the line or the error.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.say import KeptSay
from hostkeeper_daemon_mac.update_account import Password, UpdateAccount
from hostkeeper_launchd.launchctl import LaunchctlOutput
from hostkeeper_launchd.stdin_process import StdinError

from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.mac_tools import FDESETUP
from hostkeeper_daemon_maintenance.macos_filevault import Restart, RestartPlist, authrestart, restart_of
from hostkeeper_daemon_maintenance.macos_installers import FakeInstallers
from hostkeeper_daemon_maintenance.testing_macos import FDESETUP_LIST, bytes_of, filevault_on
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure
from hostkeeper_daemon_maintenance.words import words


def _account(password: List[UInt8]) -> UpdateAccount:
    return UpdateAccount(String("hkupdate"), Password(password.copy()))


def _between(a: Int, b: Int, c: Int) -> List[UInt8]:
    """`s3cr3t`, the bytes `a`, `b` and (when `c` is above 0x20) `c`, then `word`."""
    var out = bytes_of("s3cr3t")
    out.append(UInt8(a))
    out.append(UInt8(b))
    if c > 0x20:
        out.append(UInt8(c))
    out.extend(bytes_of("word"))
    return out^


def _error_of(plist_of: List[UInt8]) -> Optional[KindError]:
    try:
        _ = RestartPlist.of(_account(plist_of))
    except e:
        return Optional[KindError](e^)
    return None


# Proves FileVault off answers `Restart.BY_INSTALL` after `fdesetup status` alone. Catches the account checked on a Mac that needs
# no authenticated restart.
def test_filevault_off_restarts_by_the_install_and_asks_nothing_more() raises:
    var tool = KeyedToolRunner()
    tool.always(FDESETUP, args("status"), success("FileVault is Off.\n"))
    assert_equal(restart_of(tool, _account(bytes_of("pw"))), Restart.BY_INSTALL)
    assert_equal(len(tool.calls()), 1)
    filevault_on(tool)
    assert_equal(restart_of(tool, _account(bytes_of("pw"))), Restart.AUTHENTICATED)
    assert_equal(len(tool.calls()), 4)


# Proves each of the three looks failing, by exit code or by deadline, fails `macos_look_failed` with its step named. Catches a
# failed look read as FileVault off.
def test_a_fdesetup_that_fails_fails_the_look_with_its_step_named() raises:
    var steps = List[String]()
    steps.append("status")
    steps.append("supportsauthrestart")
    steps.append("list")
    for i in range(len(steps)):
        var tool = KeyedToolRunner()
        filevault_on(tool)
        tool.always(FDESETUP, args(steps[i]), exited(4, "", "denied\n"))
        var seen = KindError.failed("", "")
        try:
            _ = restart_of(tool, _account(bytes_of("pw")))
        except e:
            seen = e^
        assert_equal(seen, KindError.failed("macos_look_failed", "fdesetup " + steps[i] + " failed with exit code 4: denied"))
        tool.always_failure(FDESETUP, args(steps[i]), ToolFailure.timed_out())
        try:
            _ = restart_of(tool, _account(bytes_of("pw")))
        except e:
            seen = e^
        assert_equal(
            seen,
            KindError.failed("macos_look_failed", "fdesetup " + steps[i] + " did not finish within its deadline"),
        )


# Proves the five characters XML escapes are written as entities, a tab and non-ASCII text are kept, and the whole list is the exact
# bytes Apple's layout gives. Catches a password that is read back as another one by `fdesetup`.
def test_the_property_list_escapes_what_xml_would_read_otherwise() raises:
    var plist = RestartPlist.of(_account(bytes_of("a&b<c>d\"e'f\tgé")))
    var expected = String(
        '<?xml version="1.0" encoding="UTF-8"?>\n',
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n',
        '<plist version="1.0">\n<dict>\n\t<key>Username</key>\n\t<string>hkupdate</string>\n',
        "\t<key>Password</key>\n\t<string>a&amp;b&lt;c&gt;d&quot;e&apos;f\tgé</string>\n</dict>\n</plist>\n",
    )
    assert_true(plist.bytes() == bytes_of(expected))


# Proves a password with a control character, DEL, a C1 control, U+FFFE, U+FFFF or bytes that are no UTF-8 is refused, the error
# holding none of the password. Catches a password written into a list that XML would refuse or change.
def test_a_password_the_property_list_cannot_carry_is_refused_without_naming_it() raises:
    var bad = List[List[UInt8]]()
    bad.append(bytes_of("s3cr3t\nword"))
    bad.append(bytes_of("s3cr3t\rword"))
    bad.append(bytes_of("s3cr3t\x01word"))
    bad.append(bytes_of("s3cr3t\x7fword"))
    bad.append(_between(0xC2, 0x85, 0x20))
    bad.append(_between(0xEF, 0xBF, 0xBE))
    bad.append(_between(0xEF, 0xBF, 0xBF))
    var not_utf8 = bytes_of("s3cr3t")
    not_utf8.append(UInt8(0xFF))
    bad.append(not_utf8^)
    for i in range(len(bad)):
        var refused = _error_of(bad[i])
        assert_true(Bool(refused))
        assert_equal(refused.value().reason, "filevault_not_ready")
        assert_false("s3cr3t" in refused.value().detail)
    assert_false(Bool(_error_of(bytes_of("s3cr3t\tword"))))


# Proves the property list's text form says only that it is withheld. Catches a log line that holds it.
def test_the_property_list_never_prints_itself() raises:
    assert_equal(String(RestartPlist.of(_account(bytes_of("secret")))), "RestartPlist(withheld)")


# Proves a failed authenticated restart says one line and fails with the step and the exit code alone, whether it exited non-zero,
# did not finish or did not start. Catches a password in the line or the error.
def test_a_failed_authenticated_restart_says_its_step_and_exit_code_alone() raises:
    var plist = RestartPlist.of(_account(bytes_of("secret")))
    var installers = FakeInstallers()
    var say = KeptSay()
    var wanted = words("authrestart", "-inputplist")
    installers.then(wanted, LaunchctlOutput.exit(9, "secret"))
    installers.then_error(wanted, StdinError.timed_out("fdesetup authrestart"))
    installers.then_error(wanted, StdinError.spawn("fdesetup authrestart", "denied"))
    var failures = List[String]()
    for _ in range(3):
        try:
            authrestart(installers, plist, say)
        except e:
            assert_equal(e.reason, "filevault_authrestart_failed")
            failures.append(e.detail)
    assert_equal(
        failures,
        words(
            "fdesetup authrestart: the program exited with code 9",
            "fdesetup authrestart: the program did not finish within its deadline and was killed",
            "fdesetup authrestart: the program could not be started: denied",
        ),
    )
    assert_equal(say.lines(), failures)
    for line in say.lines():
        assert_false("secret" in line)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
