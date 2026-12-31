# =============================================================================
# test_ssh_host_mac_apply.mojo -- a Mac's sshd setup end to end: the record applied for the one administrator, Remote Login ensured
# (and loaded again after a restart), a revert, a missing Include, and a drifted file put right.
# =============================================================================
#
# The port of the first half of crates/hostkeeper-daemon/src/ssh_host_mac_tests.rs, over the scripted `launchctl` and `dscl`
# (`testing_tools.ArgsToolRunner`), the scripted process port for `sshd`, `id` and `ssh-keygen` (`testing_runner.ArgvRunner`), a
# scratch `sshd_config` and scratch directories, with `SshSetup` driven through `MacHost`. The banner is read from a listener on
# 127.0.0.1 (port 0) that a thread of this process serves until the test's `Mac` is gone; it never sleeps, and no test asserts a time.
#
# Ported: a_mac_applies_the_record_for_its_one_administrator, a_mac_that_lost_remote_login_gets_it_back,
# a_remote_login_that_cannot_be_loaded_is_reload_failed_and_writes_nothing,
# a_restarted_daemon_ensures_remote_login_again_without_writing_a_file, a_revert_removes_the_files_and_leaves_remote_login_on,
# a_mac_without_the_include_stays_untrusted_and_nothing_is_run, a_mac_with_no_named_login_user_has_a_drifted_file_put_right.
# Not ported: nothing of this half; the other tests of the Rust file are in test_ssh_host_mac_prepare.mojo and
# test_ssh_host_mac_host.mojo.
#
# Differences from the Rust harness (the assertions are the same):
# - The Rust `Runner` answers `sshd -T` from the files on disk; `ArgvRunner` answers by argv, so `sshd -T` for alice answers the
#   stock settings once and then the stock settings with the drop-in's trust lines for every later run (the drop-in is in place from
#   the first install on, in each test that runs more than once).
# - The Rust fake's `always` replaces an answer; `ArgsToolRunner.on` queues one, so `Mac` keeps the script of `dscl` as a list and
#   makes the runner again from it when an answer is replaced, and likewise `launchctl` when Remote Login is made not loaded. The call
#   history of the replaced runner starts again, so the restart test counts the four calls of its second run (print, enable,
#   bootstrap, print) instead of the difference of two lengths, and the modification times are compared by inode and nanoseconds.
# - The Rust `Runner` answers `sshd -T` for any user; `ArgvRunner` knows `alice` and `root` (the two users the setup asks for).
# - `MacHost` is not shared (no `Arc`): the `host` method of `Mac` builds one over the same runner handles each time.
# =============================================================================

from async_rt.reactor.socket_io import try_io_write
from async_rt.runtime.named_thread import ThreadBody
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from atomic_alias import AtomicI32
from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_true
from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.testing_signal import Slot
from hostkeeper_daemon.testing_threads import start_detached
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput
from hostkeeper_daemon_ssh.link_seam import PushedSsh, SshReport
from hostkeeper_daemon_ssh.login_account import USERS
from hostkeeper_daemon_ssh.mac_tools import TOOL_DEADLINE_SECS
from hostkeeper_daemon_ssh.ssh_files import Refused, SshPaths, SshState
from hostkeeper_daemon_ssh.ssh_host import Tools
from hostkeeper_daemon_ssh.ssh_host_mac import MacHost
from hostkeeper_daemon_ssh.ssh_setup import SshSetup
from hostkeeper_daemon_ssh.testing_runner import ArgvRunner, ok
from hostkeeper_daemon_ssh.testing_tools import ArgsToolRunner
from hostkeeper_steps._sys import geteuid, join, list_names, lstat, mkdir_p, read_text, unlink_if_there, write_private, yield_now
from hostkeeper_steps.fakes import Notes, scratch

comptime STOCK_CONFIG = "# stock\nInclude /etc/ssh/sshd_config.d/*\nUsePAM yes\n"
comptime ED = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
comptime SSHD = "/usr/sbin/sshd"
comptime ID = "/usr/bin/id"
comptime SERVICE = "system/com.openssh.sshd"
comptime BANNER = "SSH-2.0-OpenSSH_10.3\r\n"
comptime Host = MacHost[ArgvRunner, ArgsToolRunner, AlertSink]
"""A Mac's host over the scripted runners of a test."""


