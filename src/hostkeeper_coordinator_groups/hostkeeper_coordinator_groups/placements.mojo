# =============================================================================
# placements.mojo -- a host that is up but takes no job, from what the job server's metrics say of each host's placements.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/placements.rs (docs/design/host-health-alerts.md, section 5.4): `Placements`
# keeps, per host, the run of reads in which its refusals grew while nothing was booked on it (`Refusing`): from the first such
# read (`since`) to the last (`last_refused`). The run ends at the first read that finds something booked on the host (its next
# placement), or that no longer lists the host; and, before it has lasted the window, at a read that finds its refusals still
# for a whole window (no job waits for it any more). Once its refusals have grown over a whole window (`--alert-refuses-jobs-secs`,
# 15 minutes by default) with nothing booked, it stands, and `refusing_hosts` names it until its next placement, whatever the
# queue does meanwhile. A counter that went down is a job server that restarted: its value is what was counted since. The first
# read counts nothing, as nothing says when its counts were made. The text of the three families is metrics_text.mojo's.
#
# Differences from the Rust:
# - a time is whole seconds since the coordinator started (`Int`), as in hostkeeper_decide, where the Rust holds a `Duration`;
# - the mutex is komira's `SpinMutex` behind an `ArcPointer`, so that the reads through a `Coordinator` that is passed by
#   reference change what it keeps;
# - `refusing_hosts` answers `RefusingHost`, the facts of the alert `host_refuses_jobs` of each host that stands, and not its
#   text: the alert and its message are step H12's.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_wire import HostId

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap, SSet, pair_first, pair_key, pair_second

from hostkeeper_coordinator_groups.metrics_text import PROVIDER_DOWN, Reading

comptime DEFAULT_REFUSES_JOBS_SECS: Int = 15 * 60
"""The default of `--alert-refuses-jobs-secs`: 15 minutes."""


struct Refusing(Copyable, Movable):
    """A host whose refusals grew, read after read, with nothing booked on it."""

    var since: Int
    """The first read that found its refusals grown, by the coordinator's clock."""
    var since_unix: UInt64
    """The same, in unix seconds."""
    var last_refused: Int
    """The last read that found them grown."""
    var refusals: SMap[UInt64]
    """The refusals counted since `since`, by reason."""
    var down: SSet
    """The mount providers down on the host, as the last read that found its refusals grown listed them."""

    def __init__(out self, since: Int, since_unix: UInt64):
        self.since = since
        self.since_unix = since_unix
        self.last_refused = since
        self.refusals = SMap[UInt64]()
        self.down = SSet()

    def stands(self, window: Int) -> Bool:
        """Whether its refusals grew over a whole `window`: then it stands until its next placement."""
        return self.last_refused - self.since >= window


struct Standing(Copyable, Movable):
    """A host that stands refusing, and its run."""

    var host: String
    var refusing: Refusing

    def __init__(out self, var host: String, var refusing: Refusing):
        self.host = host^
        self.refusing = refusing^


struct Tracked(Copyable, Movable):
    """What `Placements` keeps between reads."""

    var last: Optional[SMap[UInt64]]
    """The refusals of the last read; none before the first."""
    var hosts: SMap[Refusing]
    """The hosts refusing, by host."""

    def __init__(out self):
        self.last = Optional[SMap[UInt64]]()
        self.hosts = SMap[Refusing]()


struct _Cell(Movable):
    var mutex: SpinMutex
    var tracked: Tracked

    def __init__(out self):
        self.mutex = SpinMutex()
        self.tracked = Tracked()


def grown(last: Optional[SMap[UInt64]], now: SMap[UInt64]) -> SMap[SMap[UInt64]]:
    """How much each host's refusals grew from `last` to `now`, by host and reason, the reasons that did not grow left out:
    nothing on a first read (`last` none); a count `last` has not is new since it, and a count lower than `last`'s was counted
    since the job server's restart."""
    var out = SMap[SMap[UInt64]]()
    if not last:
        return out^
    for i in range(len(now)):
        var key = now.key_at(i)
        var count = now.value_at(i)
        var before = last.value().get(key)
        var more = count
        if before and before.value() <= count:
            more = count - before.value()
        if more > 0:
            var host = pair_first(key)
            var reasons = out.get(host).or_else(SMap[UInt64]())
            reasons.put(pair_second(key), more)
            out.put(host, reasons^)
    return out^


