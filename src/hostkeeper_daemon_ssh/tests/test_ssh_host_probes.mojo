# =============================================================================
# test_ssh_host_probes.mojo -- the real host's questions to sshd and `id`, the banner read from a listener on the loopback, sshd's
# privilege separation directory, the places of a Linux host, and what a Linux host does not do.
# =============================================================================
#
# The port of the second part of crates/hostkeeper-daemon/src/ssh_host_tests.rs: `sshd -t`, `sshd -T` and `id -Gn` over a scripted
# process port (`ArgvRunner`, testing_runner.mojo) and scratch directories, and the banner over a real socket.
#
# The banner is read from a listener on 127.0.0.1 with port 0 (the kernel picks the port), served by a second thread of komira's
# `fork_join` as test_tcp_connect.mojo of hostkeeper_observe does it: the thread polls for the connection and writes the bytes the
# test gives it, looking again after `yield_now` and never sleeping. The banner wait (five seconds) is a bound only: no test
# asserts a time, and no test passes by one.
#
# Ported: the_candidate_is_checked_with_sshd_t, the_effective_configuration_and_groups_are_read_from_sshd_and_id,
# the_banner_check_reads_ssh_from_the_listening_address, the_linux_tools_are_the_distros_places,
# sshds_privilege_separation_directory_is_made_before_sshd_runs,
# a_linux_host_prepares_nothing_and_has_no_step_for_a_launchd_unit.
# Not ported: nothing of this part. The Rust test of the privilege separation directory sets the directory's mode with
# `set_permissions` and reads it with `metadata`; the Mojo test does so with `chmod` and `lstat` of hostkeeper_steps.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_io import try_io_write
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from atomic_alias import AtomicI32
from fork_join import ForkJoinBody, fork_join
from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_observe.ports import CommandOutput
from hostkeeper_steps._sys import chmod, join, lstat, yield_now
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_ssh.ssh_effective import Listen
from hostkeeper_daemon_ssh.ssh_host import SshdUnit, SystemHost, Tools
from hostkeeper_daemon_ssh.testing_runner import ArgvRunner, ok, out

comptime Host = SystemHost[ArgvRunner]
"""The real host over the scripted port."""

comptime SPEC = "user=root,host=localhost,addr=127.0.0.1"
"""What `sshd -T -C` is asked for a login of root from the loopback."""


def _tools(etc: String) -> Tools:
    """The tools of the Rust tests: programs under `/x`, and `etc`, the work directory and the privilege separation directory
    below the directory `etc`."""
    var tools = Tools.linux()
    tools.systemctl = "/x/systemctl"
    tools.sshd = "/x/sshd"
    tools.ssh_keygen = "/x/ssh-keygen"
    tools.id = "/x/id"
    tools.etc = etc.copy()
    tools.work = join(etc, "krl-work")
    tools.privsep = join(etc, "run-sshd")
    return tools^


def _host(runner: ArgvRunner, etc: String) -> Host:
    """The real host over `runner`."""
    return Host(runner.copy(), _tools(etc))


def _exit(code: Int) -> CommandOutput:
    """A run that exited with `code` and printed nothing."""
    return out(Optional[Int32](Int32(code)), "")


def _same_lines(got: List[String], want: List[String]) raises:
    """Both lists hold the same lines."""
    assert_equal(len(got), len(want), "the number of runs")
    for i in range(len(want)):
        assert_equal(got[i], want[i], "run " + String(i))


def _checked(host: Host, candidate: String) raises:
    """Checks the candidate; the test fails when the check is refused."""
    try:
        host.check_config(candidate)
    except e:
        raise Error("check_config failed: " + e)


def _check_error(host: Host, candidate: String) raises -> String:
    """What the check of the candidate says failed; the test fails when it passes."""
    try:
        host.check_config(candidate)
    except e:
        return e
    raise Error("check_config passed")


def _first(host: Host, user: String, keyword: String) raises -> String:
    """The first value of `keyword` in the effective configuration for `user`; the test fails when it cannot be read or is not
    there."""
    var first = Optional[String]()
    try:
        first = host.effective(user).first(keyword)
    except e:
        raise Error("effective failed: " + String(e))
    if not first:
        raise Error("no value of " + keyword)
    return first.value()


def _effective_failed(host: Host, user: String) raises -> Bool:
    """Whether the effective configuration for `user` cannot be read."""
    try:
        _ = host.effective(user)
    except:
        return True
    return False


# Proves `sshd -t -f` is run over the candidate and a failing exit is an error that says how sshd ended. Catches a check that runs
# another command, checks another file, or passes a configuration sshd refused.
def test_the_candidate_is_checked_with_sshd_t() raises:
    var dir = scratch(test_tmpdir(), "ssh_host_check_config")
    var runner = ArgvRunner()
    _checked(_host(runner, dir), "/etc/ssh/hostkeeper/candidate.conf")
    _same_lines(runner.lines(), ["sshd -t -f /etc/ssh/hostkeeper/candidate.conf"])

    var bad = ArgvRunner()
    bad.otherwise(_exit(255))
    assert_equal(_check_error(_host(bad, dir), "/c"), "sshd ended with exit 255")