def _b(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _access_read() -> List[String]:
    """The `dscl` read of the ssh access group."""
    return [".", "-read", "/Groups/com.apple.access_ssh", "GroupMembership", "NestedGroups"]


def _print_call() -> List[String]:
    """The `launchctl print` of Remote Login."""
    return ["print", SERVICE]


def _dump(lists: List[List[String]]) -> String:
    """Every argument list as one line, the lines joined by `|`: what a test compares."""
    var out = String()
    for words in lists:
        for word in words:
            out += word + " "
        out += "|"
    return out^


def _same(got: List[List[String]], want: List[List[String]], what: String) raises:
    """Both hold the same argument lists, in order."""
    assert_equal(_dump(got), _dump(want), what)


struct _Stop(Movable):
    """Set to 1 when the Mac is gone: the banner thread ends."""

    var done: AtomicI32

    def __init__(out self):
        self.done = AtomicI32(Int32(0))


def _write_banner(fd: Int32):
    """Writes the banner to the connection `fd` and closes it; a peer that is gone is not an error."""
    var stream = TcpStream(fd)
    var data = _b(BANNER)
    var sent = 0
    while sent < len(data):
        var put = try_io_write(stream.fd(), Span(data)[sent:])
        if put.is_error():
            break
        if put.is_ready():
            sent += Int(put.value())
        else:
            yield_now()
    _ = stream^


struct _BannerServer(ThreadBody, Movable):
    """The banner of sshd: every connection to the loopback listener is written `SSH-2.0-OpenSSH_10.3` and closed, until the
    Mac is gone."""

    var listener: TcpListener
    var stop: ArcPointer[_Stop]

    def __init__(out self, var listener: TcpListener, stop: ArcPointer[_Stop]):
        self.listener = listener^
        self.stop = stop.copy()

    def run(mut self) raises:
        while self.stop[].done.load() == Int32(0):
            var taken = self.listener.try_accept()
            if taken.is_ready():
                _write_banner(Int32(Int(taken.value())))
            elif taken.is_error():
                return
            else:
                yield_now()


@fieldwise_init
struct _Entry(Copyable, Movable):
    """One scripted answer of `dscl`: ok (kind 0), an exit code with a message (1), or a tool that cannot run (2)."""

    var args: List[String]
    var kind: Int
    var code: Int
    var text: String


def _install(runner: ArgsToolRunner, entries: List[_Entry]):
    """Queues `entries` on `runner`, in order."""
    for entry in entries:
        if entry.kind == 0:
            runner.on(entry.args.copy(), ToolOutput.success(entry.text))
        elif entry.kind == 1:
            runner.on(entry.args.copy(), ToolOutput.exit(entry.code, entry.text))
        else:
            runner.on_failure(entry.args.copy(), ToolFailure.spawn("no such program"))


def _runner(paths: SshPaths, port: UInt16) -> ArgvRunner:
    """The process port: `sshd -T` answers the stock settings, then (once the drop-in is in place) the stock settings and the
    drop-in's trust lines for every later run; `sshd -T` for `root` answers the stock settings; `id -Gn alice` gives its
    groups; every other run exits 0 with nothing."""
    var runner = ArgvRunner()
    var spec = "user=alice,host=localhost,addr=127.0.0.1"
    var stock = "port " + String(port) + "\nlistenaddress 127.0.0.1:" + String(port)
    stock += "\npubkeyauthentication yes\nauthenticationmethods any\npermitrootlogin prohibit-password\n"
    stock += "passwordauthentication yes\nkbdinteractiveauthentication yes\nusepam yes\n"
    var full = stock + "trustedusercakeys " + paths.ca_keys() + "\nauthorizedprincipalsfile "
    full += paths.principals_template() + "\nrevokedkeys " + paths.revoked() + "\n"
    runner.on([SSHD, "-T", "-C", spec], ok(stock))
    runner.on([SSHD, "-T", "-C", spec], ok(full))
    # The revert's banner check asks for `root` (the drop-in is gone by then, so the stock settings).
    runner.on([SSHD, "-T", "-C", "user=root,host=localhost,addr=127.0.0.1"], ok(stock))
    runner.on([ID, "-Gn", "alice"], ok("alice admin staff\n"))
    return runner^


struct Mac(Movable):
    """A Mac under test: scripted tools, a scratch `sshd_config` and files, a home for `alice` with a key, and a loopback
    listener that is sshd's banner. `dscl` and `launchctl` are scripted from lists, so an answer given again replaces the
    earlier one, as the Rust fake's `always` does."""

    var dir: String
    var config: String
    var notes: Notes
    var runner: ArgvRunner
    var launchctl: ArgsToolRunner
    var dscl: ArgsToolRunner
    var dseditgroup: ArgsToolRunner
    var paths: SshPaths
    var tools: Tools
    var port: UInt16
    var stop: ArcPointer[_Stop]
    var script: List[_Entry]
    var not_loaded: Bool
    var denied: Bool

    def __init__(out self, dir: String, port: UInt16, stop: ArcPointer[_Stop]):
        self.dir = dir.copy()
        self.config = join(dir, "sshd_config")
        self.notes = Notes()
        var paths = SshPaths(join(dir, "sshd_config.d"), join(dir, "hostkeeper"))
        var tools = Tools.macos()
        tools.etc = join(dir, "etc")
        tools.work = join(dir, "krl-work")
        self.runner = _runner(paths, port)
        self.paths = paths^
        self.launchctl = ArgsToolRunner()
        self.dscl = ArgsToolRunner()
        self.dseditgroup = ArgsToolRunner()
        self.tools = tools^
        self.port = port
        self.stop = stop.copy()
        self.script = List[_Entry]()
        self.not_loaded = False
        self.denied = False

    def __del__(deinit self):
        self.stop[].done.store(Int32(1))

    def _publish(mut self):
        """Makes the `dscl` runner of the script."""
        self.dscl = ArgsToolRunner()
        _install(self.dscl, self.script)

    def _put(mut self, args: List[String], kind: Int, code: Int, text: String):
        """Replaces the answer of `args` in the script by one of `kind`."""
        var kept = List[_Entry]()
        for entry in self.script:
            if entry.args != args:
                kept.append(entry.copy())
        kept.append(_Entry(args.copy(), kind, code, text.copy()))
        self.script = kept^
        self._publish()

    def dscl_ok(mut self, args: List[String], stdout: String):
        """`dscl` with `args` exits 0 and prints `stdout`."""
        self._put(args, 0, 0, stdout)

    def dscl_exit(mut self, args: List[String], code: Int, stderr: String):
        """`dscl` with `args` exits `code` with `stderr`."""
        self._put(args, 1, code, stderr)

    def dscl_none(mut self, args: List[String]):
        """`dscl` with `args` cannot run."""
        self._put(args, 2, 0, "")

    def group(mut self, stdout: String):
        """The access group read prints `stdout`."""
        self.dscl_ok(_access_read(), stdout)

    def _rebuild_launchctl(mut self):
        """Scripts Remote Login: loaded; or, when `not_loaded`, not loaded once, then loaded, taking `enable` (or refusing it
        when `denied`) and `bootstrap`."""
        self.launchctl = ArgsToolRunner()
        if self.not_loaded:
            self.launchctl.on(_print_call(), ToolOutput.exit(113, "Could not find service: system/x"))
            if self.denied:
                self.launchctl.on(["enable", SERVICE], ToolOutput.exit(1, "denied"))
            else:
                self.launchctl.on(["enable", SERVICE], ToolOutput.success(""))
            self.launchctl.on(
                ["bootstrap", "system", "/System/Library/LaunchDaemons/ssh.plist"], ToolOutput.success("")
            )
        self.launchctl.on(_print_call(), ToolOutput.success("loaded\n"))

    def launchctl_not_loaded(mut self, denied: Bool = False):
        """Remote Login is not loaded once, and `enable` and `bootstrap` are taken (`enable` refused when `denied`). The call
        history of `launchctl` starts again."""
        self.not_loaded = True
        self.denied = denied
        self._rebuild_launchctl()

    def seed(mut self) raises:
        """The stock `sshd_config`, one visible administrator `alice` (uid 501) and a system account `_sshd`, no access group,
        and Remote Login loaded."""
        write_private(self.config, Span(_b(STOCK_CONFIG)))
        self.dscl_ok([".", "-list", USERS, "UniqueID"], "_sshd   75\nalice   501\nroot    0\n")
        self.dscl_ok([".", "-read", "/Groups/admin", "GroupMembership"], "GroupMembership: root alice\n")
        self.dscl_ok(
            [".", "-read", USERS + "/alice", "NFSHomeDirectory", "PrimaryGroupID", "IsHidden"],
            "NFSHomeDirectory: " + USERS + "/alice\nPrimaryGroupID: 20\nIsHidden: 0\n",
        )
        self.dscl_exit(_access_read(), 56, "<dscl_cl> DS Error: -14136 (eDSRecordNotFound)")
        var home = join(self.dir, "alice")
        mkdir_p(join(home, ".ssh"))
        write_private(join(join(home, ".ssh"), "authorized_keys"), Span(_b(ED + "\n")))
        self.dscl_ok([".", "-list", USERS, "NFSHomeDirectory"], "alice " + home + "\nroot /var/root\n")
        self._rebuild_launchctl()

    def host(self) -> Host:
        """A host over the runners as they are: a handle's copies share their scripts and histories."""
        return Host(
            self.runner.copy(),
            self.tools.copy(),
            self.launchctl.copy(),
            self.dscl.copy(),
            self.dseditgroup.copy(),
            self.config,
            AlertSink.into(self.notes),
            TOOL_DEADLINE_SECS,
        )

    def setup(self) -> SshSetup[Host, AlertSink]:
        """The sshd setup over a host of this Mac, logging where the host does."""
        return SshSetup(self.host(), self.paths.copy(), geteuid(), AlertSink.into(self.notes))

    def apply(self, mut setup: SshSetup[Host, AlertSink], record: PushedSsh) raises -> SshReport:
        """Applies `record` and gives the report."""
        setup.apply(record)
        var got = setup.report()
        if not got:
            raise Error("the setup has no report")
        return got.take()

    def files(self) raises -> List[String]:
        """The names of the files in the two directories, sorted."""
        var found = List[String]()
        for dir in [self.paths.config_dir, self.paths.own_dir]:
            try:
                for name in list_names(dir):
                    found.append(name)
            except:
                pass
        for i in range(1, len(found)):
            var j = i
            while j > 0 and found[j] < found[j - 1]:
                var held = found[j].copy()
                found[j] = found[j - 1].copy()
                found[j - 1] = held^
                j -= 1
        return found^

    def sshd_runs(self) -> List[String]:
        """What the process port ran, one line each, as `program words`."""
        return self.runner.lines()

    def stamp(self, path: String) raises -> String:
        """The inode and modification time of `path`: both change when a file is written."""
        var found = lstat(path)
        if not found:
            raise Error("no file at " + path)
        return String(found.value().inode) + "@" + String(found.value().mtime_ns)


def new_mac(name: String) raises -> Mac:
    """A Mac in a scratch directory `name`, with its banner listening."""
    var dir = scratch(test_tmpdir(), name)
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(8))
    var port = listener.local_port()
    var stop = ArcPointer[_Stop](_Stop())
    start_detached(String("hk-ssh-banner"), _BannerServer(listener^, stop), Slot[String]())
    var mac = Mac(dir, port, stop)
    mac.seed()
    return mac^


