# =============================================================================
# test_ssh_host_mac_host.mojo -- the Include check, the accounts with keys, a Mac's unit and the steps it shares with the Linux host.
# =============================================================================
#
# The port of the rest of crates/hostkeeper-daemon/src/ssh_host_mac_tests.rs: `includes_drop_in_dir` on its own, `MacHost.accounts`
# from the directory service, `MacHost.unit` and `reload`, and `effective`, `groups`, `check_config`, `host_key_fingerprints`,
# `revocations` and `banner` which a Mac hands to the Linux host. The harness (`Mac`) is the one of
# test_ssh_host_mac_apply.mojo, repeated here because a test file stands alone.
#
# Ported: an_include_of_the_drop_in_directory_is_found_in_each_spelling,
# an_include_that_does_not_read_the_drop_in_directory_for_every_connection_is_refused,
# the_accounts_with_keys_come_from_the_directory_service, a_macs_unit_is_remote_login_with_nothing_to_reload,
# a_mac_reads_sshd_and_the_groups_as_the_linux_host_does.
# Not ported: nothing of this part. (The Rust builds `MacHost::system` over the scripted runner and asserts its private `sshd_config`
# field; `mac_host_system` of the contract takes no runner, so the Mojo test builds it over the real one, asks only for its unit
# (which runs nothing) and reads the field `sshd_config`, which the port is assumed to keep public.)
#
# Differences from the Rust harness: see test_ssh_host_mac_apply.mojo.
# =============================================================================

from async_rt.reactor.socket_io import try_io_write
from async_rt.runtime.named_thread import ThreadBody
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from atomic_alias import AtomicI32
from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.testing_signal import Slot
from hostkeeper_daemon.testing_threads import start_detached
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput
from hostkeeper_daemon_ssh.link_seam import PushedSsh, SshReport
from hostkeeper_daemon_ssh.login_account import USERS
from hostkeeper_daemon_ssh.mac_tools import TOOL_DEADLINE_SECS
from hostkeeper_daemon_ssh.ssh_effective import Listen
from hostkeeper_daemon_ssh.ssh_files import Refused, SshPaths, SshState
from hostkeeper_daemon_ssh.ssh_host import SshAccount, SshdUnit, Tools
from hostkeeper_daemon_ssh.ssh_host_mac import SSHD_CONFIG, MacHost, includes_drop_in_dir, mac_host_system
from hostkeeper_daemon_ssh.ssh_setup import SshSetup
from hostkeeper_daemon_ssh.testing_runner import ArgvRunner, ok
from hostkeeper_daemon_ssh.testing_tools import ArgsToolRunner
from hostkeeper_steps._sys import geteuid, join, list_names, lstat, mkdir_p, write_private, yield_now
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


# Proves an `Include` is found in each spelling, a blank line before it being skipped. Catches an Include check that refuses the
# relative or `*.conf` spellings of a stock file.
def test_an_include_of_the_drop_in_directory_is_found_in_each_spelling() raises:
    var lines: List[String] = [
        "Include /etc/ssh/sshd_config.d/*",
        "Include /etc/ssh/sshd_config.d/*.conf",
        "include sshd_config.d/*",
        "INCLUDE other.conf sshd_config.d/*.conf",
        "   Include\t/etc/ssh/sshd_config.d/*",
    ]
    for line in lines:
        assert_true(includes_drop_in_dir("Port 22\n\n" + line + "\n"), line)


# Proves an `Include` that does not read the drop-in directory for every connection is refused: a comment, another directory, one
# file, or one inside a `Match` block. Catches an Include check that takes a commented line or a `Match`-scoped one for the real
# thing.
def test_an_include_that_does_not_read_the_drop_in_directory_for_every_connection_is_refused() raises:
    var texts: List[String] = [
        "",
        "Port 22\n",
        "#Include /etc/ssh/sshd_config.d/*\n",
        "# Include /etc/ssh/sshd_config.d/*\n",
        "Include /etc/ssh/other.d/*\n",
        "Include /etc/ssh/sshd_config.d/10-one.conf\n",
        "Match User bob\nInclude /etc/ssh/sshd_config.d/*\n",
    ]
    for text in texts:
        assert_false(includes_drop_in_dir(text), text)


# Proves the accounts of a Mac that matter are those whose home has a non-empty `authorized_keys`, read from the directory service,
# with no password path; a line with no home is skipped, and a listing that cannot be read gives none. Catches an account with keys
# that the rule-3 settings check never sees on a Mac.
def test_the_accounts_with_keys_come_from_the_directory_service() raises:
    var mac = new_mac("ssh_mac_accounts")
    var found = mac.host().accounts()
    assert_equal(len(found), 1)
    assert_true(found[0] == SshAccount("alice", True, False), "alice has keys and no password path")
    mac.dscl_ok([".", "-list", USERS, "NFSHomeDirectory"], "orphan\n")
    assert_equal(len(mac.host().accounts()), 0)
    mac.dscl_none([".", "-list", USERS, "NFSHomeDirectory"])
    assert_equal(len(mac.host().accounts()), 0)


# Proves a Mac's unit is Remote Login under launchd, which has no reload, that the Mac's tools are the Linux ones but for
# `systemctl`, and that the real host is built over them. Catches a Mac unit that is reloaded with a `systemctl` that does not exist.
def test_a_macs_unit_is_remote_login_with_nothing_to_reload() raises:
    var mac = new_mac("ssh_mac_unit")
    var host = mac.host()
    assert_true(host.unit() == SshdUnit.launchd(), "the unit is Remote Login")
    host.reload(SshdUnit.launchd())
    assert_equal(len(mac.launchctl.arg_lists()), 0)
    assert_equal(Tools.macos().systemctl, "")
    assert_equal(Tools.macos().sshd, Tools.linux().sshd)
    var real = mac_host_system(AlertSink.into(mac.notes))
    assert_true(real.unit() == SshdUnit.launchd(), "the real host's unit is Remote Login")
    assert_equal(real.sshd_config, String(SSHD_CONFIG))


# Proves the Mac host passes `sshd -T`, `id`, `sshd -t`, the host keys, the revocation list and the banner to the steps it shares
# with the Linux host. Catches a Mac adapter that answers these steps itself and drifts from the Linux ones.
def test_a_mac_reads_sshd_and_the_groups_as_the_linux_host_does() raises:
    var mac = new_mac("ssh_mac_shared")
    var host = mac.host()
    var at = Listen("127.0.0.1", mac.port)
    assert_true(host.effective("alice").listening() == at, "the listen address of sshd -T")
    var want_groups: List[String] = ["alice", "admin", "staff"]
    assert_equal(host.groups("alice"), want_groups)
    host.check_config("/x/candidate")
    assert_equal(len(host.host_key_fingerprints()), 0)
    assert_equal(len(host.revocations([ED], List[UInt64]())), 0)
    host.banner(at)
    # The Mac stops its banner thread when it is destroyed, which Mojo does after its last use: use it last here.
    assert_equal(mac.port, at.port)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
