# =============================================================================
# testing_boot.mojo -- what the tests of the start pass (tests/test_boot_a.mojo, tests/test_boot_b.mojo) share.
# =============================================================================
#
# The port of the helpers at the head of crates/hostkeeper-daemon/tests/boot.rs: `failed`, `rebooted_deferred`, `lost_in`,
# `restart`, `calls`, `web`, `two_unfinished` and `boot_id`, and of the `ok()` and `IRREVERSIBLE` of tests/support/mod.rs those tests
# read. The Rust `Option<Finished>` comparisons (`assert_eq!(x.verdict(), Some(ok()))`) are `check_verdict`, which fails with the
# two texts; `rig.verdict(service)` of the Rust, which is none while the update is unfinished, is `verdict_of`.
# =============================================================================

from hostkeeper_hook import Class, Phase, Step, Verdict
from hostkeeper_steps._sys import lstat, read_text, unlink_if_there, write_private, chmod
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.record import Finished, State
from hostkeeper_steps.resume import ResumeAction

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.boot_types import BOOT_ID_FILE, BootReport, ServiceBoot
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.testing_host import StdHost, TestDaemon

comptime IRREVERSIBLE = '{"reversible":false}'
"""The last line of a step that committed the update."""


def ok() -> Finished:
    """A `Succeeded` update with no promotion pending, and no reason."""
    return Finished(Verdict.succeeded(False), Optional[String]())


def failed(phase: Phase) -> Finished:
    """A `Failed` update of the class `release` in `phase`, with no reason."""
    return Finished(Verdict.failed(phase, Class.RELEASE), Optional[String]())


def rebooted_deferred() -> Finished:
    """The `Deferred` update with the reason `rebooted`."""
    return Finished(Verdict.deferred(None), Optional[String]("rebooted"))


def check_verdict(got: Optional[Finished], want: Finished) raises:
    """`got` is a verdict, and it is `want`."""
    if not got:
        raise Error("no verdict, want " + String(want))
    if got.value() != want:
        raise Error(String(got.value()) + ", want " + String(want))


def check_no_verdict(got: Optional[Finished]) raises:
    """`got` is no verdict."""
    if got:
        raise Error("a verdict, want none: " + String(got.value()))


def check_action(entry: ServiceBoot, want: ResumeAction) raises:
    """The cell of the resume table the start put `entry` in is `want`."""
    if not entry.action:
        raise Error("no resume action, want " + String(want))
    if entry.action.value() != want:
        raise Error(String(entry.action.value()) + ", want " + String(want))


def verdict_of(rig: StdHost, service: String) raises -> Optional[Finished]:
    """How the last update of `service` ended; none while it is unfinished."""
    var record = rig.record(service)
    if record.state.kind != State.FINISHED:
        return Optional[Finished]()
    return Optional[Finished](Finished(record.state.verdict.copy(), record.state.reason.copy()))


def put(path: String, text: String) raises:
    """Writes `text` to the file `path`, in place of what is there, at mode 0644."""
    _ = unlink_if_there(path)
    write_private(path, List[UInt8](text.as_bytes()))
    chmod(path, 0o644)


def there(path: String) raises -> Bool:
    """Whether something is at `path` (a link is not followed)."""
    return Bool(lstat(path))


def want(*lines_: String) -> List[String]:
    """The lines as a list."""
    var out = List[String]()
    for line in lines_:
        out.append(String(line))
    return out^


def same(got: List[String], expected: List[String]) raises:
    """`got` is `expected`, line by line."""
    if len(got) != len(expected):
        raise Error(String(len(got)) + " lines, want " + String(len(expected)) + ": " + String(", ").join(got))
    for i in range(len(expected)):
        if got[i] != expected[i]:
            raise Error("line " + String(i) + " is `" + got[i] + "`, want `" + expected[i] + "`")


def calls(log: Notes) -> List[String]:
    """The calls of the launcher (and the notices) noted in `log`, in order."""
    return log.lines()


def web(report: BootReport) raises -> ServiceBoot:
    """The entry of `web` in the report."""
    return report.services.of("web")


def boot_id(rig: StdHost) raises -> String:
    """The text of the boot id file."""
    return read_text(rig.state + "/" + String(BOOT_ID_FILE))


def lost_in(rig: StdHost, step: Step) raises:
    """A booted daemon runs `web`'s update to 2.0.0 until the launcher loses the run of `step`: the daemon is over when this
    returns, with that step's unit alive and its record `running`."""
    rig.add_staged("web", "2.0.0")
    var pair = rig.booted()
    var daemon = pair[0].copy()
    rig.launcher.lose("web", step)
    var reply = daemon.order(rig.update("web", "2.0.0", 1))
    var refusal = reply.refusal()
    if not refusal or refusal.value() != Refusal.LAUNCHER_FAILED:
        raise Error(String(reply))


struct Restart(Movable):
    """A new daemon's start pass: the daemon, its report, and the launcher's calls from now on."""

    var daemon: TestDaemon
    var report: BootReport
    var log: Notes

    def __init__(out self, var daemon: TestDaemon, var report: BootReport, var log: Notes):
        self.daemon = daemon^
        self.report = report^
        self.log = log^


def restart(rig: StdHost) raises -> Restart:
    """A new daemon's start pass, with the launcher's calls from now on in a log."""
    var log = Notes()
    rig.launcher.log_to(log)
    var pair = rig.booted()
    return Restart(pair[0].copy(), pair[1].copy(), log.copy())


def two_unfinished(rig: StdHost) raises:
    """`alpha` and `beta` each have an unfinished update: `alpha` lost in `prepare`, `beta` in `cutover`."""
    rig.add_staged("alpha", "2.0.0")
    rig.add_staged("beta", "2.0.0")
    var pair = rig.booted()
    var daemon = pair[0].copy()
    rig.launcher.lose("alpha", Step.PREPARE)
    rig.launcher.lose("beta", Step.CUTOVER)
    var services = want("alpha", "beta")
    for i in range(len(services)):
        var reply = daemon.order(rig.update(services[i], "2.0.0", 1))
        var refusal = reply.refusal()
        if not refusal or refusal.value() != Refusal.LAUNCHER_FAILED:
            raise Error(String(reply))