def access(generation: UInt64, user: String) -> PushedSsh:
    """The record of the Rust tests: the CA `ED`, the principal `hk-host-web-04`, passwords kept."""
    return PushedSsh(generation, True, [ED], user, "hk-host-web-04", List[UInt64](), "keep")


def report(state: String, detail: String, generation: UInt64) -> SshReport:
    """The report of `state` and `detail` for `generation`, with no host key."""
    return SshReport(generation, state, List[String](), detail)


def refusal(mac: Mac, requested: String, passwords_off: Bool = False) raises -> Refused:
    """What `prepare` refuses with; raises when it takes the record."""
    var host = mac.host()
    var found = Optional[Refused]()
    var user = String()
    try:
        user = host.prepare(requested, passwords_off)
    except e:
        found = Optional[Refused](e.copy())
    if not found:
        raise Error("taken: prepare gave the login user " + user)
    return found.take()


def prepared(mac: Mac, requested: String) raises -> String:
    """The login user `prepare` gives; raises with the refusal when it refuses."""
    var host = mac.host()
    try:
        return host.prepare(requested, False)
    except e:
        raise Error("refused: " + String(e))


def expect_refused(mac: Mac, requested: String, state: SshState, detail: String, passwords_off: Bool = False) raises:
    """`prepare` refuses with `state` and `detail`."""
    assert_equal(refusal(mac, requested, passwords_off), Refused(state, detail))