struct Placements(Copyable, Movable):
    """The hosts that refuse the jobs waiting for them, read after read (`read`). Copies share what they keep."""

    var _window: Int
    var _cell: ArcPointer[_Cell]

    def __init__(out self, window: Int = DEFAULT_REFUSES_JOBS_SECS):
        """No host refusing yet; a host stands once its refusals grew over `window` seconds."""
        self._window = window
        self._cell = ArcPointer[_Cell](_Cell())

    def read(self, reading: Reading, now: Int, unix: UInt64):
        """Takes `reading`, made at `now` by the coordinator's clock and at `unix`."""
        self._cell[].mutex.lock()
        var growth = grown(self._cell[].tracked.last, reading.refusals)
        self._cell[].tracked.last = Optional[SMap[UInt64]](reading.refusals.copy())
        var hosts = SSet()
        for i in range(len(growth)):
            _ = hosts.add(growth.key_at(i))
        var held = self._cell[].tracked.hosts.keys()
        for i in range(len(held)):
            _ = hosts.add(held[i])
        var names = hosts.keys()
        for k in range(len(names)):
            var host = names[k].copy()
            var refused = growth.get(host)
            var tracked = self._cell[].tracked.hosts.get(host)
            if reading.booked.contains(host) or not reading.listed.contains(host):
                _ = self._cell[].tracked.hosts.remove(host)
            elif refused:
                var refusing = Refusing(now, unix)
                if tracked:
                    refusing = tracked.value().copy()
                refusing.last_refused = now
                var reasons = refused.value().copy()
                for j in range(len(reasons)):
                    var reason = reasons.key_at(j)
                    var before = refusing.refusals.get(reason).or_else(UInt64(0))
                    refusing.refusals.put(reason, before + reasons.value_at(j))
                var down = reading.down.get(host)
                if down:
                    refusing.down = down.value().copy()
                else:
                    refusing.down = SSet()
                self._cell[].tracked.hosts.put(host, refusing^)
            elif tracked:
                var run = tracked.value().copy()
                if not run.stands(self._window) and now - run.last_refused >= self._window:
                    _ = self._cell[].tracked.hosts.remove(host)
        self._cell[].mutex.unlock()

    def standing(self) -> List[Standing]:
        """The hosts that stand refusing, by host."""
        self._cell[].mutex.lock()
        var out = List[Standing]()
        var hosts = self._cell[].tracked.hosts.copy()
        self._cell[].mutex.unlock()
        for i in range(len(hosts)):
            var refusing = hosts.value_at(i)
            if refusing.stands(self._window):
                out.append(Standing(hosts.key_at(i), refusing^))
        return out^


@fieldwise_init
struct RefusingHost(Copyable, Movable):
    """The facts of the alert `host_refuses_jobs` of a host that stands: which host, the reason of the most of its refusals, how
    many, the mount providers down, how long it has taken no job and since when."""

    var host: String
    """The host's id."""
    var reason: String
    """The reason of the most refusals; of two with as many, the first by name."""
    var count: UInt64
    """The refusals of that reason in the run."""
    var down: List[String]
    """The mount providers down on the host, by name."""
    var since_unix: UInt64
    """The second the run began."""
    var minutes: Int
    """Whole minutes from the run's first read to `now`."""

    def provider_down(self) -> Bool:
        """Whether the reason is that a mount provider its jobs name is down."""
        return self.reason == String(PROVIDER_DOWN)


@fieldwise_init
struct HostRun(Copyable, Movable):
    """A host standing refusing, by host id, and its run."""

    var id: HostId
    var refusing: Refusing


def refusing_hosts(fleet: Fleet, refusing: List[HostRun], now: Int) -> List[RefusingHost]:
    """The alert `host_refuses_jobs` of each host of `refusing` the coordinator has heard (the fleet holds its node), at `now`
    by its clock, as data."""
    var out = List[RefusingHost]()
    for i in range(len(refusing)):
        if not fleet.node(refusing[i].id):
            continue
        var run = refusing[i].refusing.copy()
        # The reason of the most refusals; of two with as many, the first by name (the map's order).
        var reason = String()
        var most = UInt64(0)
        for j in range(len(run.refusals)):
            var count = run.refusals.value_at(j)
            if count > most:
                reason = run.refusals.key_at(j)
                most = count
        var secs = now - run.since
        if secs < 0:
            secs = 0
        out.append(RefusingHost(refusing[i].id.as_str(), reason^, most, run.down.keys(), run.since_unix, secs // 60))
    return out^
