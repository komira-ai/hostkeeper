# =============================================================================
# test_ssh_setup_rollback.mojo -- a change that does not hold is rolled back and sshd reads the files again; passwords and other
# accounts are held to the rules.
# =============================================================================
#
# The port of the middle of crates/hostkeeper-daemon/src/ssh_setup_tests.rs, over `testing_host.FakeHost` and its `Rig`.
#
# Ported: a_write_that_fails_is_rolled_back_and_sshd_reads_the_files_again, a_failed_reload_restores_the_previous_files,
# a_file_that_cannot_be_put_back_is_logged, no_banner_after_the_reload_restores_the_files,
# a_stock_line_that_wins_is_reported_and_nothing_stays, passwords_off_is_applied_when_every_password_has_a_key,
# another_accounts_changed_settings_put_the_files_back, an_account_with_keys_that_is_unchanged_is_fine.
# Not ported: nothing of these. (The first half is in test_ssh_setup_apply.mojo, the revert in test_ssh_setup_revert.mojo.)
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_ssh.testing_host import Rig, access, account, stock
from hostkeeper_steps._sys import mkdir_p, read_file, read_text


def _l(words: List[String]) -> List[String]:
    return words.copy()


def _tail(calls: List[String], n: Int) -> List[String]:
    var out = List[String]()
    for i in range(len(calls) - n, len(calls)):
        out.append(calls[i].copy())
    return out^


# Proves a file that cannot be written puts everything back, says so when a file cannot be put back, and has sshd read the files
# again.
# Catches: a failed write left half done; a restore that fails silently; a rollback that does not reload.
def test_a_write_that_fails_is_rolled_back_and_sshd_reads_the_files_again() raises:
    var rig = Rig("ssh-write-fail")
    mkdir_p(rig.paths.drop_in())
    var report = rig.apply(access(1))
    assert_equal(report.state, "config_invalid")
    assert_equal(report.detail, "write")
    var lines = rig.log.lines()
    assert_true(lines[0].startswith("error: ssh: not restored: ") and "10-hostkeeper.conf" in lines[0], lines[0])
    var calls = rig.host.calls()
    assert_equal(calls[len(calls) - 1], "reload")


# Proves a reload that fails puts the previous files back, byte for byte, reloads again, and reports `reload_failed`; and that when
# that second reload fails too the log says so.
# Catches: a rollback that leaves the new bytes; one that does not reload; a second reload failure that is not logged.
def test_a_failed_reload_restores_the_previous_files() raises:
    var rig = Rig("ssh-reload-fail")
    _ = rig.apply(access(1))
    var before = read_file(rig.paths.drop_in())
    var next = access(2)
    next.password_auth = "off"
    rig.host.set_reload_failures(1)
    var report = rig.apply(next)
    assert_equal(report.state, "reload_failed")
    assert_equal(report.detail, "reload")
    assert_equal(report.applied_generation, UInt64(2))
    assert_equal(read_file(rig.paths.drop_in()), before)
    assert_equal(_tail(rig.host.calls(), 2), _l(["reload", "reload"]))

    rig = Rig("ssh-reload-fail-twice")
    rig.host.set_reload_failures(2)
    assert_equal(rig.apply(access(1)).state, "reload_failed")
    assert_equal(len(rig.files()), 0)
    assert_equal(rig.log.lines()[0], "error: ssh: sshd is not reloaded after the files were put back: no")


# Proves a reload after which a file cannot be put back (it was replaced by a directory) says which, in the log.
# Catches: a file left changed without a word in the log.
def test_a_file_that_cannot_be_put_back_is_logged() raises:
    var rig = Rig("ssh-sabotage")
    _ = rig.apply(access(1))
    var next = access(2)
    next.password_auth = "off"
    rig.host.set_reload_failures(1)
    rig.host.set_sabotage(rig.paths.ca_keys())
    assert_equal(rig.apply(next).state, "reload_failed")
    var lines = rig.log.lines()
    assert_true(lines[1].startswith("error: ssh: not restored: "), lines[1])


# Proves a banner that does not come after the reload puts the files back, reloads again and reports `reload_failed` with `banner`.
# Catches: a setup that takes a reload for good without a banner, or that does not reload after putting the files back.
def test_no_banner_after_the_reload_restores_the_files() raises:
    var rig = Rig("ssh-banner")
    rig.host.set_banner_fails(True)
    var report = rig.apply(access(1))
    assert_equal(report.state, "reload_failed")
    assert_equal(report.detail, "banner")
    assert_equal(len(rig.files()), 0)
    assert_equal(_tail(rig.host.calls(), 2), _l(["banner 127.0.0.1:22", "reload"]))