# Proves a record is taken up on a Mac in the design's order: Remote Login is checked (loaded, so only `launchctl print` runs), the
# login user is the single administrator the empty one stands for, the candidate is checked with `sshd -t`, the three files are
# written, there is no reload, and the banner is read from the listening address; the report says `applied`. Catches a Mac that
# announces `ssh-v1` and writes the files for the wrong account or not at all, or that reloads a launchd-started sshd.
def test_a_mac_applies_the_record_for_its_one_administrator() raises:
    var mac = new_mac("ssh_mac_applies")
    var setup = mac.setup()
    assert_equal(mac.apply(setup, access(1, "")), report("applied", "", 1))
    var want_files: List[String] = ["10-hostkeeper.conf", "principals.alice", "revoked", "user_ca.pub"]
    assert_equal(mac.files(), want_files)
    assert_equal(read_text(mac.paths.principals("alice")), "hk-host-web-04\n")
    _same(mac.launchctl.arg_lists(), [_print_call()], "launchctl")
    var kinds = List[String]()
    for line in mac.sshd_runs():
        var words = line.split(" ")
        kinds.append(String(words[1]) if len(words) > 1 else String())
    var want_kinds: List[String] = ["-T", "-Gn", "-t", "-T"]
    assert_equal(kinds, want_kinds)
    assert_equal(len(mac.dseditgroup.arg_lists()), 0)
    var want_log: List[String] = ["ssh generation 1: applied"]
    assert_equal(mac.notes.lines(), want_log)


