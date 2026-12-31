# =============================================================================
# probe_kind.mojo -- the `probe` kind of a Mac: the read-only programs it runs on a drained Mac and the probe file it keeps.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/probe.rs (lines 1 to 292; `PROBE_FILE`, `MAX_PROBE_FILE_BYTES`,
# `read_probe` and `write_probe` are `probe_file`'s). On a drained Mac, the maintenance hook's `cutover` runs a fixed list of
# read-only programs (`probe_steps`) the way it runs its own, and keeps what each gave in the probe file beside the run record
# (`PROBE_FILE`), which the daemon's report carries (`MaintenanceReport.probe`) until the next probe. It installs nothing and
# changes nothing on the Mac but that file, unless the order names an Xcode archive to check (below).
#
# Where the programs run. In the hook's own launchd job, which the daemon starts in the System domain as root for each step of a
# run, each as a child of the hook by its absolute path, with an environment, no standard input and a deadline: the context of the
# Mac's update steps. So the probe answers, with nobody's shell in between, who is at the console then, which launchd domain the
# hook runs in, what environment its programs are given and what `fdesetup` answers there.
#
# What fails. A program that exits non-zero, writes on standard error, does not start or is killed at its deadline is a result,
# kept with its exit code (none when it did not exit by itself) and its output; the probe goes on to the next. Only a probe file
# that cannot be written fails the `cutover` (`probe_unwritten`, which halts the host as any failed apply does), and `verify` fails
# `probe_missing` when the file does not hold this run's probe.
#
# Output. Each step keeps the non-empty lines of its standard output, then of its standard error, each trimmed and joined by `; `,
# cut at a character's boundary to `MAX_PROBE_OUTPUT` bytes (`cut` says so). No program is given a password, and none of the
# programs reads a secret.
#
# An archive to check. When the order's `Maintain.xcodes` names an Xcode archive (the probe of `hk xcode add` and `hk xcode
# verify`) and the kind has an archive check, `prepare` fetches the archive from the coordinator's store, and `cutover` runs the
# archive check's steps in place of the probe's and removes what it fetched: the Mac's programs are given the archive's path,
# nothing is installed, and nothing is left in `/Applications`. With no archive in the order, the probe is as above.
#
# Deviations from the Rust:
#   * The programs run through a `ToolRunner` (the program and the deadline go with each call); the Rust's `Programs` port runs them
#     through the hook's launchd job and belongs to the hook's macOS kind. A run with no answer, in a test, is the fake runner's
#     spawn failure.
#   * The archive check is the trait `ArchiveSteps` (`present`, `prepare`, `steps`); `ArchiveCheck` of the Rust's `xcode::check` is
#     the hook's Xcode kind's and implements it. `NoArchive` is the kind without one; `with_archive_check` gives a kind of another
#     type, as the type parameter changes. `at_host` is `probe_kind_at_host`, which has no archive check.
#   * `MAX_PROBE_OUTPUT`, `MAX_PROBE_STEPS` are `report_bounds`'; `STEPS` is the function `probe_steps()`; `STEP_DEADLINE` is
#     `STEP_DEADLINE_SECS`.
#   * The run directory is an `Optional[String]`, the Rust `Option<PathBuf>`; a file's write error is `IoError`'s text.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_install._text import lines, trim
from hostkeeper_proto.agent_maintenance import MaintenanceProbe, MaintenanceProbeStep, XcodeEntry
from hostkeeper_steps._sys import IoError, join

from hostkeeper_daemon_maintenance.collect import clip
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.look_ports import UnixClock
from hostkeeper_daemon_maintenance.probe_file import PROBE_FILE, read_probe, write_probe
from hostkeeper_daemon_maintenance.report_bounds import MAX_PROBE_OUTPUT, MAX_PROBE_STEPS
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolFailure, ToolRunner
from hostkeeper_daemon_maintenance.unix_source import UnixSource

