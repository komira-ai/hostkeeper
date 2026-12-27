# =============================================================================
# test_launcher.mojo -- the repository installer's tools port over the step launcher's
# transient units.
# =============================================================================
#
# The port of the first six tests of crates/hostkeeper-install/tests/launcher.rs (the
# `LauncherTools` ones, under the names they have there). The other six (`every_tool_has_a_path_and_a_name`,
# the run builders, the output's methods and the pause) are in test_repo_tools.mojo.
#
# The Rust `Fake` launcher of that file is `_Fake` here: it runs no step, records each tool call as
# owned values (`_Seen`) and answers the next of its answers. A launcher is a handle, so the
# test keeps one copy and `LauncherTools` holds the other (as the Rust one borrows it). The
# shared counter of the Rust `&AtomicU64` is a `RunCounter` handle (`RunCounter(7)` counts from
# 7); its copies share one count.
#
# New in the Mojo port: the unit a run is given reads the counter once per run, whether the
# launcher answers or fails, and a `LaunchError` of an I/O error keeps the operating system's
# text.
#
# No fixture file is read.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.launcher import (
    AdditiveCall,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolEnv,
    ToolExit,
    ToolNetwork,
)

from hostkeeper_install.repository_launcher import LauncherTools, RunCounter
from hostkeeper_install.repository_tools import Run, Tool, ToolError, ToolOutput, Tools


struct _Seen(Copyable, Movable):
    """What one `run_tool` call carried, as owned values."""

    var service: String
    var unit: String
    var program: String
    var args: List[String]
    var timeout_secs: UInt64
    var network: ToolNetwork
    var writable: Optional[List[String]]
    var working_dir: Optional[String]
    var env: List[ToolEnv]

    def __init__(out self, call: ToolCall):
        self.service = call.service.copy()
        self.unit = call.unit.copy()
        self.program = call.program.copy()
        self.args = call.args.copy()
        self.timeout_secs = call.timeout_secs
        self.network = call.network
        self.writable = call.writable.copy()
        self.working_dir = call.working_dir.copy()
        self.env = call.env.copy()


struct _Answer(Copyable, Movable):
    """What the launcher answers one call with: an exit, or a launch error."""

    var exit: Optional[ToolExit]
    var error: Optional[LaunchError]

    def __init__(out self, var exit: Optional[ToolExit], var error: Optional[LaunchError]):
        self.exit = exit^
        self.error = error^


struct _State(Movable):
    var seen: List[_Seen]
    var answers: List[_Answer]
    var next: Int

    def __init__(out self):
        self.seen = List[_Seen]()
        self.answers = List[_Answer]()
        self.next = 0


def _exit(code: Int, stdout: String) -> ToolExit:
    var out = List[UInt8]()
    out.extend(stdout.as_bytes())
    return ToolExit(Optional[Int](code), out^, List[UInt8](), False)


struct _Fake(StepLauncher, Copyable, Movable):
    """A launcher that runs no step, records each tool call, and answers the next of its answers (an exit of code 0 when none are left)."""

    var _state: ArcPointer[_State]

    def __init__(out self):
        self._state = ArcPointer[_State](_State())

    def answer_exit(self, exit: ToolExit):
        self._state[].answers.append(_Answer(Optional[ToolExit](exit.copy()), None))

    def answer_error(self, error: LaunchError):
        self._state[].answers.append(_Answer(None, Optional[LaunchError](error.copy())))

    def seen(self) -> List[_Seen]:
        return self._state[].seen.copy()

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        raise LaunchError.launcher("a tool run is not a step")

    def stop(self, unit: String) raises LaunchError:
        raise LaunchError.launcher("a tool run is not stopped")

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise LaunchError.launcher("a tool run is not an additive step")

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        self._state[].seen.append(_Seen(call))
        var at = self._state[].next
        if at >= len(self._state[].answers):
            return _exit(0, "")
        self._state[].next += 1
        ref answer = self._state[].answers[at]
        if answer.error:
            raise answer.error.value().copy()
        return answer.exit.value().copy()


def _args(first: String, second: String = "") -> List[String]:
    """The arguments `first` and, when it is not empty, `second`."""
    var out = List[String]()
    out.append(first)
    if second != "":
        out.append(second)
    return out^


def _env(name: String, value: String) -> ToolEnv:
    return ToolEnv(name, value)


