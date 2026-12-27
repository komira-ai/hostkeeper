# =============================================================================
# defer.mojo -- deferrals: an update a host declined for a reason about its moment.
# =============================================================================
#
# The port of `Defers` of crates/hostkeeper-coordinator/src/defer.rs (`DeferBackoff` is in
# settings.mojo). A host that says it declined an update to a version is left alone for a wait
# that grows with each episode of one version. `observe` notes a beat; `until` says when the
# wait of one host and service ends; `streak` says how many episodes in a row gave one reason.
# The episodes are kept in memory only.
# =============================================================================

from hostkeeper_wire import DeferredReport, HostId, Heartbeat, Token, Version

from hostkeeper_decide.consts import INSTALLER_NOT_LISTED, sat_add
from hostkeeper_decide.ordered import SMap, pair_key
from hostkeeper_decide.settings import DeferBackoff


struct Defer(Copyable, Movable):
    """One host's open deferral of one service."""

    var target: Version
    """The version the host declined."""
    var opened: Int
    """When the current episode opened."""
    var episodes: Int
    """How many episodes of this target the host has had."""
    var retry_after_secs: Int
    """What the host asked for in the report that opened the episode."""
    var reason: Token
    """The reason of the last episode."""
    var streak: Int
    """How many episodes in a row gave that reason."""

    def __init__(
        out self,
        var target: Version,
        opened: Int,
        episodes: Int,
        retry_after_secs: Int,
        var reason: Token,
        streak: Int,
    ):
        self.target = target^
        self.opened = opened
        self.episodes = episodes
        self.retry_after_secs = retry_after_secs
        self.reason = reason^
        self.streak = streak

    @staticmethod
    def first(report: DeferredReport, now: Int) -> Self:
        """The first episode of the report `report`, which came at `now`."""
        return Self(
            report.target.copy(),
            now,
            1,
            _secs(report.retry_after_secs),
            report.reason.copy(),
            1,
        )


def _secs(value: UInt64) -> Int:
    """A number of seconds a host asked for, as an `Int`: one past `Int.MAX` is `Int.MAX`."""
    if value > UInt64(Int.MAX):
        return Int.MAX
    return Int(value)


struct Streak(Copyable, Movable):
    """The reason a host and service declined a version for, and how many episodes in a row gave it."""

    var reason: Token
    """The reason."""
    var episodes: Int
    """How many episodes in a row."""

    def __init__(out self, var reason: Token, episodes: Int):
        self.reason = reason^
        self.episodes = episodes


struct Defers(Copyable, Movable):
    """The open deferrals, by host and service."""

    var _open: SMap[Defer]
    """Keyed by `pair_key(host id, service)`."""

    def __init__(out self):
        self._open = SMap[Defer]()

    def observe(mut self, id: HostId, service: String, beat: Heartbeat, ordered: Bool, now: Int):
        """Notes the heartbeat `beat` of the host and service at `now`. `ordered` is true when the beat's deferral
        ended an order the coordinator had given: a new episode. A host that is updating is no longer deferring; a
        deferral of the reason `INSTALLER_NOT_LISTED` opens no wait."""
        var key = pair_key(id.as_str(), service)
        if beat.updating:
            _ = self._open.remove(key)
            return
        if not beat.deferred:
            return
        var report = beat.deferred.value().copy()
        if report.reason.as_str() == String(INSTALLER_NOT_LISTED):
            _ = self._open.remove(key)
            return
        var at = self._open.find(key)
        if at >= 0:
            var open = self._open.value_at(at)
            if open.target == report.target:
                var same = open.reason == report.reason
                if ordered:
                    open.episodes += 1
                    open.opened = now
                    open.retry_after_secs = _secs(report.retry_after_secs)
                    if same:
                        open.streak += 1
                    else:
                        open.streak = 1
                elif not same:
                    open.streak = 1
                open.reason = report.reason.copy()
                self._open.set_at(at, open^)
                return
        self._open.put(key, Defer.first(report, now))

    def streak(self, id: HostId, service: String, target: Version) -> Optional[Streak]:
        """The reason the host and service declined `target` for, and how many episodes in a row gave it, if it
        declined `target`."""
        var held = self._open.get(pair_key(id.as_str(), service))
        if not held:
            return Optional[Streak]()
        var open = held.value().copy()
        if open.target != target:
            return Optional[Streak]()
        return Optional[Streak](Streak(open.reason.copy(), open.streak))

    def until(self, id: HostId, service: String, target: Version, backoff: DeferBackoff) -> Optional[Int]:
        """When the wait of the host and service ends, if it declined `target`."""
        var held = self._open.get(pair_key(id.as_str(), service))
        if not held:
            return Optional[Int]()
        var open = held.value().copy()
        if open.target != target:
            return Optional[Int]()
        return Optional[Int](sat_add(open.opened, backoff.wait(open.episodes, open.retry_after_secs)))
