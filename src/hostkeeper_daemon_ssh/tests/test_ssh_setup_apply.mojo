# =============================================================================
# test_ssh_setup_apply.mojo -- the setup applies a record in the design's order, and refuses before any change what it must.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-daemon/src/ssh_setup_tests.rs, over `testing_host.FakeHost` (the Rust `FakeHost`)
# and its `Rig`: the setup over a scripted host and a scratch directory.
#
# Ported: the_first_record_is_applied_in_order, nothing_is_reported_before_a_record, new_revoked_serials_are_written,
# a_drifted_file_is_put_right_at_the_same_generation, a_refusal_before_a_change_touches_nothing,
# a_refused_record_waits_for_its_next_generation, a_failure_before_the_files_are_written_leaves_none.
# Not ported: nothing of these. (The rest of ssh_setup_tests.rs is in test_ssh_setup_rollback.mojo and test_ssh_setup_revert.mojo,
# ssh_setup_reload_tests.rs in test_ssh_setup_reload.mojo.)
#
# The Rust table of refusals holds closures over the record and the fake; here each case is a name and `_change` matches the
# name, an `if` chain over the same changes.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_ssh.link_seam import PushedSsh, SshReport
from hostkeeper_daemon_ssh.ssh_files import render_drop_in
from hostkeeper_daemon_ssh.ssh_host import UnitError
from hostkeeper_daemon_ssh.testing_host import ED, FakeHost, Rig, access, account, exists, stock
from hostkeeper_steps._sys import read_file, read_text, unlink, write_private


def _l(words: List[String]) -> List[String]:
    return words.copy()


def _tail(calls: List[String], n: Int) -> List[String]:
    var out = List[String]()
    for i in range(len(calls) - n, len(calls)):
        out.append(calls[i].copy())
    return out^


def _put(path: String, text: String) raises:
    write_private(path, text.as_bytes())


# Proves the first record is applied in the design's order: the unit is started, the revoked list built, the candidate checked,
# the files written (the bytes of the design), sshd reloaded and a banner read from the listening address; the report says
# `applied` at its generation with sshd's host key fingerprints and no detail, and the log says so.
# Catches: a setup that reorders the steps (a write before the check), writes other bytes than the design's, leaves the candidate
# behind, or reports without the fingerprints.
def test_the_first_record_is_applied_in_order() raises:
    var rig = Rig("ssh-first")
    var report = rig.apply(access(1))
    assert_equal(report, SshReport(1, "applied", [String("SHA256:aaa")], ""))
    assert_equal(rig.host.calls(), _l(["start", "revocations", "check", "reload", "banner 127.0.0.1:22"]))
    assert_equal(rig.files(), _l(["10-hostkeeper.conf", "principals.root", "revoked", "user_ca.pub"]))
    assert_equal(read_file(rig.paths.drop_in()), render_drop_in(rig.paths, False))
    assert_equal(read_text(rig.paths.ca_keys()), String(ED) + "\n")
    assert_equal(read_text(rig.paths.principals("root")), "hk-host-web-04\n")
    assert_equal(read_text(rig.paths.revoked()), "krl:3,9\n")
    assert_equal(rig.log.lines(), _l(["ssh generation 1: applied"]))
    assert_equal(len(rig.host.problems()), 0, "the candidate held the CA key line")
    assert_false(exists(rig.paths.candidate()), "the candidate is removed")


# Proves a daemon with nothing to report before it has taken up a record says nothing.
# Catches: a report made up before any record, which the coordinator would take for an applied one.
def test_nothing_is_reported_before_a_record() raises:
    var rig = Rig("ssh-silent")
    assert_false(Bool(rig.setup.report()))


# Proves a new list of revoked serials is built and written, at its generation, and a reload follows because a file changed.
# Catches: a setup that keeps the held list when the serials change, or writes it without reloading.
def test_new_revoked_serials_are_written() raises:
    var rig = Rig("ssh-serials")
    _ = rig.apply(access(1))
    var next = access(2)
    next.revoked_serials = [UInt64(3), UInt64(9), UInt64(12)]
    _ = rig.apply(next)
    assert_equal(read_text(rig.paths.revoked()), "krl:3,9,12\n")
    assert_equal(_tail(rig.host.calls(), 4), _l(["revocations", "check", "reload", "banner 127.0.0.1:22"]))


