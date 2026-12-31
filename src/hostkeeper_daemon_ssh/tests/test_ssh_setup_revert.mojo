# =============================================================================
# test_ssh_setup_revert.mojo -- a record with `enabled = false` removes the files and reloads; the report follows the last record.
# =============================================================================
#
# The port of the end of crates/hostkeeper-daemon/src/ssh_setup_tests.rs, over `testing_host.FakeHost` and its `Rig`.
#
# Ported: the_revert_removes_the_files_and_reloads, a_revert_with_nothing_to_remove_or_no_unit_reloads_nothing,
# a_revert_that_fails_puts_the_files_back, the_report_follows_the_last_record.
# Not ported: nothing of these. (The first halves are in test_ssh_setup_apply.mojo and test_ssh_setup_rollback.mojo.)
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false

from hostkeeper_daemon_ssh.ssh_host import UnitError
from hostkeeper_daemon_ssh.testing_host import Rig, access, exists, off
from hostkeeper_steps._sys import mkdir_p, write_private


def _l(words: List[String]) -> List[String]:
    return words.copy()


def _tail(calls: List[String], n: Int) -> List[String]:
    var out = List[String]()
    for i in range(len(calls) - n, len(calls)):
        out.append(calls[i].copy())
    return out^


# Proves a record with `enabled = false` removes the files, reloads, reads the banner and reports `disabled`, then is a no-op, then
# puts a file that came back away again, and a later enabling builds the list again.
# Catches: a revert that leaves files, skips the banner, repeats its work at the same generation, ignores a stray drop-in, or that
# keeps the held serials so the revoked list is not built again.
def test_the_revert_removes_the_files_and_reloads() raises:
    var rig = Rig("ssh-revert")
    _ = rig.apply(access(1))
    var report = rig.apply(off(2))
    assert_equal(report.state, "disabled")
    assert_equal(report.detail, "")
    assert_equal(report.applied_generation, UInt64(2))
    assert_equal(len(rig.files()), 0)
    var calls = rig.host.calls()
    assert_equal(_tail(calls, 2), _l(["reload", "banner 127.0.0.1:22"]))
    var lines = rig.log.lines()
    assert_equal(lines[len(lines) - 1], "ssh generation 2: disabled")

    var count = len(calls)
    _ = rig.apply(off(2))
    assert_equal(len(rig.host.calls()), count, "nothing to do")
    mkdir_p(rig.paths.config_dir)
    write_private(rig.paths.drop_in(), "stray\n".as_bytes())
    _ = rig.apply(off(2))
    assert_false(exists(rig.paths.drop_in()))

    _ = rig.apply(access(3))
    assert_equal(rig.host.count("revocations"), 2)


# Proves reverting a host with nothing set up reloads nothing, and reverting one with no unit removes the files and reloads nothing.
# Catches: a reload of a host that has nothing of ours; a revert that fails or reloads when the unit is gone.
def test_a_revert_with_nothing_to_remove_or_no_unit_reloads_nothing() raises:
    var rig = Rig("ssh-revert-nothing")
    assert_equal(rig.apply(off(1)).state, "disabled")
    assert_equal(len(rig.host.calls()), 0)

    rig = Rig("ssh-revert-no-unit")
    _ = rig.apply(access(1))
    rig.host.set_unit_error(UnitError.MISSING)
    assert_equal(rig.apply(off(2)).state, "disabled")
    assert_equal(len(rig.files()), 0)
    assert_equal(rig.host.count("reload"), 1)


# Proves a revert whose reload fails, whose banner does not come, or whose effective configuration cannot be read puts the files
# back; one whose files cannot be removed says so.
# Catches: a revert that leaves the host without its files after a failure; a failed removal reported as disabled.
def test_a_revert_that_fails_puts_the_files_back() raises:
    var rig = Rig("ssh-revert-reload")
    _ = rig.apply(access(1))
    rig.host.set_reload_failures(1)
    var report = rig.apply(off(2))
    assert_equal(report.state, "reload_failed")
    assert_equal(report.detail, "reload")
    assert_equal(len(rig.files()), 4)

    rig = Rig("ssh-revert-banner")
    _ = rig.apply(access(1))
    rig.host.set_banner_fails(True)
    report = rig.apply(off(2))
    assert_equal(report.state, "reload_failed")
    assert_equal(report.detail, "banner")
    assert_equal(len(rig.files()), 4)

    rig = Rig("ssh-revert-effective")
    _ = rig.apply(access(1))
    rig.host.set_fail_effective("root", False)
    report = rig.apply(off(2))
    assert_equal(report.state, "config_invalid")
    assert_equal(report.detail, "sshd_config")
    assert_equal(len(rig.files()), 4)

    rig = Rig("ssh-revert-write")
    mkdir_p(rig.paths.drop_in() + "/inside")
    report = rig.apply(off(1))
    assert_equal(report.state, "config_invalid")
    assert_equal(report.detail, "write")


# Proves the report follows the last record taken up, refused or not, and an unreadable fingerprint list is simply empty.
# Catches: a report that keeps the last applied record after a refusal; fingerprints that are not refreshed.
def test_the_report_follows_the_last_record() raises:
    var rig = Rig("ssh-report")
    rig.host.set_fingerprints(List[String]())
    var report = rig.apply(access(1))
    assert_equal(len(report.host_key_fingerprints), 0)
    rig.host.set_unit_error(UnitError.MISSING)
    report = rig.apply(access(2))
    assert_equal(report.applied_generation, UInt64(2))
    assert_equal(report.state, "sshd_missing")
    assert_equal(rig.log.lines(), _l(["ssh generation 1: applied", "error: ssh generation 2: sshd_missing (unit)"]))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