# Proves the effective configuration is asked for a login of the user from the loopback and is parsed, and an sshd that fails
# gives no configuration; groups are the words of `id -Gn`, and none when it fails. Catches a question asked of another user or
# address, groups read from another command, and a failed `id` taken for groups.
def test_the_effective_configuration_and_groups_are_read_from_sshd_and_id() raises:
    var runner = ArgvRunner()
    runner.on(["/x/sshd", "-T", "-C", SPEC], ok("port 22\npubkeyauthentication yes\n"))
    runner.on(["/x/id", "-Gn", "root"], ok("root wheel ops\n"))
    var dir = scratch(test_tmpdir(), "ssh_host_effective")
    var host = _host(runner, dir)
    assert_equal(_first(host, "root", "pubkeyauthentication"), "yes")
    var groups = host.groups("root")
    assert_equal(len(groups), 3)
    assert_equal(groups[0], "root")
    assert_equal(groups[1], "wheel")
    assert_equal(groups[2], "ops")
    _same_lines(runner.lines(), ["sshd -T -C " + SPEC, "id -Gn root"])

    var failing = ArgvRunner()
    failing.otherwise(_exit(1))
    var broken = _host(failing, dir)
    assert_true(_effective_failed(broken, "root"))
    assert_equal(len(broken.groups("root")), 0)


struct _Cells(Movable):
    """What the two threads of a banner check tell each other and the test."""

    var done: AtomicI32
    """Set to 1 by the client when it has its answer: the peer stops waiting."""
    var lock: SpinMutex
    """Held while a thread writes one of the fields below."""
    var failed: Bool
    """Whether the banner check failed."""
    var error: String
    """The text the banner check failed with, empty when it passed."""
    var peer_error: String
    """The text of the peer's own failure, empty when it had none."""

    def __init__(out self):
        self.done = AtomicI32(Int32(0))
        self.lock = SpinMutex()
        self.failed = False
        self.error = String()
        self.peer_error = String()


def _serve(listener: TcpListener, cells: ArcPointer[_Cells], bytes: List[UInt8]) raises:
    """Takes one connection, writes `bytes` (none for an empty list), and closes it. Gives up when the client is done before a
    connection came."""
    var fd = Int32(-1)
    while True:
        var taken = listener.try_accept()
        if taken.is_ready():
            fd = Int32(Int(taken.value()))
            break
        if taken.is_error():
            raise Error("accept failed, error " + String(Int(taken.value())))
        if cells[].done.load() != Int32(0):
            return
        yield_now()
    var stream = TcpStream(fd)
    var sent = 0
    var data = Span(bytes)
    while sent < len(bytes):
        var put = try_io_write(stream.fd(), data[sent:])
        if put.is_error():
            raise Error("write failed, error " + String(Int(put.value())))
        if put.is_ready():
            sent += Int(put.value())
        else:
            yield_now()
    _ = stream^


struct _Exchange(ForkJoinBody):
    """Two threads: 0 is the client, which checks the banner of the port with the real host; 1 is the peer that serves it."""

    var listener: TcpListener
    var cells: ArcPointer[_Cells]
    var host: Host
    var port: UInt16
    var bytes: List[UInt8]

    def __init__(
        out self, var listener: TcpListener, cells: ArcPointer[_Cells], host: Host, port: UInt16, bytes: List[UInt8]
    ):
        self.listener = listener^
        self.cells = cells.copy()
        self.host = host.copy()
        self.port = port
        self.bytes = bytes.copy()

    def run(self, tid: Int) raises:
        if tid == 0:
            try:
                self.host.banner(Listen("127.0.0.1", self.port))
            except e:
                self.cells[].lock.lock()
                self.cells[].failed = True
                self.cells[].error = e.copy()
                self.cells[].lock.unlock()
            self.cells[].done.store(Int32(1))
        else:
            try:
                _serve(self.listener, self.cells, self.bytes)
            except e:
                self.cells[].lock.lock()
                self.cells[].peer_error = String(e)
                self.cells[].lock.unlock()


def _b(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _banner_of(host: Host, text: String) raises -> ArcPointer[_Cells]:
    """The banner check of the host against a peer on 127.0.0.1 that sends `text` and closes; what came of it is in the cells
    returned."""
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(8))
    var port = listener.local_port()
    var cells = ArcPointer[_Cells](_Cells())
    var body = _Exchange(listener^, cells, host, port, _b(text))
    fork_join(body, 2)
    assert_equal(cells[].peer_error, "")
    return cells^


def _banner_error(host: Host, address: Listen) raises -> String:
    """What the banner check of `address` says failed; the test fails when it passes."""
    try:
        host.banner(address)
    except e:
        return e
    raise Error("the banner check passed")


