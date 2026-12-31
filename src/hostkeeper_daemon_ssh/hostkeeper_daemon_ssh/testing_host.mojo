# =============================================================================
# testing_host.mojo -- the scripted sshd host and the rig of the setup's tests.
# =============================================================================
#
# The port of the `Fake`, `FakeHost` and `Rig` of crates/hostkeeper-daemon/src/ssh_setup_tests.rs: a host that answers `sshd -T`
# from the files on disk (the stock settings the test gives, plus the drop-in's trust lines and password lines once the drop-in
# is there, so a rule that reads the effective configuration after a change sees what the change made), that records what it was
# asked to do, and whose faults a test switches on; and the rig, which is the setup over that host and a scratch directory.
#
# Deviations from the Rust:
#   * `FakeHost` is a handle (its copies share one state behind an `ArcPointer` and a `SpinMutex`), so the test keeps a copy while
#     the setup owns another; the Rust shares an `Arc<FakeHost>`. The knobs of the Rust `Fake` struct are methods here (`set_*`),
#     as Mojo has no guard to reach into the state with.
#   * The `Rig` owns the setup and the scratch directory in one value; the log is a `hostkeeper_steps.fakes.Notes` behind an
#     `AlertSink` (the Rust `RecordingLog`), and the paths are below the scratch directory that `new` of `Scratch` makes.
#   * The Rust `check_config` asserts that the candidate holds `TrustedUserCAKeys`; here a candidate that does not is refused
#     with a reason and recorded in `problems()`, which a test holds empty.
#   * The files are read and written by the same `hostkeeper_steps._sys` calls the package uses; a read that fails is an empty text,
#     as the Rust `unwrap_or_default`.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_steps._sys import geteuid, list_names, lstat, mkdir_p, read_text, unlink_if_there
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_ssh.link_seam import PushedSsh, SshReport
from hostkeeper_daemon_ssh.ssh_effective import Effective, Listen
from hostkeeper_daemon_ssh.ssh_files import Refused, SshPaths
from hostkeeper_daemon_ssh.ssh_host import SshAccount, SshHost, SshdUnit, UnitError
from hostkeeper_daemon_ssh.ssh_setup import SshSetup

comptime ED = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
"""A CA key the tests push."""


def stock() -> String:
    """The stock `sshd -T` text of an account the test gave no other: a root that logs in by key, with passwords on."""
    return (
        String("port 22\n")
        + "listenaddress 0.0.0.0:22\n"
        + "pubkeyauthentication yes\n"
        + "authenticationmethods any\n"
        + "permitrootlogin prohibit-password\n"
        + "passwordauthentication yes\n"
        + "kbdinteractiveauthentication yes\n"
        + "usepam yes\n"
    )


def access(generation: UInt64) -> PushedSsh:
    """An enabled record at `generation`: login user root, principal `hk-host-web-04`, serials 3 and 9, passwords kept."""
    return PushedSsh(generation, True, [String(ED)], "root", "hk-host-web-04", [UInt64(3), UInt64(9)], "keep")


def off(generation: UInt64) -> PushedSsh:
    """The record of `access` with `enabled` false."""
    var record = access(generation)
    record.enabled = False
    return record^


def account(name: String, keyed: Bool, password: Bool) -> SshAccount:
    """An account of the host."""
    return SshAccount(name, keyed, password)


def exists(path: String) -> Bool:
    """Whether `path` is there (a failure to look is no)."""
    try:
        var found = lstat(path)
        return Bool(found)
    except:
        return False


def _read_or_empty(path: String) -> String:
    try:
        return read_text(path)
    except:
        return String()


