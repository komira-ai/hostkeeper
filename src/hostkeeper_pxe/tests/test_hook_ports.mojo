# =============================================================================
# test_hook_ports.mojo -- the host's ports: the real `systemctl` program, the verifier a job makes, and the real fetch over a
# loopback listener that closes each connection so nothing leaves the machine.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/hook/tests/ports.rs, with the same names, cases and expected values:
# the_host_systemctl_runs_a_program_with_an_empty_environment, the_verifier_runs_the_gh_and_trusted_root_the_job_names and
# the_host_ports_ask_the_release_and_a_refusal_keeps_nothing.
#
# Where this differs from the Rust: `/bin/sh` runs the programs of the first test as there; the listener is a komira
# `TcpListener` served on an io lane (the loop of hostkeeper_package's test_net_transport.mojo) where the Rust spawns a thread;
# the recording `gh` is a handle whose copies share the runs (`_Recording`, an `ArcPointer`); the Rust `SPAWN` mutex has no
# counterpart (the tests of one file run one after another).
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_MOCK
from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.io_lane import IoWork, submit_blocking
from async_rt.runtime.runtime import PLACEMENT_FIXED, PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream

from hostkeeper_hook import Class, Outcome, Step
from hostkeeper_package.fakes import signers, stamp_at
from hostkeeper_package._sys import IoError as PackageIoError
from hostkeeper_package.gh import Ran, Runner, Spawn
from hostkeeper_package.ports import Attest, CommitId, SourceRef, Verifier
from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_steps._sys import IoError, read_text
from hostkeeper_steps.fakes import FakeClock

from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.testing_bundle import COMMIT, TrustAll
from hostkeeper_pxe.testing_release import request
from hostkeeper_pxe.hook_flags import GH, TRUSTED_ROOT
from hostkeeper_pxe.hook_host import FetchJob
from hostkeeper_pxe.hook_kit import FakeSystemctl, Setup, none, some, step
from hostkeeper_pxe.hook_prepare import HostFetch, verifier_of
from hostkeeper_pxe.hook_systemctl import HostSystemctl

# The listener's wait for a client spins on a non-blocking accept; this bounds it, so a client that never comes ends the job
# with an error instead of a hang.
comptime _SPIN_CAP = 1 << 26


def _noop_sink_factory() -> NoopSink:
    return NoopSink(_placeholder=UInt8(0))


def _lane() raises -> PerCoreAsyncRuntime[NoopSink]:
    var rt = PerCoreAsyncRuntime[NoopSink](placement=PLACEMENT_FIXED)
    rt.attach_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.attach_io_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.start()
    return rt^


def _accept(listener: TcpListener) raises -> Int32:
    for _ in range(_SPIN_CAP):
        var r = listener.try_accept()
        if r.is_ready():
            return Int32(r.value())
        if r.is_error():
            raise Error("test server: accept failed, errno " + String(r.value()))
    raise Error("test server: no client connected")


struct _Closer(IoWork):
    """Accepts `wanted` connections and closes each at once."""

    var listener: TcpListener
    var wanted: Int
    var served: Int

    def __init__(out self, var listener: TcpListener, wanted: Int):
        self.listener = listener^
        self.wanted = wanted
        self.served = 0

    def run(mut self) raises:
        for _ in range(self.wanted):
            var socket = TcpStream(_accept(self.listener))
            self.served += 1
            _ = socket^


def _run(program: String, *args: String) raises IoError -> Int:
    var words = List[String]()
    for arg in args:
        words.append(arg.copy())
    return HostSystemctl.at(program).run(words)


def test_the_host_systemctl_runs_a_program_with_an_empty_environment() raises:
    """Proves the program is run with the arguments given, its exit code is returned, a program that ends by a signal is `-1`,
    one that is not there is an error of the kind not found, and the environment holds none of the caller's variables. Catches
    a `systemctl` run with the caller's environment, or whose exit code is lost."""
    assert_equal(_run("/bin/sh", "-c", "exit 0"), 0)
    assert_equal(_run("/bin/sh", "-c", "exit 3"), 3)
    assert_equal(_run("/bin/sh", "-c", "kill -9 $$"), -1)
    assert_equal(_run("/bin/sh", "-c", 'test -z "$HOME$USER$LOGNAME$TMPDIR"'), 0)
    assert_equal(
        _run("/bin/sh", "-c", 'test "$1" = restart && test "$2" = pxe.service', "x", "restart", "pxe.service"), 0
    )
    var missing = False
    try:
        _ = _run("/nonexistent/systemctl")
    except e:
        missing = e.kind == IoError.NOT_FOUND
    assert_true(missing)