# Proves the banner check passes on an SSH banner and fails on another banner, an end of stream, a refused connection and an
# address that is not an IP address, each with its own text. Catches a check that passes any answer, one that takes a silent peer
# for an SSH one, and one that dials a host name.
def test_the_banner_check_reads_ssh_from_the_listening_address() raises:
    var runner = ArgvRunner()
    var host = _host(runner, "/nowhere")

    var good = _banner_of(host, "SSH-2.0-OpenSSH_9.6\r\n")
    assert_false(good[].failed, good[].error)

    var other = _banner_of(host, "HTTP/1.1 400\r\n")
    assert_true(other[].failed)
    assert_equal(other[].error, "the banner is not SSH")

    var silent = _banner_of(host, "")
    assert_true(silent[].failed)
    assert_true(silent[].error.startswith("no banner"), silent[].error)

    # A port the kernel gave a listener that is then closed, as the Rust test takes it: nothing listens there unless another
    # process is handed that same port between the close and the dial, which the kernel's ephemeral allocation makes remote.
    var closed = TcpListener.bind_loopback(UInt16(0), Int32(1))
    var port = closed.local_port()
    _ = closed^
    var refused = _banner_error(host, Listen("127.0.0.1", port))
    assert_true(refused.startswith("no connection"), refused)
    var named = _banner_error(host, Listen("localhost", UInt16(22)))
    assert_equal(named, "the listen address is not an IP address")


# Proves the real host's places are those of a Linux host, and a Mac's names no privilege separation directory. Catches a Linux
# host that reads another `/etc` or runs another sshd.
def test_the_linux_tools_are_the_distros_places() raises:
    var tools = Tools.linux()
    assert_equal(tools.sshd, "/usr/sbin/sshd")
    assert_equal(tools.systemctl, "/usr/bin/systemctl")
    assert_equal(tools.etc, "/etc")
    assert_true(tools.work.startswith("/etc/ssh/hostkeeper"))
    assert_equal(tools.privsep, "/run/sshd")
    assert_equal(Tools.macos().privsep, "")


def _mode(path: String) raises -> Int:
    """The permission bits of what is at `path`; the test fails when nothing is there."""
    var found = lstat(path)
    if not found:
        raise Error("nothing at " + path)
    return Int(found.value().mode) & 0o7777


# Proves sshd's privilege separation directory is made, mode 0755, before `sshd -t` and before `sshd -T` when it is missing, is
# left as it is when it is there, that a host naming none makes nothing, and that a directory that cannot be made is an error and
# sshd is not run. Catches: a host whose sshd was never started (no `/run/sshd`, which only sshd's own unit makes) reported
# `config_invalid` forever, because `sshd -t` and `sshd -T` refuse to run without it.
def test_sshds_privilege_separation_directory_is_made_before_sshd_runs() raises:
    var dir = scratch(test_tmpdir(), "ssh_host_privsep")
    var runner = ArgvRunner()
    var at = join(dir, "run-sshd")
    _checked(_host(runner, dir), "/c")
    assert_equal(_mode(at), 0o755)
    chmod(at, 0o711)
    _ = _host(runner, dir).effective("root")
    assert_equal(_mode(at), 0o711)
    assert_equal(len(runner.lines()), 2)

    var none = ArgvRunner()
    var tools = Tools.macos()
    tools.sshd = "/x/sshd"
    var mac = Host(none.copy(), tools^)
    assert_false(_effective_failed(mac, "root"))
    _same_lines(none.lines(), ["sshd -T -C " + SPEC])

    var unrun = ArgvRunner()
    var nowhere = _host(unrun, "/nowhere")
    assert_true(_check_error(nowhere, "/c").startswith("sshd's privilege separation directory: "))
    assert_true(_effective_failed(nowhere, "root"))
    assert_equal(len(unrun.lines()), 0)


def _prepared(host: Host, requested: String, passwords_off: Bool) raises -> String:
    """The account the host prepares for `requested`; the test fails when it refuses."""
    try:
        return host.prepare(requested, passwords_off)
    except e:
        raise Error("prepare refused: " + String(e))


# Proves a Linux host holds nothing before the files are written and answers the record's login user as it is (an empty one
# stays empty for the setup to refuse), and that a Mac's launchd unit is neither started nor reloaded by the Linux steps: no
# program runs. Catches: a Linux host that picks its own login user, or runs `systemctl` for a launchd unit.
def test_a_linux_host_prepares_nothing_and_has_no_step_for_a_launchd_unit() raises:
    var runner = ArgvRunner()
    var host = _host(runner, "/nowhere")
    assert_equal(_prepared(host, "deploy", True), "deploy")
    assert_equal(_prepared(host, "", False), "")
    try:
        host.start(SshdUnit.launchd())
        host.reload(SshdUnit.launchd())
    except e:
        raise Error("a launchd unit was refused: " + e)
    assert_equal(len(runner.lines()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
