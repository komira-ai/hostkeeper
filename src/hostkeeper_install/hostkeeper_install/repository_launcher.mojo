# =============================================================================
# repository_launcher.mojo -- the `Tools` port over the step launcher (packages.md section 5.1): each run is a transient
# unit of the service, named `hostkeeper-install-<service>-<tool>-<n>`, bounded, offline but for a fetch, and confined to
# the paths its run may write.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/launcher.rs.
#
# Deviations from the Rust: the launcher is a type parameter holding a handle (`StepLauncher`'s copies share what the
# launcher holds, as the Rust `&dyn StepLauncher` borrows one); the counter of the runs that numbers their units is the
# handle `RunCounter` (an atomic behind an `ArcPointer`, so that its copies share one count), where Rust's is `Runs::Own`
# or a borrowed `&AtomicU64`: a port made with `LauncherTools(launcher, service)` has a counter of its own from 0, one made
# with `sharing` the caller's.
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicU64
from hostkeeper_steps.launcher import StepLauncher, ToolCall, ToolNetwork

from hostkeeper_install.repository_tools import Network, Run, ToolError, ToolOutput, Tools


struct _Count(Movable):
    var runs: AtomicU64

    def __init__(out self, first: UInt64):
        self.runs = AtomicU64(first)


struct RunCounter(Copyable, Movable):
    """The counter of the runs that numbers their units. A handle: its copies share one count."""

    var _count: ArcPointer[_Count]

    def __init__(out self, first: UInt64 = 0):
        """A counter that gives `first` to the first run."""
        self._count = ArcPointer[_Count](_Count(first))

    def next(self) -> UInt64:
        """The number of the next run, and counts it."""
        return self._count[].runs.fetch_add(UInt64(1))

    def value(self) -> UInt64:
        """How many numbers the counter has given, counting from where it began: the number the next run gets."""
        return self._count[].runs.load()


struct LauncherTools[L: StepLauncher](Copyable, Movable, Tools):
    """The tools of one service, run by a launcher."""

    var _launcher: Self.L
    var _service: String
    var _runs: RunCounter

    def __init__(out self, var launcher: Self.L, service: String):
        """The tools of `service`, run by `launcher`, their units numbered from 0."""
        self._launcher = launcher^
        self._service = service.copy()
        self._runs = RunCounter()

    def __init__(out self, var launcher: Self.L, service: String, var runs: RunCounter):
        self._launcher = launcher^
        self._service = service.copy()
        self._runs = runs^

    @staticmethod
    def sharing(var launcher: Self.L, service: String, var runs: RunCounter) -> Self:
        """The tools of `service`, run by `launcher`, their units numbered by `runs`: a daemon makes a port for each step and
        each heartbeat's read, and two of them may run a tool at once, so they share one counter and a unit is never the
        name of another run's."""
        return Self(launcher^, service, runs^)

    def _unit(self, tool: String) -> String:
        """The unit the next run of `tool` has."""
        var n = self._runs.next()
        return "hostkeeper-install-" + self._service + "-" + tool + "-" + String(n)

    def run(self, run: Run) raises ToolError -> ToolOutput:
        var network = ToolNetwork.OFFLINE
        if run.network == Network.FETCH:
            network = ToolNetwork.FETCH
        var call = ToolCall(
            self._service,
            self._unit(run.tool.name()),
            run.tool.path(),
            run.args,
            run.bound_secs,
            network,
            run.writable.copy(),
            run.working_dir.copy(),
            run.env,
        )
        try:
            var exit = self._launcher.run_tool(call)
            return ToolOutput(exit.code.copy(), exit.stdout.copy(), exit.stderr.copy(), exit.cut)
        except e:
            raise ToolError(String(e))