comptime REASON_PROBE_UNWRITTEN = "probe_unwritten"
"""The reason of a probe whose file could not be written."""
comptime REASON_PROBE_MISSING = "probe_missing"
"""The reason of a `verify` that finds no probe of the run in the probe file."""
comptime STEP_DEADLINE_SECS: UInt64 = 60
"""How long each program of the probe may run."""


struct Step(Copyable, Movable):
    """One program of the probe: its name in the report, its absolute path and its arguments."""

    var name: String
    var program: String
    var args: List[String]

    def __init__(out self, name: String, program: String, var args: List[String]):
        self.name = name.copy()
        self.program = program.copy()
        self.args = args^


def probe_steps() -> List[Step]:
    """The probe's programs, in the order run: who owns the console and who is logged in, who the hook runs as and in which launchd
    domain, the environment its programs get, the macOS it runs, and FileVault's two answers the update path reads."""
    var steps = List[Step]()
    steps.append(Step("console", "/usr/bin/stat", [String("-f"), String("%Su"), String("/dev/console")]))
    steps.append(Step("who", "/usr/bin/who", List[String]()))
    steps.append(Step("id", "/usr/bin/id", List[String]()))
    steps.append(Step("managername", "/bin/launchctl", [String("managername")]))
    steps.append(Step("env", "/usr/bin/env", List[String]()))
    steps.append(Step("sw_vers", "/usr/bin/sw_vers", List[String]()))
    steps.append(Step("fdesetup_status", "/usr/bin/fdesetup", [String("status")]))
    steps.append(Step("fdesetup_supportsauthrestart", "/usr/bin/fdesetup", [String("supportsauthrestart")]))
    return steps^


def joined(texts: List[String]) -> String:
    """The non-empty lines of each of `texts`, trimmed, in order, joined by `; `."""
    var out = String()
    for i in range(len(texts)):
        var all = lines(texts[i])
        for j in range(len(all)):
            var line = trim(all[j])
            if line.byte_length() == 0:
                continue
            if out.byte_length() > 0:
                out += "; "
            out += line
    return out^


def bounded(text: String) -> Tuple[String, Bool]:
    """`text` cut to at most `MAX_PROBE_OUTPUT` bytes at a character's boundary, and whether it was."""
    if text.byte_length() <= MAX_PROBE_OUTPUT:
        return (text.copy(), False)
    return (clip(text, MAX_PROBE_OUTPUT), True)


trait ArchiveSteps(Copyable, Deinitable, Movable):
    """The check of an Xcode archive a probe may be given (`ArchiveCheck` of the hook's Xcode kind)."""

    def present(self) -> Bool:
        """Whether there is a check: false for a kind that has none, which ignores the archive an order names."""
        ...

    def prepare(self, xcodes: List[XcodeEntry]) raises KindError:
        """Fetches the archive the order names."""
        ...

    def steps(self, xcodes: List[XcodeEntry]) -> List[MaintenanceProbeStep]:
        """The steps that check the archive, in place of the probe's own, and the removal of what `prepare` fetched."""
        ...


struct NoArchive(ArchiveSteps, Copyable, Movable):
    """The kind that checks no archive."""

    def __init__(out self):
        pass

    def present(self) -> Bool:
        return False

    def prepare(self, xcodes: List[XcodeEntry]) raises KindError:
        pass

    def steps(self, xcodes: List[XcodeEntry]) -> List[MaintenanceProbeStep]:
        return List[MaintenanceProbeStep]()


def _unwritten(why: String) -> KindError:
    return KindError.failed(String(REASON_PROBE_UNWRITTEN), "the probe file could not be written: " + why)


def _missing(detail: String) -> KindError:
    """The failure of a `verify` that finds no probe of the run."""
    return KindError.failed(String(REASON_PROBE_MISSING), detail)