# Proves a file of an applied record that was changed or removed is put right at the next heartbeat of the same generation, and a
# file that is as it should be is not rewritten.
# Catches: a drift left until the next generation; a heartbeat that acts when nothing drifted; serials changed at the same
# generation that are not taken up.
def test_a_drifted_file_is_put_right_at_the_same_generation() raises:
    var rig = Rig("ssh-drift")
    _ = rig.apply(access(1))
    _put(rig.paths.ca_keys(), "ssh-ed25519 AAAA\n")
    _ = rig.apply(access(1))
    assert_equal(read_text(rig.paths.ca_keys()), String(ED) + "\n")
    assert_equal(rig.host.count("reload"), 2)
    unlink(rig.paths.revoked())
    _ = rig.apply(access(1))
    assert_true(len(read_file(rig.paths.revoked())) > 0, "the revoked list is back")
    var calls = len(rig.host.calls())
    _ = rig.apply(access(1))
    assert_equal(len(rig.host.calls()), calls, "nothing drifted")

    var serials = access(1)
    serials.revoked_serials = [UInt64(3), UInt64(9), UInt64(12)]
    _ = rig.apply(serials)
    var taken = read_text(rig.paths.revoked())
    assert_equal(taken, "krl:3,9,12\n", "other serials at the same generation are taken up too")
    # The rig's scratch directory goes with the rig, which Mojo destroys after its last use: keep it to here.
    _ = rig^


struct _Case(Copyable, Movable):
    var name: String
    var state: String
    var detail: String

    def __init__(out self, name: String, state: String, detail: String):
        self.name = name
        self.state = state
        self.detail = detail


def _change(name: String, mut record: PushedSsh, host: FakeHost):
    """The change of the case `name` to the record and the host."""
    if name == "no login user":
        record.login_user = String()
    elif name == "bad principal":
        record.principal = "root"
    elif name == "no unit":
        host.set_unit_error(UnitError.MISSING)
    elif name == "masked":
        host.set_unit_error(UnitError.MASKED)
    elif name == "no manager":
        host.set_unit_error(UnitError.NO_MANAGER)
    elif name == "no effective":
        host.set_fail_effective("root", False)
    elif name == "allowusers":
        host.set_stock("root", stock() + "allowusers alice\n")
    elif name == "denyusers":
        host.set_stock("root", stock() + "denyusers root\n")
    elif name == "allowgroups":
        host.set_stock("root", stock() + "allowgroups ops\n")
    elif name == "root login off":
        host.set_stock("root", stock().replace("prohibit-password", "no"))
    elif name == "password too":
        host.set_stock("root", stock().replace("methods any", "methods publickey,password"))
    elif name == "no pubkeys":
        host.set_stock("root", stock().replace("pubkeyauthentication yes", "pubkeyauthentication no"))
    elif name == "other account unreadable":
        host.set_accounts([account("alice", True, False)])
        host.set_fail_effective("alice", False)
    elif name == "a password without a key":
        record.password_auth = "off"
        host.set_accounts([account("bob", False, True), account("alice", True, True)])