# Proves a Mac whose Remote Login is not loaded gets it by `launchctl print`, `enable`, `bootstrap` and `print`, in that order, and
# the log says so. Catches an ensure step that skips `enable` (the service is not kept at the next boot) or that reaches for
# `systemsetup`.
def test_a_mac_that_lost_remote_login_gets_it_back() raises:
    var mac = new_mac("ssh_mac_lost")
    mac.launchctl_not_loaded()
    var setup = mac.setup()
    assert_equal(mac.apply(setup, access(1, "")).state, "applied")
    _same(
        mac.launchctl.arg_lists(),
        [
            _print_call(),
            ["enable", SERVICE],
            ["bootstrap", "system", "/System/Library/LaunchDaemons/ssh.plist"],
            _print_call(),
        ],
        "launchctl",
    )
    var said = False
    for line in mac.notes.lines():
        if line.startswith("ssh: Remote Login turned on"):
            said = True
    assert_true(said, "the log says Remote Login was turned on")


# Proves a Remote Login that cannot be loaded is `reload_failed` with the step `remote_login` in the detail, and nothing is
# written. Catches a failed `launchctl enable` reported as a generic `start`, or files written for a Mac whose sshd is not running.
def test_a_remote_login_that_cannot_be_loaded_is_reload_failed_and_writes_nothing() raises:
    var mac = new_mac("ssh_mac_no_remote_login")
    mac.launchctl_not_loaded(denied=True)
    var setup = mac.setup()
    assert_equal(mac.apply(setup, access(1, "")), report("reload_failed", "remote_login", 1))
    assert_equal(len(mac.files()), 0)


