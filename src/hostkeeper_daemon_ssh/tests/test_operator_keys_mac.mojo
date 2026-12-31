# =============================================================================
# test_operator_keys_mac.mojo -- the operator-keys sink on a Mac (Remote Login and ssh access made sure of), its per-host construction,
# and the redaction of the reasons it reports.
# =============================================================================
#
# Ports the Mac tests and the pure-function tests of crates/hostkeeper-daemon/src/operator_keys_tests.rs. A Mac's three programs are
# `ArgsToolRunner` handles keyed by their arguments (the Rust `FakeLaunchctl`), each keeping the calls it was given.
#
# Ported: a_mac_makes_sure_of_ssh_for_a_set_with_keys_and_not_for_the_empty_set, a_mac_that_cannot_turn_remote_login_on_fails_the_set,
# a_mac_that_cannot_allow_the_account_fails_the_set, a_sink_is_made_for_each_kind_of_host, a_reason_writes_the_home_as_a_tilde,
# a_reason_is_redacted_of_the_home_and_the_name, a_failure_that_names_the_account_and_its_home_reports_neither.
# Not ported: nothing in this file (a_poisoned_lock_does_not_stop_the_sink is listed in test_operator_keys_sets.mojo).
# Deviations: the Rust `FakeLaunchctl` is `ArgsToolRunner` here, and the Rust `always` is its `always`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.platform import PlatformKind
from hostkeeper_daemon_maintenance.tool_runner import ToolOutput
from hostkeeper_steps._sys import read_text
from hostkeeper_steps.fakes import Notes
from hostkeeper_wire.operator_keys import digest

from hostkeeper_daemon_ssh.link_seam import KeysRefusal, KeysReport, PushedKeys
from hostkeeper_daemon_ssh.login_account import USERS, Account, AccountError, AccountSource
from hostkeeper_daemon_ssh.mac_ssh import MacSsh
from hostkeeper_daemon_ssh.operator_keys import OperatorKeys, at_host, home_as_tilde, redact
from hostkeeper_daemon_ssh.testing_account import scratch_account
from hostkeeper_daemon_ssh.testing_keys import key
from hostkeeper_daemon_ssh.testing_tools import ArgsToolRunner

comptime Sink = OperatorKeys[Scripted, ArgsToolRunner, AlertSink]
"""The sink under test: scripted accounts, scripted Mac programs, a captured log."""


struct _Answer(Movable):
    var account: Account
    var error: Optional[AccountError]

    def __init__(out self, account: Account):
        self.account = account.copy()
        self.error = None


struct Scripted(AccountSource, Copyable, Movable):
    """An account source that answers what it was last told; copies share the answer."""

    var _cell: ArcPointer[_Answer]

    def __init__(out self, account: Account):
        self._cell = ArcPointer[_Answer](_Answer(account))

    def login_account(self) raises AccountError -> Account:
        if self._cell[].error:
            raise self._cell[].error.value().copy()
        return self._cell[].account.copy()

    def refuse(self, reason: String):
        """The next answers are a refusal."""
        self._cell[].error = Optional[AccountError](AccountError.refused(reason))

    def fail(self, reason: String):
        """The next answers are a failure."""
        self._cell[].error = Optional[AccountError](AccountError.failed(reason))

    def accept(self, account: Account):
        """The next answers are `account`."""
        self._cell[].account = account.copy()
        self._cell[].error = None


struct Rig(Movable):
    """A sink over a scratch home, and what it is made of."""

    var sink: Sink
    var account: Account
    var accounts: Scripted
    var log: Notes

    def __init__(out self, name: String, var mac: Optional[MacSsh[ArgsToolRunner]]) raises:
        self.account = scratch_account(name)
        self.accounts = Scripted(self.account)
        self.log = Notes()
        self.sink = Sink(self.accounts.copy(), mac^, AlertSink.into(self.log))

    def file(self) -> String:
        return self.account.home + "/.ssh/authorized_keys"

    def text(self) raises -> String:
        return read_text(self.file())

    def lines(self) -> List[String]:
        return self.log.lines()

    def last(self) -> String:
        var lines = self.log.lines()
        return lines[len(lines) - 1].copy()


def _rig(name: String) raises -> Rig:
    return Rig(name, Optional[MacSsh[ArgsToolRunner]]())