# Proves a stock configuration that wins over the drop-in is reported as shadowed with the keyword, and nothing stays: the files
# are put back.
# Catches: a shadowed trust line or password line taken for applied; files left behind after the report; a kbd setting that is
# already off refused.
def test_a_stock_line_that_wins_is_reported_and_nothing_stays() raises:
    var rig = Rig("ssh-shadowed")
    rig.host.set_shadow(True)
    var report = rig.apply(access(1))
    assert_equal(report.state, "shadowed_by_stock")
    assert_equal(report.detail, "trustedusercakeys")
    assert_equal(len(rig.files()), 0)

    rig = Rig("ssh-shadowed-passwords")
    rig.host.set_shadow_passwords(True)
    var record = access(1)
    record.password_auth = "off"
    report = rig.apply(record)
    assert_equal(report.state, "shadowed_by_stock")
    assert_equal(report.detail, "passwordauthentication")
    assert_equal(len(rig.files()), 0)

    rig = Rig("ssh-shadowed-kbd")
    record = access(1)
    record.password_auth = "off"
    rig.host.set_stock("root", stock().replace("kbdinteractiveauthentication yes", "kbdinteractiveauthentication no"))
    assert_equal(rig.apply(record).state, "applied", "kbd already off")


# Proves turning passwords off writes the two keywords and is applied when every account with a password has a key path (or is the
# login user), and that the other accounts' settings are otherwise held to what they were.
# Catches: a lock-out check that counts the login user or a keyed account; password keywords left in the drop-in after a record
# that keeps passwords.
def test_passwords_off_is_applied_when_every_password_has_a_key() raises:
    var rig = Rig("ssh-passwords-off")
    rig.host.set_accounts([account("root", False, True), account("alice", True, True), account("svc", False, False)])
    var record = access(1)
    record.password_auth = "off"
    var report = rig.apply(record)
    assert_equal(report.state, "applied")
    var drop_in = read_text(rig.paths.drop_in())
    assert_true(drop_in.endswith("PasswordAuthentication no\nKbdInteractiveAuthentication no\n"), drop_in)
    # Back to keep: the keywords go.
    _ = rig.apply(access(2))
    var again = read_text(rig.paths.drop_in())
    assert_false("PasswordAuthentication" in again)
    # The rig's scratch directory goes with the rig, which Mojo destroys after its last use: keep it to here.
    _ = rig^


# Proves an account other than the login user whose effective settings change, or that sshd can no longer print, puts the files back
# and reports `reload_failed` or `config_invalid`.
# Catches: a change to another account's login rules left in place; an unreadable account taken as unchanged.
def test_another_accounts_changed_settings_put_the_files_back() raises:
    var rig = Rig("ssh-others-changed")
    rig.host.set_accounts([account("alice", True, False)])
    rig.host.set_change_user("alice")
    var report = rig.apply(access(1))
    assert_equal(report.state, "reload_failed")
    assert_equal(report.detail, "account_settings")
    assert_equal(len(rig.files()), 0)

    rig = Rig("ssh-others-unreadable")
    rig.host.set_accounts([account("alice", True, False)])
    rig.host.set_fail_effective("alice", True)
    report = rig.apply(access(1))
    assert_equal(report.state, "config_invalid")
    assert_equal(report.detail, "sshd_config")
    assert_equal(len(rig.files()), 0)

    rig = Rig("ssh-login-unreadable")
    rig.host.set_fail_effective("root", True)
    report = rig.apply(access(1))
    assert_equal(report.state, "config_invalid")
    assert_equal(report.detail, "sshd_config")
    assert_equal(len(rig.files()), 0)


# Proves an account's settings the drop-in does not touch are left alone and the setup is applied: an account with keys whose
# settings are the same before and after.
# Catches: a comparison that refuses an account whose settings did not change (the login user listed twice among the accounts).
def test_an_account_with_keys_that_is_unchanged_is_fine() raises:
    var rig = Rig("ssh-others-same")
    rig.host.set_accounts([account("alice", True, True), account("root", True, True)])
    assert_equal(rig.apply(access(1)).state, "applied")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