# Proves a daemon that starts over files already in place runs the ensure step again for the record it is given, loads Remote Login
# again when the Mac lost it, and writes no file: the files' inodes and modification times do not change. Catches a restart that
# trusts the files and never looks at Remote Login again, or one that rewrites the files.
def test_a_restarted_daemon_ensures_remote_login_again_without_writing_a_file() raises:
    var mac = new_mac("ssh_mac_restart")
    var first = mac.setup()
    assert_equal(mac.apply(first, access(1, "")).state, "applied")
    var paths = [mac.paths.drop_in(), mac.paths.ca_keys(), mac.paths.principals("alice")]
    var before = List[String]()
    for path in paths:
        before.append(mac.stamp(path))
    mac.launchctl_not_loaded()
    var second = mac.setup()
    assert_equal(mac.apply(second, access(1, "")).state, "applied")
    var after = List[String]()
    for path in paths:
        after.append(mac.stamp(path))
    assert_equal(after, before)
    assert_equal(len(mac.launchctl.arg_lists()), 4, "print, enable, bootstrap, print")


# Proves a revert removes the files and runs nothing of `launchctl`: Remote Login stays on as it was, and no `disable` or `bootout`
# is ever run. Catches a revert that turns Remote Login off and cuts a login that came by `authorized_keys`.
def test_a_revert_removes_the_files_and_leaves_remote_login_on() raises:
    var mac = new_mac("ssh_mac_revert")
    mac.launchctl_not_loaded()
    var setup = mac.setup()
    assert_equal(mac.apply(setup, access(1, "")).state, "applied")
    var calls = mac.launchctl.arg_lists()
    var revert = access(2, "")
    revert.enabled = False
    assert_equal(mac.apply(setup, revert), report("disabled", "", 2))
    assert_equal(len(mac.files()), 0)
    _same(mac.launchctl.arg_lists(), calls, "launchctl after the revert")
    for call in calls:
        assert_true(call[0] == "print" or call[0] == "enable" or call[0] == "bootstrap", call[0])


# Proves a Mac whose `sshd_config` has no `Include` of the drop-in directory, or none that can be read, is `no_include` before any
# tool is run or file written, and `sshd_config` is not edited. Catches a setup that writes a drop-in nothing reads and reports it
# applied, or one that edits a file Apple owns.
def test_a_mac_without_the_include_stays_untrusted_and_nothing_is_run() raises:
    var mac = new_mac("ssh_mac_no_include")
    write_private(mac.config, Span(_b("UsePAM yes\n")))
    var setup = mac.setup()
    assert_equal(mac.apply(setup, access(1, "")), report("no_include", "Include", 1))
    assert_equal(read_text(mac.config), "UsePAM yes\n")
    _ = unlink_if_there(mac.config)
    assert_equal(mac.apply(setup, access(2, "")), report("no_include", "sshd_config", 2))
    assert_equal(len(mac.files()), 0)
    assert_true(len(mac.launchctl.arg_lists()) == 0 and len(mac.dscl.arg_lists()) == 0, "no launchctl or dscl run")
    assert_equal(len(mac.sshd_runs()), 0)


# Proves a Mac whose record names no login user (the administrator is resolved by the host) has a drifted file put right at the next
# heartbeat of the same generation, and a Mac whose files are as they should be is left alone. Catches a drift check that plans from
# the record's empty login user, finds nothing wrong and leaves certificate login broken while the report says `applied`.
def test_a_mac_with_no_named_login_user_has_a_drifted_file_put_right() raises:
    var mac = new_mac("ssh_mac_drift")
    var setup = mac.setup()
    assert_equal(mac.apply(setup, access(1, "")), report("applied", "", 1))
    var principals = mac.paths.principals("alice")
    _ = unlink_if_there(principals)
    assert_equal(mac.apply(setup, access(1, "")), report("applied", "", 1))
    assert_equal(read_text(principals), "hk-host-web-04\n")
    var runs = len(mac.sshd_runs())
    assert_equal(mac.apply(setup, access(1, "")), report("applied", "", 1))
    assert_equal(len(mac.sshd_runs()), runs, "nothing drifted")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
