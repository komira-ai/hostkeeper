# =============================================================================
# restarts.mojo -- a service's restarts as the heartbeat sends them (`ServiceBeat.restarts`): the counts of its run units
# summed, with the restarts of the last `RECENT_SECS` seconds that a `RestartWindow` counts across observations.
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/restarts.rs. The window keeps, per service and run unit, the counts it was given
# and when, in seconds of a monotonic clock the caller reads (the observer reads no clock). A unit's recent restarts are its
# count now less its count at its oldest observation in the window, so a restart before the window is never counted and the
# first observation of a unit counts none. A count that fell (systemd sets `NRestarts` back to 0 when the unit is started by
# hand, as a deploy does), or a time before the last one, starts the unit's window again, so a deploy's restart is not counted.
# At most `MAX_SAMPLES` observations of a unit are kept, the oldest dropped first; a unit that leaves the run set, or a service
# observed with no counts, is forgotten.
#
# The service's `count` and `recent` are the sums over its units, saturating; its `last_result` and `exit_status` are those of
# the first unit, in run order, whose result is not `success` (nor empty), or else of its first unit, the result cut to
# `MAX_LAST_RESULT` bytes. A service none of whose units has a count has no restarts.
#
# Deviations from the Rust: the maps by service and by unit are lists searched by name (a daemon has few services and units),
# and a sample list is a `List` whose front is dropped by `pop(0)` (at most `MAX_SAMPLES` + 1 long).
# =============================================================================

from hostkeeper_proto.host_health import ServiceRestarts

from hostkeeper_observe.limits import MAX_LAST_RESULT, cut_text
from hostkeeper_observe.observe import RunUnitRestarts

comptime RECENT_SECS: UInt64 = 600
"""The span `recent` counts restarts over, in seconds."""

comptime MAX_SAMPLES: Int = 256
"""The most observations of one unit the window keeps."""


struct _Sample(Copyable, Movable):
    """One observation of a unit's count."""

    var at: UInt64
    """When, in seconds of the caller's clock."""
    var count: UInt32
    """The unit's count then."""

    def __init__(out self, at: UInt64, count: UInt32):
        self.at = at
        self.count = count


struct _UnitWindow(Copyable, Movable):
    """The observations of one run unit."""

    var unit: String
    """The unit."""
    var samples: List[_Sample]
    """Its observations, oldest first."""

    def __init__(out self, unit: String, samples: List[_Sample]):
        self.unit = unit.copy()
        self.samples = samples.copy()


struct _ServiceWindow(Copyable, Movable):
    """The windows of one service's run units."""

    var service: String
    """The service."""
    var units: List[_UnitWindow]
    """Its units' windows."""

    def __init__(out self, service: String, units: List[_UnitWindow]):
        self.service = service.copy()
        self.units = units.copy()


struct RestartWindow(Movable):
    """The recent counts of every service's run units."""

    var services: List[_ServiceWindow]
    """The windows, one per service seen with counts."""

    def __init__(out self):
        """An empty window."""
        self.services = List[_ServiceWindow]()

    def record(mut self, service: String, seen: List[RunUnitRestarts], now_secs: UInt64) -> Optional[ServiceRestarts]:
        """The restarts of `service`, whose run units counted `seen` at `now_secs`, and the window moved on to them; none when
        `seen` is empty."""
        var before = List[_UnitWindow]()
        var rest = List[_ServiceWindow]()
        for i in range(len(self.services)):
            if self.services[i].service == service:
                before = self.services[i].units.copy()
            else:
                rest.append(self.services[i].copy())
        self.services = rest^
        var kept = List[_UnitWindow]()
        var recent = UInt32(0)
        for i in range(len(seen)):
            var samples = List[_Sample]()
            var left = List[_UnitWindow]()
            var taken = False
            for j in range(len(before)):
                if not taken and before[j].unit == seen[i].unit:
                    samples = before[j].samples.copy()
                    taken = True
                else:
                    left.append(before[j].copy())
            before = left^
            recent = _add(recent, _push(samples, now_secs, seen[i].restarts.count))
            var placed = False
            for j in range(len(kept)):
                if kept[j].unit == seen[i].unit:
                    kept[j] = _UnitWindow(seen[i].unit, samples)
                    placed = True
                    break
            if not placed:
                kept.append(_UnitWindow(seen[i].unit, samples))
        var restarts = summarize(seen, recent)
        if not restarts:
            return None
        self.services.append(_ServiceWindow(service, kept))
        return restarts^


def _add(a: UInt32, b: UInt32) -> UInt32:
    """`a` plus `b`, at most `UInt32.max`."""
    var sum = UInt64(a) + UInt64(b)
    if sum > UInt64(4294967295):
        return UInt32(4294967295)
    return UInt32(sum)


def summarize(seen: List[RunUnitRestarts], recent: UInt32) -> Optional[ServiceRestarts]:
    """The restarts of a service whose run units counted `seen`, `recent` of them in the last `RECENT_SECS` seconds as its
    caller counted them: `count` the units' counts summed, and the `last_result` and `exit_status` of the first unit whose
    result is not `success` (nor empty), else of the first unit; none when `seen` is empty. The window of a Mac's launchd
    jobs, which the daemon keeps in its state file, gives its counts here too."""
    if len(seen) == 0:
        return None
    var shown = 0
    for i in range(len(seen)):
        var result = seen[i].restarts.result
        if result != "" and result != "success":
            shown = i
            break
    var count = UInt32(0)
    for i in range(len(seen)):
        count = _add(count, seen[i].restarts.count)
    return Optional[ServiceRestarts](
        ServiceRestarts(
            count,
            recent,
            cut_text(seen[shown].restarts.result, MAX_LAST_RESULT),
            seen[shown].restarts.exit_status.copy(),
        )
    )


def _push(mut samples: List[_Sample], now: UInt64, count: UInt32) -> UInt32:
    """Adds the observation `count` at `now` to one unit's `samples`, and gives the unit's restarts within the window."""
    if len(samples) > 0:
        var last_count = samples[len(samples) - 1].count
        var last_at = samples[len(samples) - 1].at
        if count < last_count or now < last_at:
            samples.clear()
    samples.append(_Sample(now, count))
    while len(samples) > 0 and _past(samples[0].at, now):
        _ = samples.pop(0)
    if len(samples) > MAX_SAMPLES:
        _ = samples.pop(0)
    # The observation just added is at `now`, which is never past, so one stands at least.
    var first = samples[0].count
    if count > first:
        return count - first
    return 0


def _past(at: UInt64, now: UInt64) -> Bool:
    """Whether `at` plus `RECENT_SECS` (saturating) is before `now`."""
    var limit = UInt64(0xFFFFFFFFFFFFFFFF)
    if at <= limit - RECENT_SECS:
        limit = at + RECENT_SECS
    return limit < now