# Proves every refusal before a change leaves the host untouched: no file, no start, no reload, and the report names the state and
# the keyword or class that failed, never an account: no login user, a record that cannot be written safely, no unit (missing,
# masked, no manager), an effective configuration sshd cannot print, each allow and deny list that keeps the login user out, and
# each setting that keeps a certificate from logging in.
# Catches: a refusal that happens after a start or a write; a state or detail that names the wrong keyword or an account; a refused
# record the log does not say with `error:` and its detail.
def test_a_refusal_before_a_change_touches_nothing() raises:
    var cases = List[_Case]()
    cases.append(_Case("no login user", "no_login_user", "login_user"))
    cases.append(_Case("bad principal", "config_invalid", "principal"))
    cases.append(_Case("no unit", "sshd_missing", "unit"))
    cases.append(_Case("masked", "unsupported", "unit_masked"))
    cases.append(_Case("no manager", "unsupported", "service_manager"))
    cases.append(_Case("no effective", "config_invalid", "sshd_config"))
    cases.append(_Case("allowusers", "blocked_by_allow_list", "allowusers"))
    cases.append(_Case("denyusers", "blocked_by_allow_list", "denyusers"))
    cases.append(_Case("allowgroups", "blocked_by_allow_list", "allowgroups"))
    cases.append(_Case("root login off", "cert_login_not_possible", "permitrootlogin"))
    cases.append(_Case("password too", "cert_login_not_possible", "authenticationmethods"))
    cases.append(_Case("no pubkeys", "cert_login_not_possible", "pubkeyauthentication"))
    cases.append(_Case("other account unreadable", "config_invalid", "sshd_config"))
    cases.append(_Case("a password without a key", "would_lock_out", "account_without_key"))
    for i in range(len(cases)):
        var name = cases[i].name.copy()
        var rig = Rig("ssh-refused")
        var record = access(5)
        _change(name, record, rig.host)
        var report = rig.apply(record)
        assert_equal(report.state, cases[i].state, name)
        assert_equal(report.detail, cases[i].detail, name)
        assert_equal(report.applied_generation, UInt64(5), name)
        assert_equal(len(rig.files()), 0, name + ": no file")
        assert_equal(len(rig.host.calls()), 0, name + ": no call")
        var lines = rig.log.lines()
        var line = lines[len(lines) - 1].copy()
        assert_true(line.startswith("error: ssh generation 5: "), name + ": " + line)
        assert_true(line.endswith("(" + cases[i].detail + ")"), name + ": " + line)


# Proves a refused record is not tried again at the same generation, and is at the next.
# Catches: a refusal retried at every heartbeat (sshd asked each time), or one never retried at the next generation.
def test_a_refused_record_waits_for_its_next_generation() raises:
    var rig = Rig("ssh-refused-once")
    rig.host.set_stock("root", stock() + "allowusers alice\n")
    assert_equal(rig.apply(access(1)).state, "blocked_by_allow_list")
    var asked = rig.host.effective_calls()
    rig.host.clear_stock()
    assert_equal(rig.apply(access(1)).state, "blocked_by_allow_list")
    assert_equal(rig.host.effective_calls(), asked)
    assert_equal(rig.apply(access(2)).state, "applied")


# Proves a start that fails, a list of revoked serials that cannot be made, a candidate that `sshd -t` refuses and a candidate that
# cannot be written each leave no file of the setup behind and name what failed.
# Catches: a file written before the checks; a candidate left behind; a candidate that cannot be written taken for a good one
# (`sshd -t` run on a file that is not there).
def test_a_failure_before_the_files_are_written_leaves_none() raises:
    var rig = Rig("ssh-pre-start")
    rig.host.set_start_fails(True)
    var report = rig.apply(access(1))
    assert_equal(report.state, "reload_failed")
    assert_equal(report.detail, "start")
    assert_equal(len(rig.files()), 0)

    rig = Rig("ssh-pre-krl")
    rig.host.set_revocations_fail(True)
    report = rig.apply(access(1))
    assert_equal(report.state, "config_invalid")
    assert_equal(report.detail, "revocations")
    assert_equal(len(rig.files()), 0)

    rig = Rig("ssh-pre-candidate")
    rig.host.set_candidate_fails(True)
    report = rig.apply(access(1))
    assert_equal(report.state, "config_invalid")
    assert_equal(report.detail, "sshd_t")
    assert_equal(len(rig.files()), 0, "the candidate is removed")
    assert_equal(rig.host.count("reload"), 0)

    rig = Rig("ssh-pre-candidate-write")
    _put(rig.paths.own_dir, "a file where the directory goes")
    report = rig.apply(access(1))
    assert_equal(report.state, "config_invalid")
    assert_equal(report.detail, "sshd_t")
    assert_equal(rig.host.count("check"), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