struct _State(Movable):
    var lock: SpinMutex
    var unit: SshdUnit
    var unit_error: Optional[UnitError]
    var stock_users: List[String]
    var stock_texts: List[String]
    var accounts: List[SshAccount]
    var groups: List[String]
    var calls: List[String]
    var problems: List[String]
    var effective_calls: Int
    var start_fails: Bool
    var revocations_fail: Bool
    var candidate_fails: Bool
    var banner_fails: Bool
    var reload_failures: Int
    var sabotage: Optional[String]
    var fail_user: Optional[String]
    var fail_after_only: Bool
    var shadow: Bool
    var shadow_passwords: Bool
    var change_user: Optional[String]
    var fingerprints: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.unit = SshdUnit.service("ssh.service")
        self.unit_error = None
        self.stock_users = List[String]()
        self.stock_texts = List[String]()
        self.accounts = List[SshAccount]()
        self.groups = [String("root")]
        self.calls = List[String]()
        self.problems = List[String]()
        self.effective_calls = 0
        self.start_fails = False
        self.revocations_fail = False
        self.candidate_fails = False
        self.banner_fails = False
        self.reload_failures = 0
        self.sabotage = None
        self.fail_user = None
        self.fail_after_only = False
        self.shadow = False
        self.shadow_passwords = False
        self.change_user = None
        self.fingerprints = [String("SHA256:aaa")]


