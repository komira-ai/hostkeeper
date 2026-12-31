# =============================================================================
# test_ssh_host_mac_prepare.mojo -- what a Mac's host checks before any write: the login user, the administrator, the ssh access
# group and `password_auth = off`.
# =============================================================================
#
# The port of the middle of crates/hostkeeper-daemon/src/ssh_host_mac_tests.rs: `MacHost.prepare` over scripted `dscl` answers, and
# the records that end as `blocked_by_access_group`, `unsupported` and `no_login_user` through `SshSetup`. The harness (`Mac`) is the
# one of test_ssh_host_mac_apply.mojo, repeated here because a test file stands alone.
#
# Ported: a_named_login_user_is_checked_against_the_directory, an_empty_login_user_is_the_single_administrator_or_no_login_user,
# the_access_group_admits_its_members_and_blocks_the_rest_without_editing_it,
# an_admin_group_that_cannot_be_read_does_not_admit_through_nesting, a_login_user_the_access_group_blocks_changes_nothing,
# turning_passwords_off_is_unsupported_on_a_mac.
# Not ported: nothing of this part.
#
# Differences from the Rust harness: the Rust fake's `always` replaces an answer, `ArgsToolRunner.on` queues one, so `Mac` keeps the
# script of `dscl` as a list and makes the runner again when an answer is replaced (the call history of `dscl` then starts again; no
# test of this file reads it across a replacement). `sshd -T` answers by argv, as in test_ssh_host_mac_apply.mojo.
# =============================================================================

from async_rt.reactor.socket_io import try_io_write
from async_rt.runtime.named_thread import ThreadBody
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from atomic_alias import AtomicI32
from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false
from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.testing_signal import Slot
from hostkeeper_daemon.testing_threads import start_detached
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput
from hostkeeper_daemon_ssh.link_seam import PushedSsh, SshReport
from hostkeeper_daemon_ssh.login_account import USERS
from hostkeeper_daemon_ssh.mac_tools import TOOL_DEADLINE_SECS
from hostkeeper_daemon_ssh.ssh_files import Refused, SshPaths, SshState
from hostkeeper_daemon_ssh.ssh_host import Tools
from hostkeeper_daemon_ssh.ssh_host_mac import ADMIN_GROUP_GUID, MacHost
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


# Proves the login user a Mac takes: a named account the directory knows is taken without looking for administrators; a name that is
# not a plain account name is refused unread; an unknown account is `no_login_user`; a `dscl` that cannot run is `unsupported`.
# Catches a named user written into a file name unchecked, or one that does not exist.
def test_a_named_login_user_is_checked_against_the_directory() raises:
    var mac = new_mac("ssh_mac_named")
    mac.dscl_ok([".", "-read", USERS + "/bob", "UniqueID"], "UniqueID: 502\n")
    assert_equal(prepared(mac, "bob"), "bob")
    var want_list: List[String] = [".", "-list", USERS, "UniqueID"]
    var listed = False
    for call in mac.dscl.arg_lists():
        if call == want_list:
            listed = True
    assert_false(listed, "a named user is taken without looking for administrators")
    var reads = len(mac.dscl.arg_lists())
    expect_refused(mac, "../x", SshState.CONFIG_INVALID, "login_user")
    assert_equal(len(mac.dscl.arg_lists()), reads, "a name that is not plain is refused unread")
    # An answer the fake does not have is a tool that cannot run.
    expect_refused(mac, "carol", SshState.UNSUPPORTED, "dscl")
    mac.dscl_exit([".", "-read", USERS + "/carol", "UniqueID"], 56, "eDSRecordNotFound")
    expect_refused(mac, "carol", SshState.NO_LOGIN_USER, "not_an_account")


# Proves an empty login user is the single local administrator, and that none, several, or a directory that cannot be read are each a
# refusal that writes nothing. Catches a Mac with two administrators that trusts certificates for an arbitrary one.
def test_an_empty_login_user_is_the_single_administrator_or_no_login_user() raises:
    var mac = new_mac("ssh_mac_admin")
    assert_equal(prepared(mac, ""), "alice")
    mac.dscl_ok([".", "-read", "/Groups/admin", "GroupMembership"], "GroupMembership: root\n")
    expect_refused(mac, "", SshState.NO_LOGIN_USER, "administrator")
    mac.dscl_ok([".", "-list", USERS, "UniqueID"], "alice 501\nbob 502\n")
    mac.dscl_ok([".", "-read", "/Groups/admin", "GroupMembership"], "GroupMembership: root alice bob\n")
    mac.dscl_ok(
        [".", "-read", USERS + "/bob", "NFSHomeDirectory", "PrimaryGroupID", "IsHidden"],
        "NFSHomeDirectory: " + USERS + "/bob\nPrimaryGroupID: 20\n",
    )
    expect_refused(mac, "", SshState.NO_LOGIN_USER, "administrator")
    mac.dscl_none([".", "-list", USERS, "UniqueID"])
    expect_refused(mac, "", SshState.UNSUPPORTED, "dscl")
    var setup = mac.setup()
    assert_equal(mac.apply(setup, access(1, "")), report("unsupported", "dscl", 1))
    assert_equal(len(mac.files()), 0)