def _push(keys: List[String]) -> PushedKeys:
    return PushedKeys(digest(keys), keys.copy())


def _keys(fills: List[Int]) -> List[String]:
    var out = List[String]()
    for fill in fills:
        out.append(key(fill, "ops laptop"))
    return out^


def _short(set: PushedKeys) -> String:
    return String(set.digest[byte=:12])


def _report(digest: String, refused: Optional[KeysRefusal], failed: String) -> KeysReport:
    return KeysReport(digest, refused.copy(), failed)


def _none() -> Optional[KeysRefusal]:
    return Optional[KeysRefusal]()


def _refusal(digest: String, reason: String) -> Optional[KeysRefusal]:
    return Optional[KeysRefusal](KeysRefusal(digest, reason))


struct Macs(Movable):
    """A Mac's three programs, scripted so that the steps find Remote Login on and the account a member of the access group; each
    handle keeps the calls it was given."""

    var launchctl: ArgsToolRunner
    var dscl: ArgsToolRunner
    var dseditgroup: ArgsToolRunner

    def __init__(out self):
        self.launchctl = ArgsToolRunner()
        self.dscl = ArgsToolRunner()
        self.dseditgroup = ArgsToolRunner()

    def steps(self) -> MacSsh[ArgsToolRunner]:
        return MacSsh(self.launchctl.copy(), self.dscl.copy(), self.dseditgroup.copy(), 20)


def _print() -> List[String]:
    return ["print", "system/com.openssh.sshd"]


def _enable() -> List[String]:
    return ["enable", "system/com.openssh.sshd"]


def _members() -> List[String]:
    return [".", "-read", "/Groups/com.apple.access_ssh", "GroupMembership"]


def _add() -> List[String]:
    return ["-o", "edit", "-a", "ops", "-t", "user", "com.apple.access_ssh"]


def _mac_rig(name: String, macs: Macs) raises -> Rig:
    return Rig(name, Optional[MacSsh[ArgsToolRunner]](macs.steps()))


def _account(name: String, home: String) -> Account:
    return Account(name, 501, 20, home)


# Proves on a Mac a set with keys makes sure of Remote Login and the account's ssh access after the file, and the empty set runs none of
# it. Catches a Mac sink that runs the steps for the empty set, or one that skips them for a set with keys.
def test_a_mac_makes_sure_of_ssh_for_a_set_with_keys_and_not_for_the_empty_set() raises:
    var macs = Macs()
    macs.launchctl.always(_print(), ToolOutput.success("loaded\n"))
    macs.dscl.always(_members(), ToolOutput.success("GroupMembership: ops\n"))
    var rig = _mac_rig("mac_ensure", macs)
    rig.sink.apply(_push(List[String]()))
    assert_true(len(macs.launchctl.calls()) == 0)
    assert_true(len(macs.dscl.calls()) == 0)
    var set = _push(_keys([1]))
    rig.sink.apply(set)
    assert_equal(len(macs.launchctl.calls()), 1)
    assert_equal(len(macs.dscl.calls()), 1)
    assert_equal(len(macs.dseditgroup.calls()), 0)
    assert_equal(rig.sink.report().digest, set.digest)


# Proves a Mac whose Remote Login cannot be turned on fails the set after the file is written: the report holds no digest and says why,
# and the coordinator's next send, with Remote Login on, puts it in force with the file unchanged. Catches a failed step that rolls the
# file back or leaves the failure reported after the set is in force.
def test_a_mac_that_cannot_turn_remote_login_on_fails_the_set() raises:
    var macs = Macs()
    macs.launchctl.always(_print(), ToolOutput.exit(113, "Could not find service\n"))
    macs.launchctl.always(_enable(), ToolOutput.exit(1, "denied\n"))
    macs.dscl.always(_members(), ToolOutput.success("GroupMembership: ops\n"))
    var rig = _mac_rig("mac_fails", macs)
    var set = _push(_keys([1]))
    rig.sink.apply(set)
    var failed = "Remote Login is not on: launchctl enable of sshd failed with exit code 1: denied"
    assert_equal(rig.sink.report(), _report("", _none(), failed))
    assert_true(set.keys[0] in rig.text())
    var lines = rig.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "error: operator keys " + _short(set) + " are not in force: " + failed)
    macs.launchctl.always(_print(), ToolOutput.success("loaded\n"))
    rig.sink.apply(set)
    assert_equal(rig.sink.report().digest, set.digest)
    assert_equal(rig.sink.report().failed, "")


