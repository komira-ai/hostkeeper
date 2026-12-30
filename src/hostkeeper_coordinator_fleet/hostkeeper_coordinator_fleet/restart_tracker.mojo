# =============================================================================
# restart_tracker.mojo -- the windows and counts of the readiness restarts.
# =============================================================================
#
# The port of `Due`, `Watch` and `Tracker` of crates/hostkeeper-coordinator/src/readiness_restart.rs
# (docs/design/host-updates.md, section 3.9), and of the audit actions of the module. A service is unready in a heartbeat when
# it is `unhealthy` for the reason `status_non_2xx` or `unreachable`; once it has been unready in every heartbeat for the
# seconds of its manifest's policy, and fewer than its restarts an hour were ordered, a restart is due. The window starts at
# the first heartbeat that sees the service unready, and again at a restart and after a silence of the host of
# `DOWN_AFTER` or more between two heartbeats; the restarts of the last hour are kept through a reset and a silence, as the cap
# counts them. With the restarts of the hour used up the cap is due once, and a restart is due again once the oldest is an hour
# old. The counts are kept in memory only: a restart of the coordinator forgets them.
#
# Differences from the Rust: times are whole seconds; the tracker's maps are `SMap`s keyed by `pair_key(host id, service)`; the
# decision of a heartbeat (`readiness_restarts`) is readiness_restart.mojo's.
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_decide.consts import DOWN_AFTER, sat_sub
from hostkeeper_decide.ordered import SMap, pair_first, pair_key, pair_second

comptime ACTION: StaticString = "readiness_restart"
"""The audit action of a restart the coordinator ordered."""

comptime ACTION_CAPPED: StaticString = "readiness_restart_capped"
"""The audit action of the restarts of an hour used up."""

comptime ACTION_FAILED: StaticString = "readiness_restart_failed"
"""The audit action of a restart the host did not do."""

comptime HOUR: Int = 3600
"""The hour the restarts of a service on a host are counted over."""


struct Due(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What the tracker says of a service of a host at a heartbeat."""

    comptime WAIT: Int = 0
    """Nothing yet: the window is not over, or the cap was said already."""
    comptime RESTART: Int = 1
    """A restart is due: `secs` the service has been unready, and `nth` the number of this restart in the hour."""
    comptime CAPPED: Int = 2
    """The cap is reached and not yet said: `secs` the service has been unready."""

    var kind: Int
    var secs: Int
    var nth: Int

    def __init__(out self, kind: Int, secs: Int, nth: Int):
        self.kind = kind
        self.secs = secs
        self.nth = nth

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.secs == other.secs and self.nth == other.nth

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.WAIT:
            writer.write("Wait")
        elif self.kind == Self.RESTART:
            writer.write("Restart { secs: ", self.secs, ", nth: ", self.nth, " }")
        else:
            writer.write("Capped { secs: ", self.secs, " }")


struct Watch(Copyable, Movable):
    """The window of one service on one host."""

    var since: Optional[Int]
    """When the coordinator first saw the service unready in the window that is open."""
    var last: Optional[Int]
    """When the service was last seen unready: a silence of the host past `DOWN_AFTER` since ends the window that is open."""
    var restarts: List[Int]
    """When restarts were ordered, oldest first, not older than an hour at the last look."""
    var capped: Bool
    """Whether the cap was said in this episode."""

    def __init__(out self):
        self.since = Optional[Int]()
        self.last = Optional[Int]()
        self.restarts = List[Int]()
        self.capped = False


def _within_hour(restarts: List[Int], now: Int) -> List[Int]:
    var out = List[Int]()
    for i in range(len(restarts)):
        if sat_sub(now, restarts[i]) < HOUR:
            out.append(restarts[i])
    return out^


struct RestartTracker(Copyable, Movable):
    """The readiness restarts of the fleet: per host and service, the window, the restarts of the last hour and whether the
    cap was said. Kept in memory only."""

    var _watched: SMap[Watch]

    def __init__(out self):
        self._watched = SMap[Watch]()

    def is_watching(self, id: HostId, service: String) -> Bool:
        """Whether the tracker keeps a window or a restart of the service of the host `id`."""
        return self._watched.contains(pair_key(id.as_str(), service))

    def reset(mut self, id: HostId, service: String, now: Int):
        """Ends the window of the host `id` and `service` at `now`: the service is not unready. The restarts of the last
        hour are kept, as the cap counts them."""
        var key = pair_key(id.as_str(), service)
        var found = self._watched.get(key)
        if not found:
            return
        var watch = found.take()
        watch.since = Optional[Int]()
        watch.capped = False
        watch.restarts = _within_hour(watch.restarts, now)
        if len(watch.restarts) == 0:
            _ = self._watched.remove(key)
        else:
            self._watched.put(key, watch^)

    def reset_unlisted(mut self, id: HostId, listed: List[String], now: Int):
        """Ends the window of every service of the host `id` that is not in `listed`."""
        var gone = List[String]()
        for key in self._watched.keys():
            if pair_first(key) != id.as_str():
                continue
            var named = False
            for i in range(len(listed)):
                if listed[i] == pair_second(key):
                    named = True
            if not named:
                gone.append(pair_second(key))
        for i in range(len(gone)):
            self.reset(id, gone[i], now)

    def observe(mut self, id: HostId, service: String, now: Int, after: Int, max: Int) -> Due:
        """Notes that the service of the host `id` is unready at `now`, for a policy of `after` seconds and at most `max`
        restarts an hour, and answers what is due. The window starts again when the host was silent for `DOWN_AFTER` or more
        since the last look."""
        var key = pair_key(id.as_str(), service)
        var found = self._watched.get(key)
        var watch = Watch()
        if found:
            watch = found.take()
        watch.restarts = _within_hour(watch.restarts, now)
        if watch.last and sat_sub(now, watch.last.value()) >= DOWN_AFTER:
            watch.since = Optional[Int]()
            watch.capped = False
        watch.last = Optional[Int](now)
        if not watch.since:
            watch.since = Optional[Int](now)
        var secs = sat_sub(now, watch.since.value())
        var used = len(watch.restarts)
        var capped = watch.capped
        self._watched.put(key, watch^)
        if secs < after:
            return Due(Due.WAIT, 0, 0)
        if used < max:
            return Due(Due.RESTART, secs, used + 1)
        if capped:
            return Due(Due.WAIT, 0, 0)
        return Due(Due.CAPPED, secs, 0)

    def restarted(mut self, id: HostId, service: String, now: Int):
        """Notes that the restart of the service of the host `id` was audited at `now`: the window starts again."""
        var key = pair_key(id.as_str(), service)
        var found = self._watched.get(key)
        var watch = Watch()
        if found:
            watch = found.take()
        watch.restarts.append(now)
        watch.since = Optional[Int](now)
        watch.capped = False
        self._watched.put(key, watch^)

    def said_capped(mut self, id: HostId, service: String):
        """Notes that the cap of the service of the host `id` was audited."""
        var key = pair_key(id.as_str(), service)
        var found = self._watched.get(key)
        var watch = Watch()
        if found:
            watch = found.take()
        watch.capped = True
        self._watched.put(key, watch^)