def expect_refs() -> List[String]:
    """The refs the tests' signer trusts."""
    var out = List[String]()
    out.append("refs/heads/main")
    return out^


struct _Runs(Movable):
    var spawns: List[Spawn]

    def __init__(out self):
        self.spawns = List[Spawn]()


struct _Recording(Runner, Copyable, Movable):
    """A `gh` that records its runs and answers yes."""

    var runs: ArcPointer[_Runs]

    def __init__(out self):
        self.runs = ArcPointer[_Runs](_Runs())

    def run(self, spawn: Spawn) raises PackageIoError -> Ran:
        self.runs[].spawns.append(spawn.copy())
        return Ran(Optional[Int](0), False, List[UInt8](), List[UInt8]())


def test_the_verifier_runs_the_gh_and_trusted_root_the_job_names() raises:
    """Proves the verifier a job makes runs the `gh` of the job, passes its trusted root as `--custom-trusted-root`, and runs
    in `gh`'s home under the new directory. Catches a `gh` or trusted root of `[prepare]` that is parsed and then ignored, so
    the attestations would be checked by another `gh` or against another root than the operator named."""
    var gh = List[String]()
    var root = List[String]()
    gh.append("/opt/pinned/gh")
    root.append("/opt/pinned/root.json")
    gh.append(String(GH))
    root.append(String(TRUSTED_ROOT))
    for i in range(2):
        var job = FetchJob(request("/srv/boot/1.2.3", List[BootPlatform]()), List[List[UInt8]](), gh[i], root[i])
        var recording = _Recording()
        var verifier = verifier_of(job, recording.copy(), TrustAll())
        var sha = Sha256Hex.parse(String("a") * 64).value().copy()
        var commit = CommitId.new(String(COMMIT)).value().copy()
        var source_ref = SourceRef.new("refs/heads/main").value().copy()
        var attest = Attest(
            "/srv/boot/1.2.3/netboot.json",
            "/srv/boot/1.2.3/.verify/netboot.json.sigstore.json",
            sha^,
            commit^,
            source_ref^,
            signers("example-org", ".github/workflows/artifacts.yml", expect_refs()),
            stamp_at(FakeClock(), 5),
        )
        _ = verifier.verify(attest)
        assert_equal(len(recording.runs[].spawns), 1)
        var spawn = recording.runs[].spawns[0].copy()
        assert_equal(spawn.program, gh[i])
        assert_equal(spawn.cwd, "/srv/boot/1.2.3/.verify/gh")
        var at = -1
        for k in range(len(spawn.args)):
            if spawn.args[k] == "--custom-trusted-root":
                at = k
        assert_true(at >= 0)
        assert_equal(spawn.args[at + 1], root[i])


def test_the_host_ports_ask_the_release_and_a_refusal_keeps_nothing() raises:
    """Proves that with a loadable config and CA bundle the host's fetch asks the release for `netboot.json` over HTTPS; a
    release that closes the connection is refused as `boot_set_refused` naming the URL, and the new directory is gone; with
    and without `[prepare] platform`. Catches settings that never reach the real HTTPS client, and a refused run that leaves a
    half-made directory."""
    var setup = Setup.new("ports")
    var lane = _lane()
    var listener = TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(8))
    var port = listener.local_port()
    var sub = submit_blocking(lane.dispatcher(), _Closer(listener^, 2))
    var ticket = sub.take_ticket()
    var release = "https://127.0.0.1:" + String(port) + "/v1.2.3"
    var params = setup.params(some("1.2.3"), none(), "")
    var text = read_text(params)
    _ = setup.params_text(text.replace("https://releases.example/v1.2.3", release))
    var extras = List[String]()
    extras.append("")
    extras.append('platform = ["linux-arm64"]\n')
    for extra in extras:
        setup.settings_with(extra)
        var ended = step(setup, Step.PREPARE, params, FakeSystemctl(), HostFetch())
        var detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "boot_set_refused")
        assert_equal(detail, release + "/netboot.json: could not connect, or the request was not answered")
        assert_equal(len(setup.listing()), 0)
    var closer = ticket^.wait()
    assert_equal(closer.served, 2)
    lane.shutdown()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