# Proves a Mac whose login account may not use ssh (the access group exists and `dseditgroup` fails) fails the set, with the account's
# name nowhere in the reason. Catches a reason that carries the account's name or the tool's standard error.
def test_a_mac_that_cannot_allow_the_account_fails_the_set() raises:
    var macs = Macs()
    macs.launchctl.always(_print(), ToolOutput.success("loaded\n"))
    macs.dscl.always(_members(), ToolOutput.success("GroupMembership: other\n"))
    macs.dseditgroup.always(_add(), ToolOutput.exit(66, "not authorized\n"))
    var rig = _mac_rig("mac_access", macs)
    rig.sink.apply(_push(_keys([1])))
    var report = rig.sink.report()
    assert_equal(
        report.failed,
        "the login account is not allowed to use ssh: dseditgroup add to the ssh access group failed with exit code 66",
    )
    assert_false("ops" in report.failed)
    assert_equal(report.digest, "")


# Proves a sink is made for each kind of host and starts with nothing in force: no program is run and no file is read until a set comes,
# and only a Mac's sink holds the Mac's steps. Catches a Linux sink that holds Mac steps, or a Mac sink that has none.
def test_a_sink_is_made_for_each_kind_of_host() raises:
    var kinds = [PlatformKind.LINUX, PlatformKind.OPENRC, PlatformKind.MACOS]
    for kind in kinds:
        var sink = at_host(kind, AlertSink.into(Notes()))
        assert_equal(sink.report(), _report("", _none(), ""), msg=String(kind))
        assert_equal(Bool(sink.mac), kind == PlatformKind.MACOS, msg=String(kind))


# Proves a reason has the account's home written `~`, and that a home of `/` (or none) leaves the reason as it is rather than writing
# every `/` as `~`. Catches a home of `/` that turns every slash into a tilde, and an empty home that matches everywhere.
def test_a_reason_writes_the_home_as_a_tilde() raises:
    var reason = String(USERS) + "/admin/.ssh is not a directory"
    assert_equal(home_as_tilde(reason, _account("admin", String(USERS) + "/admin")), "~/.ssh is not a directory")
    assert_equal(home_as_tilde(reason, _account("admin", "/")), reason)
    assert_equal(home_as_tilde(reason, _account("admin", "")), reason)


# Proves `redact` writes the account's home `~` and its name `the login account`, the home first (it holds the name), and leaves an empty
# name and a home of `/` alone. Catches a name replaced before the home, which leaves a half-written path.
def test_a_reason_is_redacted_of_the_home_and_the_name() raises:
    var home = String(USERS) + "/admin"
    var reason = home + "/.ssh: record admin is gone"
    assert_equal(redact(reason, _account("admin", home)), "~/.ssh: record the login account is gone")
    assert_equal(redact(reason, _account("", "/")), reason)


# Proves a reason that holds the account's name and home reaches the report without them: the `dseditgroup` step gives its exit code
# alone though its standard error names both, and a `launchctl` step's standard error that names both is redacted before it is reported
# and logged. Catches a failure reason that sent the account's name or home to the coordinator.
def test_a_failure_that_names_the_account_and_its_home_reports_neither() raises:
    var macs = Macs()
    var rig = _mac_rig("mac_names", macs)
    var said = "ops at " + rig.account.home + "\n"
    macs.launchctl.always(_print(), ToolOutput.success("loaded\n"))
    macs.dscl.always(_members(), ToolOutput.success("GroupMembership: other\n"))
    macs.dseditgroup.always(_add(), ToolOutput.exit(66, said))
    var set = _push(_keys([1]))
    rig.sink.apply(set)
    var expected = "the login account is not allowed to use ssh: dseditgroup add to the ssh access group failed with exit code 66"
    assert_equal(rig.sink.report().failed, expected)
    assert_equal(rig.last(), "error: operator keys " + _short(set) + " are not in force: " + expected)

    macs.launchctl.always(_print(), ToolOutput.exit(113, ""))
    macs.launchctl.always(_enable(), ToolOutput.exit(1, said))
    rig.sink.apply(set)
    assert_equal(
        rig.sink.report().failed,
        "Remote Login is not on: launchctl enable of sshd failed with exit code 1: the login account at ~",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