struct FakeHost(SshHost, Copyable, Movable):
    """A scripted sshd host over a set of paths. A handle: copies share one state. Everything it was asked to do is in `calls()`."""

    var _paths: SshPaths
    var _state: ArcPointer[_State]

    def __init__(out self, paths: SshPaths):
        self._paths = paths.copy()
        self._state = ArcPointer[_State](_State())

    # --- the knobs of a test ---

    def set_unit(self, unit: SshdUnit):
        """The unit sshd is run by."""
        self._state[].lock.lock()
        self._state[].unit = unit.copy()
        self._state[].unit_error = None
        self._state[].lock.unlock()

    def set_unit_error(self, error: UnitError):
        """The host finds no unit, for the reason `error`."""
        self._state[].lock.lock()
        self._state[].unit_error = Optional[UnitError](error)
        self._state[].lock.unlock()

    def set_stock(self, user: String, text: String):
        """What `sshd -T` prints for `user` before the drop-in is there."""
        self._state[].lock.lock()
        self._state[].stock_users.append(user)
        self._state[].stock_texts.append(text)
        self._state[].lock.unlock()

    def clear_stock(self):
        """Every account is back on the stock text."""
        self._state[].lock.lock()
        self._state[].stock_users = List[String]()
        self._state[].stock_texts = List[String]()
        self._state[].lock.unlock()

    def set_accounts(self, var accounts: List[SshAccount]):
        """The accounts of the host."""
        self._state[].lock.lock()
        self._state[].accounts = accounts^
        self._state[].lock.unlock()

    def set_start_fails(self, fails: Bool):
        """Whether starting the unit fails."""
        self._state[].lock.lock()
        self._state[].start_fails = fails
        self._state[].lock.unlock()

    def set_revocations_fail(self, fails: Bool):
        """Whether building the revoked list fails."""
        self._state[].lock.lock()
        self._state[].revocations_fail = fails
        self._state[].lock.unlock()

    def set_candidate_fails(self, fails: Bool):
        """Whether `sshd -t` refuses the candidate."""
        self._state[].lock.lock()
        self._state[].candidate_fails = fails
        self._state[].lock.unlock()

    def set_banner_fails(self, fails: Bool):
        """Whether no banner is read."""
        self._state[].lock.lock()
        self._state[].banner_fails = fails
        self._state[].lock.unlock()

    def set_reload_failures(self, count: Int):
        """The first `count` reloads fail."""
        self._state[].lock.lock()
        self._state[].reload_failures = count
        self._state[].lock.unlock()

    def set_sabotage(self, path: String):
        """A reload turns `path` into a directory, so a file cannot be put back there."""
        self._state[].lock.lock()
        self._state[].sabotage = Optional[String](path)
        self._state[].lock.unlock()

    def set_fail_effective(self, user: String, after_only: Bool):
        """`sshd -T` fails for `user`, only once the drop-in is there when `after_only`."""
        self._state[].lock.lock()
        self._state[].fail_user = Optional[String](user)
        self._state[].fail_after_only = after_only
        self._state[].lock.unlock()

    def set_shadow(self, shadow: Bool):
        """Whether a stock line wins over the drop-in's trust lines (they are not in the effective configuration)."""
        self._state[].lock.lock()
        self._state[].shadow = shadow
        self._state[].lock.unlock()

    def set_shadow_passwords(self, shadow: Bool):
        """Whether a stock line wins over the drop-in's password lines."""
        self._state[].lock.lock()
        self._state[].shadow_passwords = shadow
        self._state[].lock.unlock()

    def set_change_user(self, user: String):
        """The drop-in changes the settings of `user` (a deny line appears for it)."""
        self._state[].lock.lock()
        self._state[].change_user = Optional[String](user)
        self._state[].lock.unlock()

    def set_fingerprints(self, var fingerprints: List[String]):
        """The host key fingerprints sshd has."""
        self._state[].lock.lock()
        self._state[].fingerprints = fingerprints^
        self._state[].lock.unlock()

    # --- what the host did ---

    def calls(self) -> List[String]:
        """What the host was asked, in order: `start`, `revocations`, `check`, `reload` (`reload Socket` for another unit than a
        service), `banner host:port`."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def count(self, call: String) -> Int:
        """How many of the calls are `call`."""
        var n = 0
        for c in self.calls():
            if c == call:
                n += 1
        return n

    def effective_calls(self) -> Int:
        """How many times `sshd -T` was asked."""
        self._state[].lock.lock()
        var n = self._state[].effective_calls
        self._state[].lock.unlock()
        return n

    def problems(self) -> List[String]:
        """What the host found wrong with how it was used (a candidate without the CA key line); empty in a sound run."""
        self._state[].lock.lock()
        var out = self._state[].problems.copy()
        self._state[].lock.unlock()
        return out^

    def _record(self, call: String):
        self._state[].lock.lock()
        self._state[].calls.append(call)
        self._state[].lock.unlock()

    # --- SshHost ---

    def prepare(self, requested: String, passwords_off: Bool) raises Refused -> String:
        return requested

    def unit(self) raises UnitError -> SshdUnit:
        self._state[].lock.lock()
        var error = self._state[].unit_error.copy()
        var unit = self._state[].unit.copy()
        self._state[].lock.unlock()
        if error:
            raise error.value()
        return unit^

    def start(self, unit: SshdUnit) raises String:
        self._record("start")
        self._state[].lock.lock()
        var fails = self._state[].start_fails
        self._state[].lock.unlock()
        if fails:
            raise String("no")

    def reload(self, unit: SshdUnit) raises String:
        self._state[].lock.lock()
        if unit.kind == SshdUnit.SERVICE:
            self._state[].calls.append("reload")
        else:
            self._state[].calls.append("reload " + String(unit))
        var sabotage = self._state[].sabotage.copy()
        var fails = self._state[].reload_failures > 0
        if fails:
            self._state[].reload_failures -= 1
        self._state[].lock.unlock()
        if sabotage:
            try:
                _ = unlink_if_there(sabotage.value())
            except:
                pass
            try:
                mkdir_p(sabotage.value())
            except e:
                raise String("a directory in the way: " + String(e))
        if fails:
            raise String("no")

    def check_config(self, candidate: String) raises String:
        var text = String()
        try:
            text = read_text(candidate)
        except e:
            raise String("the candidate is not where sshd -t reads it: " + String(e))
        self._state[].lock.lock()
        self._state[].calls.append("check")
        var fails = self._state[].candidate_fails
        var sound = "TrustedUserCAKeys" in text
        if not sound:
            self._state[].problems.append("the candidate has no TrustedUserCAKeys: " + text)
        self._state[].lock.unlock()
        if not sound:
            raise String("the candidate has no TrustedUserCAKeys")
        if fails:
            raise String("no")

    def effective(self, user: String) raises String -> Effective:
        var installed = exists(self._paths.drop_in())
        self._state[].lock.lock()
        self._state[].effective_calls += 1
        var fails = False
        if self._state[].fail_user:
            fails = self._state[].fail_user.value() == user and (not self._state[].fail_after_only or installed)
        var text = stock()
        for i in range(len(self._state[].stock_users)):
            if self._state[].stock_users[i] == user:
                text = self._state[].stock_texts[i].copy()
        var shadow = self._state[].shadow
        var shadow_passwords = self._state[].shadow_passwords
        var changes = False
        if self._state[].change_user:
            changes = self._state[].change_user.value() == user
        self._state[].lock.unlock()
        if fails:
            raise String("no")
        if installed:
            var drop_in = _read_or_empty(self._paths.drop_in())
            if "PasswordAuthentication no" in drop_in and not shadow_passwords:
                text = text.replace("passwordauthentication yes", "passwordauthentication no").replace(
                    "kbdinteractiveauthentication yes", "kbdinteractiveauthentication no"
                )
            if not shadow:
                text += (
                    "trustedusercakeys "
                    + self._paths.ca_keys()
                    + "\nauthorizedprincipalsfile "
                    + self._paths.principals_template()
                    + "\nrevokedkeys "
                    + self._paths.revoked()
                    + "\n"
                )
            if changes:
                text += "denyusers zed\n"
        return Effective.parse(text)

    def groups(self, user: String) -> List[String]:
        self._state[].lock.lock()
        var out = self._state[].groups.copy()
        self._state[].lock.unlock()
        return out^

    def banner(self, address: Listen) raises String:
        self._record("banner " + address.host + ":" + String(address.port))
        self._state[].lock.lock()
        var fails = self._state[].banner_fails
        self._state[].lock.unlock()
        if fails:
            raise String("no")

    def accounts(self) -> List[SshAccount]:
        self._state[].lock.lock()
        var out = self._state[].accounts.copy()
        self._state[].lock.unlock()
        return out^

    def host_key_fingerprints(self) -> List[String]:
        self._state[].lock.lock()
        var out = self._state[].fingerprints.copy()
        self._state[].lock.unlock()
        return out^

    def revocations(self, ca_keys: List[String], serials: List[UInt64]) raises String -> List[UInt8]:
        self._record("revocations")
        self._state[].lock.lock()
        var fails = self._state[].revocations_fail
        self._state[].lock.unlock()
        if fails:
            raise String("no")
        var list = String()
        for i in range(len(serials)):
            if i > 0:
                list += ","
            list += String(serials[i])
        return List[UInt8](("krl:" + list + "\n").as_bytes())


struct Rig(Movable):
    """The setup over a `FakeHost` and the paths of a scratch directory, with the log it wrote to."""

    var host: FakeHost
    """A handle on the host the setup holds."""
    var setup: SshSetup[FakeHost, AlertSink]
    var paths: SshPaths
    var log: Notes
    var _dir: Scratch

    def __init__(out self, name: String) raises:
        """A rig in a new scratch directory `name`: the unit `ssh.service`, one group `root`, no accounts, one fingerprint."""
        self._dir = Scratch.new(name)
        self.paths = SshPaths(self._dir.join("sshd_config.d"), self._dir.join("hostkeeper"))
        self.host = FakeHost(self.paths)
        self.log = Notes()
        self.setup = SshSetup[FakeHost, AlertSink](self.host.copy(), self.paths.copy(), geteuid(), AlertSink.into(self.log))

    def apply(mut self, record: PushedSsh) raises -> SshReport:
        """Applies `record` and returns the report that follows."""
        self.setup.apply(record)
        var report = self.setup.report()
        if not report:
            raise Error("no report after a record")
        return report.take()

    def restarted(self) -> SshSetup[FakeHost, AlertSink]:
        """A second setup over the rig's host, paths and log: the daemon after a restart, holding nothing."""
        return SshSetup[FakeHost, AlertSink](self.host.copy(), self.paths.copy(), geteuid(), AlertSink.into(self.log))

    def files(self) -> List[String]:
        """The names of the files in the two directories of the setup, sorted."""
        var found = List[String]()
        for dir in [self.paths.config_dir, self.paths.own_dir]:
            try:
                for name in list_names(dir):
                    found.append(name)
            except:
                pass
        # Insertion sort: the names are few.
        for i in range(1, len(found)):
            var j = i
            while j > 0 and found[j - 1] > found[j]:
                var held = found[j].copy()
                found[j] = found[j - 1].copy()
                found[j - 1] = held^
                j -= 1
        return found^