def _units(fake: _Fake) -> List[String]:
    var out = List[String]()
    for s in fake.seen():
        out.append(s.unit.copy())
    return out^


# Proves an offline run reaches the launcher as the tool's absolute path with its arguments,
# its bound, the offline network, no confinement, no working directory and `LC_ALL=C`, for the
# service, in a unit named for the service and the tool.
# Catches a run through the search path, a network a run was not given, or a missing locale
# that changes the words the backend reads.
def test_an_offline_run_is_a_confined_free_offline_call() raises:
    var fake = _Fake()
    var tools = LauncherTools(fake.copy(), "mdm")
    var run = Run.offline(Tool.DPKG_QUERY, _args("-W", "mdm"), 30)
    assert_true(tools.run(run) == ToolOutput.exit(0, ""))
    var seen = fake.seen()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].service, "mdm")
    assert_equal(seen[0].unit, "hostkeeper-install-mdm-dpkg-query-0")
    assert_equal(seen[0].program, "/usr/bin/dpkg-query")
    assert_equal(len(seen[0].args), 2)
    assert_equal(seen[0].args[0], "-W")
    assert_equal(seen[0].args[1], "mdm")
    assert_equal(seen[0].timeout_secs, UInt64(30))
    assert_true(seen[0].network == ToolNetwork.OFFLINE)
    assert_false(Bool(seen[0].writable))
    assert_false(Bool(seen[0].working_dir))
    assert_equal(len(seen[0].env), 1)
    assert_true(seen[0].env[0] == _env("LC_ALL", "C"))


# Proves a fetch run carries the network, the paths it may write (also none at all), its
# working directory and its extra environment after `LC_ALL=C`, in order.
# Catches a fetch that runs unconfined, an empty list of writable paths that is read as none,
# and an environment in another order.
def test_a_fetch_run_carries_its_network_writable_paths_directory_and_environment() raises:
    var fake = _Fake()
    var tools = LauncherTools(fake.copy(), "mdm")
    var work = List[String]()
    work.append("/var/lib/hostkeeper/apt/mdm")
    var run = (
        Run.offline(Tool.APT_GET, _args("download", "mdm=1.0"), 90)
        .fetching()
        .writing(work)
        .in_dir("/var/lib/hostkeeper/apt/mdm")
        .with_env("APT_CONFIG", "/var/lib/hostkeeper/apt/mdm/apt.conf")
    )
    _ = tools.run(run)
    var nothing = Run.offline(Tool.APT_CACHE, _args("show"), 5).writing(List[String]())
    _ = tools.run(nothing)
    var seen = fake.seen()
    assert_true(seen[0].network == ToolNetwork.FETCH)
    assert_equal(seen[0].timeout_secs, UInt64(90))
    assert_equal(seen[0].program, "/usr/bin/apt-get")
    assert_equal(len(seen[0].writable.value()), 1)
    assert_equal(seen[0].writable.value()[0], "/var/lib/hostkeeper/apt/mdm")
    assert_equal(seen[0].working_dir.value(), "/var/lib/hostkeeper/apt/mdm")
    assert_equal(len(seen[0].env), 2)
    assert_true(seen[0].env[0] == _env("LC_ALL", "C"))
    assert_true(seen[0].env[1] == _env("APT_CONFIG", "/var/lib/hostkeeper/apt/mdm/apt.conf"))
    assert_true(seen[1].network == ToolNetwork.OFFLINE)
    assert_true(Bool(seen[1].writable), "no path writable is not unconfined")
    assert_equal(len(seen[1].writable.value()), 0)


# Proves each run has a unit name of its own, counting up across tools, so one run's unit is
# never the next one's. Catches a counter kept per tool, or one that does not advance.
def test_each_run_has_a_unit_of_its_own() raises:
    var fake = _Fake()
    var tools = LauncherTools(fake.copy(), "web")
    _ = tools.run(Run.offline(Tool.DPKG, List[String](), 1))
    _ = tools.run(Run.offline(Tool.DPKG, List[String](), 1))
    _ = tools.run(Run.offline(Tool.SYSTEMCTL, List[String](), 1))
    var units = _units(fake)
    assert_equal(len(units), 3)
    assert_equal(units[0], "hostkeeper-install-web-dpkg-0")
    assert_equal(units[1], "hostkeeper-install-web-dpkg-1")
    assert_equal(units[2], "hostkeeper-install-web-systemctl-2")
    var other = _Fake()
    _ = LauncherTools(other.copy(), "web").run(Run.offline(Tool.DPKG, List[String](), 1))
    assert_equal(other.seen()[0].unit, "hostkeeper-install-web-dpkg-0")


