# =============================================================================
# mac_runs.mojo -- the `runs` ring of a Mac: the recent counts of the launchd jobs of each managed service, kept in the daemon's
# health state file, from which the heartbeat's `ServiceBeat.restarts` of a Mac's service is made.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac_runs.rs (docs/host-health-alerts.md sections 4.1, 4.2 and 5.1), so the
# coordinator's `service_crash_loop` sees a Mac's job that keeps dying as it sees a Linux unit's.
#
# launchd keeps no restart counter as systemd does; what it prints of a job is `runs`, the times it spawned the job since it was
# loaded, which the observer reads as the job's restarts (its `runs` less the first). The ring keeps, per service and job, the
# counts at which that count changed and when, in Unix seconds:
#   * A sample is kept only when the count differs from the last one kept, so the state file is written when a job restarts and
#     not at every heartbeat. The first observation of a job is its first sample.
#   * The recent restarts of a job are its count now less the count of its oldest sample still needed: the newest sample at or
#     before `RECENT_SECS` ago (the count when the window began), else the oldest one (the job's first observation, which counts
#     none). So a restart more than ten minutes old is never counted, and the first observation of a job counts none.
#   * A count that fell (a `bootout` and `bootstrap` start launchd's count again, as loading a changed plist does), or a time
#     before the last sample's, starts the job's samples again: a deploy is not counted as a crash, and a clock stepped back
#     counts nothing.
#   * At most `MAX_RUN_SAMPLES` samples of a job are kept, the oldest dropped first. A job that leaves the service's run set, and
#     a service observed with no counts, are forgotten.
# The service's `count`, `last_result` and `exit_status` are made as on Linux (`hostkeeper_observe.restarts.summarize`). Because
# the ring is in the state file, a restart of the daemon (its own crash or update) keeps the window.
#
# Deviations from the Rust:
#   * `record` is a function over the `RunsRing` of `health_state` (the Rust method), which returns the restarts and whether to
#     write in a `Recorded`. The maps of the ring are lists in the byte order of their keys.
#   * The ring's JSON is `health_state`'s, as it was before this module.
#
# Not ported: none.
# =============================================================================

from hostkeeper_observe.observe import RunUnitRestarts
from hostkeeper_observe.restarts import RECENT_SECS as _OBSERVE_RECENT_SECS, summarize
from hostkeeper_proto.host_health import ServiceRestarts

from hostkeeper_daemon_health.health_state import RunJob, RunSample, RunService, RunsRing

comptime RECENT_SECS: UInt64 = _OBSERVE_RECENT_SECS
"""The window of recent restarts, in seconds: ten minutes."""

comptime MAX_RUN_SAMPLES: Int = 64
"""The most samples of one job the ring keeps."""


struct Recorded(Movable):
    """What `record` gives."""

    var restarts: Optional[ServiceRestarts]
    """The service's restarts; none when `seen` was empty."""
    var changed: Bool
    """Whether the ring kept a sample it did not hold before, or forgot a job: the state file is to be written."""

    def __init__(out self, var restarts: Optional[ServiceRestarts], changed: Bool):
        self.restarts = restarts^
        self.changed = changed


def _push(mut samples: List[RunSample], now: UInt64, count: UInt32) -> Tuple[UInt32, Bool]:
    """Adds the count `count` at `now` to one job's `samples`: the job's restarts within the window, and whether a sample was
    kept."""
    var again = len(samples) == 0
    var differs = False
    if len(samples) > 0:
        var last = samples[len(samples) - 1].copy()
        again = count < last.count or now < last.at
        differs = last.count != count
    if again:
        samples.clear()
    var pushed = again or differs
    if pushed:
        samples.append(RunSample(now, count))
    var start = UInt64(0)
    if now > RECENT_SECS:
        start = now - RECENT_SECS
    while len(samples) > 1 and samples[1].at <= start:
        _ = samples.pop(0)
    if len(samples) > MAX_RUN_SAMPLES:
        _ = samples.pop(0)
    var base = count
    if len(samples) > 0:
        base = samples[0].count
    var rise = UInt32(0)
    if count > base:
        rise = count - base
    return (rise, pushed)


def _take(mut jobs: List[RunJob], name: String) -> List[RunSample]:
    """The samples of the job `name`, taken out of `jobs`; none when it holds none."""
    for i in range(len(jobs)):
        if jobs[i].name == name:
            var samples = jobs[i].samples.copy()
            _ = jobs.pop(i)
            return samples^
    return List[RunSample]()


def _insert_job(mut jobs: List[RunJob], var job: RunJob):
    """`job` in `jobs`, in the byte order of the names, in place of one of its name."""
    for i in range(len(jobs)):
        if jobs[i].name == job.name:
            jobs[i] = job^
            return
    var at = len(jobs)
    for i in range(len(jobs)):
        if job.name < jobs[i].name:
            at = i
            break
    jobs.insert(at, job^)


def record(mut ring: RunsRing, service: String, seen: List[RunUnitRestarts], now_unix: UInt64) -> Recorded:
    """The restarts of `service`, whose jobs counted `seen` at `now_unix`, with the ring moved on to them; and whether the ring
    kept a sample it did not hold before, or forgot a job, so that the state file is to be written. None when `seen` is empty,
    and the service is forgotten."""
    var before = List[RunJob]()
    for i in range(len(ring.services)):
        if ring.services[i].name == service:
            before = ring.services[i].jobs.copy()
            _ = ring.services.pop(i)
            break
    var kept = List[RunJob]()
    var recent = UInt32(0)
    var changed = False
    for i in range(len(seen)):
        var samples = _take(before, seen[i].unit)
        var pushed = _push(samples, now_unix, seen[i].restarts.count)
        var sum = UInt64(recent) + UInt64(pushed[0])
        recent = UInt32(sum) if sum <= UInt64(UInt32.max) else UInt32.max
        changed = changed or pushed[1]
        _insert_job(kept, RunJob(seen[i].unit, samples^))
    changed = changed or len(before) > 0
    var restarts = summarize(seen, recent)
    if restarts:
        var at = len(ring.services)
        for i in range(len(ring.services)):
            if service < ring.services[i].name:
                at = i
                break
        ring.services.insert(at, RunService(service, kept^))
    return Recorded(restarts^, changed)