struct ProbeKind[T: ToolRunner, C: UnixClock, A: ArchiveSteps](MaintenanceKind, Copyable, Movable):
    """The `probe` kind of a Mac: its programs, its clock and the directory of its file."""

    var tool: Self.T
    var clock: Self.C
    var dir: Optional[String]
    """The run's directory, where the probe file goes; none for parameters on standard input, where no `cutover` runs."""
    var archive: Self.A
    """The check of the Xcode archive an order names."""

    def __init__(out self, var tool: Self.T, var clock: Self.C, var dir: Optional[String], var archive: Self.A):
        self.tool = tool^
        self.clock = clock^
        self.dir = dir^
        self.archive = archive^

    def with_archive_check[B: ArchiveSteps](deinit self, var check: B) -> ProbeKind[Self.T, Self.C, B]:
        """This probe, checking the Xcode archive an order names with `check`."""
        var tool = self.tool^
        var clock = self.clock^
        var dir = self.dir^
        return ProbeKind[Self.T, Self.C, B](tool^, clock^, dir^, check^)

    def _step(self, step: Step) -> MaintenanceProbeStep:
        """What `step` gave."""
        var code = Optional[Int32]()
        var text = String()
        try:
            var out = self.tool.run(step.program, step.args, STEP_DEADLINE_SECS)
            if out.code:
                code = Optional[Int32](Int32(out.code.value()))
            text = joined([out.stdout_text(), out.stderr_text()])
        except failure:
            if failure.kind == ToolFailure.SPAWN:
                text = step.program + " did not start: " + failure.why
            else:
                text = step.program + " was killed at its deadline of " + String(STEP_DEADLINE_SECS) + "s"
        var kept = bounded(text)
        return MaintenanceProbeStep(step.name, code, kept[0], kept[1])

    def _steps(self) -> List[MaintenanceProbeStep]:
        """Every step of `probe_steps()`, in order."""
        var table = probe_steps()
        var out = List[MaintenanceProbeStep]()
        for i in range(len(table)):
            out.append(self._step(table[i]))
        return out^

    def _file(self) raises String -> String:
        """The probe file's path, or why this hook keeps none."""
        if self.dir:
            return join(self.dir.value(), PROBE_FILE)
        raise IoError.other("the hook keeps no run directory").message

    def prepare(self, params: MaintainParams) raises KindError:
        """Nothing to stage, unless the order names an archive and the kind checks one: the archive is fetched."""
        if self.archive.present():
            self.archive.prepare(params.maintain().xcodes)

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        """Runs every step (of `probe_steps()`, or of the archive check when the order names an archive and the kind checks one)
        and writes the probe file; applied, its version the number of steps run. A hook that keeps no run directory runs no step."""
        var path = String()
        try:
            path = self._file()
        except why:
            raise _unwritten(why)
        var xcodes = params.maintain().xcodes.copy()
        var steps = List[MaintenanceProbeStep]()
        if self.archive.present() and len(xcodes) > 0:
            steps = self.archive.steps(xcodes)
        else:
            steps = self._steps()
        var count = len(steps)
        var probe = MaintenanceProbe(params.run_id(), self.clock.unix_secs(), steps^)
        try:
            write_probe(path, probe)
        except error:
            raise _unwritten(error.message)
        return Cutover.applied(String(count) + " steps")

    def restart(self, params: MaintainParams) raises KindError -> Bool:
        """False: no restart of its own."""
        return False

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        """Never asked for: the probe needs no reboot."""
        raise KindError.unsupported(Kind.probe())

    def verify(self, params: MaintainParams) raises KindError:
        """The probe file holds this run's probe."""
        var path = String()
        try:
            path = self._file()
        except why:
            raise _missing("the probe file could not be read: " + why)
        var probe: MaintenanceProbe
        try:
            probe = read_probe(path)
        except error:
            raise _missing("the probe file could not be read: " + error.message)
        if probe.run_id != params.run_id():
            raise _missing("the probe file holds the probe of run " + probe.run_id)


def probe_kind_at_host(dir: Optional[String]) -> ProbeKind[ProcessToolRunner, UnixSource, NoArchive]:
    """The probe of this Mac, in the run's directory `dir`, with no archive check."""
    return ProbeKind[ProcessToolRunner, UnixSource, NoArchive](
        ProcessToolRunner.in_c_locale(), UnixSource.system(), dir.copy(), NoArchive()
    )