# Proves two ports that share a counter never name the same unit, whichever of them runs: a
# daemon makes a port for each step and each heartbeat's read of the same service, which may
# run at once. The counter goes on from where the caller set it.
# Catches a heartbeat's `dpkg-query` and an order's asking systemd for the same transient unit.
def test_ports_that_share_a_counter_never_name_the_same_unit() raises:
    var fake = _Fake()
    var runs = RunCounter(7)
    var order = LauncherTools.sharing(fake.copy(), "web", runs.copy())
    var beat = LauncherTools.sharing(fake.copy(), "web", runs.copy())
    _ = order.run(Run.offline(Tool.DPKG_QUERY, List[String](), 1))
    _ = beat.run(Run.offline(Tool.DPKG_QUERY, List[String](), 1))
    _ = order.run(Run.offline(Tool.DPKG_QUERY, List[String](), 1))
    var units = _units(fake)
    assert_equal(len(units), 3)
    assert_equal(units[0], "hostkeeper-install-web-dpkg-query-7")
    assert_equal(units[1], "hostkeeper-install-web-dpkg-query-8")
    assert_equal(units[2], "hostkeeper-install-web-dpkg-query-9")
    assert_equal(runs.value(), UInt64(10))


# Proves the launcher's exit becomes the tool's output: the code (or none), both streams and
# the cut flag. Catches a field of the exit that is dropped on its way.
def test_the_exit_maps_to_the_tool_output() raises:
    var fake = _Fake()
    var out = List[UInt8]()
    out.extend("out".as_bytes())
    var err = List[UInt8]()
    err.extend("E: err".as_bytes())
    fake.answer_exit(ToolExit(Optional[Int](100), out^, err^, True))
    fake.answer_exit(ToolExit(None, List[UInt8](), List[UInt8](), False))
    var tools = LauncherTools(fake.copy(), "mdm")
    var run = Run.offline(Tool.APT_GET, List[String](), 1)
    var first = tools.run(run)
    assert_equal(first.code.value(), 100)
    assert_equal(String(unsafe_from_utf8=Span(first.stdout)), "out")
    assert_equal(String(unsafe_from_utf8=Span(first.stderr)), "E: err")
    assert_true(first.cut)
    assert_true(tools.run(run) == ToolOutput())


# Proves a launcher that fails is a `ToolError` carrying its text.
# Catches a launch error that is lost or reworded on its way to the installer's report.
def test_a_launcher_error_is_a_tool_error_with_its_text() raises:
    var fake = _Fake()
    fake.answer_error(LaunchError.launcher("no unit could be made"))
    fake.answer_error(LaunchError.no_start("no such program"))
    fake.answer_error(LaunchError.from_io(IoError.other("the pipe broke")))
    var tools = LauncherTools(fake.copy(), "mdm")
    var run = Run.offline(Tool.APT_GET, List[String](), 1)
    var texts = List[String]()
    for _ in range(3):
        try:
            _ = tools.run(run)
        except e:
            texts.append(String(e))
    assert_equal(len(texts), 3)
    assert_equal(texts[0], "the launcher failed: no unit could be made")
    assert_equal(texts[1], "the hook did not start: no such program")
    assert_equal(texts[2], "the pipe broke")


# New in the Mojo port. Proves a failed run still takes its number, so the next run's unit is
# not the failed one's, and an error is a `ToolError` of kind equal to another with its text.
# Catches a counter that advances only when the launcher answers.
def test_a_failed_run_still_uses_up_its_unit_number() raises:
    var fake = _Fake()
    fake.answer_error(LaunchError.launcher("no unit could be made"))
    var tools = LauncherTools(fake.copy(), "web")
    var run = Run.offline(Tool.DPKG, List[String](), 1)
    var failed = False
    try:
        _ = tools.run(run)
    except e:
        failed = e == ToolError("the launcher failed: no unit could be made")
    assert_true(failed)
    _ = tools.run(run)
    var units = _units(fake)
    assert_equal(units[0], "hostkeeper-install-web-dpkg-0")
    assert_equal(units[1], "hostkeeper-install-web-dpkg-1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