# Proves the access group admits a member, an administrator when it nests `admin` (whatever the case of the group id), and everyone
# when it does not exist; it blocks anyone else; and a read that fails for another reason, or cannot run, is `unsupported`. No group
# is edited and no `launchctl` runs. Catches a login user that `com.apple.access_ssh` refuses at login but the setup calls applied.
def test_the_access_group_admits_its_members_and_blocks_the_rest_without_editing_it() raises:
    var mac = new_mac("ssh_mac_group")
    mac.group("GroupMembership: bob alice\n")
    assert_equal(prepared(mac, ""), "alice")
    mac.group("GroupMembership: bob\n")
    expect_refused(mac, "", SshState.BLOCKED_BY_ACCESS_GROUP, "access_ssh_group")
    mac.group("No such key: GroupMembership\n")
    expect_refused(mac, "", SshState.BLOCKED_BY_ACCESS_GROUP, "access_ssh_group")
    mac.group("NestedGroups: " + String(ADMIN_GROUP_GUID).lower() + "\n")
    assert_equal(prepared(mac, ""), "alice")
    mac.group("NestedGroups: AAAAAAAA-2222-3333-4444-555555555555\n")
    expect_refused(mac, "", SshState.BLOCKED_BY_ACCESS_GROUP, "access_ssh_group")
    mac.dscl_ok([".", "-read", USERS + "/bob", "UniqueID"], "UniqueID: 502\n")
    mac.group("NestedGroups: " + ADMIN_GROUP_GUID + "\n")
    # bob is not in admin.
    expect_refused(mac, "bob", SshState.BLOCKED_BY_ACCESS_GROUP, "access_ssh_group")
    mac.dscl_exit(_access_read(), 1, "dscl: Permission denied")
    expect_refused(mac, "", SshState.UNSUPPORTED, "dscl")
    mac.dscl_none(_access_read())
    expect_refused(mac, "", SshState.UNSUPPORTED, "dscl")
    assert_equal(len(mac.dseditgroup.arg_lists()), 0)
    assert_equal(len(mac.launchctl.arg_lists()), 0)


# Proves a nested `admin` group that cannot be read is `unsupported`, not an admission. Catches an admission by nesting on the
# strength of a group nobody could read.
def test_an_admin_group_that_cannot_be_read_does_not_admit_through_nesting() raises:
    var mac = new_mac("ssh_mac_group_admin_unread")
    mac.dscl_ok([".", "-read", USERS + "/bob", "UniqueID"], "UniqueID: 502\n")
    mac.group("NestedGroups: " + ADMIN_GROUP_GUID + "\n")
    mac.dscl_none([".", "-read", "/Groups/admin", "GroupMembership"])
    expect_refused(mac, "bob", SshState.UNSUPPORTED, "dscl")


# Proves a login user the access group does not admit ends the record as `blocked_by_access_group`: no file and no `launchctl` is
# touched and the group is not edited (the design's section 3: the daemon never edits a group). Catches a setup that adds the user to
# the group, or writes files for a user who cannot log in.
def test_a_login_user_the_access_group_blocks_changes_nothing() raises:
    var mac = new_mac("ssh_mac_blocked")
    mac.group("GroupMembership: bob\n")
    var setup = mac.setup()
    assert_equal(
        mac.apply(setup, access(1, "")), report("blocked_by_access_group", "access_ssh_group", 1)
    )
    assert_equal(len(mac.files()), 0)
    assert_equal(len(mac.launchctl.arg_lists()), 0)
    assert_equal(len(mac.dseditgroup.arg_lists()), 0)


# Proves `password_auth = off` is `unsupported` on a Mac, which has no shadow file to prove every account has another way in, and
# nothing is written or loaded. Catches a Mac that turns passwords off without knowing which accounts would be locked out.
def test_turning_passwords_off_is_unsupported_on_a_mac() raises:
    var mac = new_mac("ssh_mac_passwords")
    var setup = mac.setup()
    var record = access(1, "")
    record.password_auth = "off"
    assert_equal(mac.apply(setup, record), report("unsupported", "password_auth", 1))
    assert_equal(len(mac.files()), 0)
    assert_equal(len(mac.launchctl.arg_lists()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
