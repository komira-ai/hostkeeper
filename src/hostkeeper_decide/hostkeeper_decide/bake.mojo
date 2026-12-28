# =============================================================================
# bake.mojo -- how many healthy beats a host has sent at the version it runs, and where each
# host was found.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/bake.rs: `Bake` with `after`, `counts`, and
# `Found`. The count is kept in memory per service and host, beside the heartbeats; a silence
# of `DOWN_AFTER` or more between two beats starts it again.
# =============================================================================

from hostkeeper_wire import HostId, Health, Heartbeat, Version

from hostkeeper_decide.consts import DOWN_AFTER, sat_sub
from hostkeeper_decide.ordered import SMap, pair_key, pair_second


def counts(beat: Heartbeat) -> Bool:
    """Whether `beat` counts toward a bake: healthy, not updating and not waiting for a promotion."""
    return beat.health == Health.HEALTHY and not beat.updating and not beat.promotion_pending


struct Bake(Copyable, Movable):
    """The beats a host has sent healthy in a row at one version."""

    var target: Version
    """The version the host ran in those beats."""
    var beats: Int
    """How many."""
    var at: Int
    """When the last of them came."""

    def __init__(out self, var target: Version, beats: Int, at: Int):
        self.target = target^
        self.beats = beats
        self.at = at

    @staticmethod
    def after(before: Optional[Bake], beat: Heartbeat, now: Int) -> Optional[Bake]:
        """The count after `beat`, which came at `now`, given the count before it: one more when the beat counts at
        the same version as before, one at a new version or after a silence of `DOWN_AFTER` or more, and none for any
        other beat."""
        if not counts(beat):
            return Optional[Bake]()
        var beats = 1
        if before:
            var b = before.value().copy()
            if b.target == beat.version and sat_sub(now, b.at) < DOWN_AFTER:
                beats = b.beats + 1
        return Optional[Bake](Bake(beat.version.copy(), beats, now))


struct Found(Copyable, Movable):
    """The version each host ran, per service, when the coordinator first heard it since it started, for the hosts it
    has not seen move since (settled there, at the same version in every beat after, and given no order)."""

    var _found: SMap[Version]
    """Keyed by `pair_key(service, host id)`."""

    def __init__(out self):
        self._found = SMap[Version]()

    def observe(mut self, service: String, id: HostId, beat: Heartbeat, first: Bool):
        """Notes `beat`, the host's word of `service`; `first` when the fleet kept no word of it before."""
        var key = pair_key(service, id.as_str())
        var settled = not beat.updating and not beat.promotion_pending and beat.health != Health.ABSENT
        if first and settled:
            self._found.put(key, beat.version.copy())
            return
        if not settled:
            _ = self._found.remove(key)
            return
        var held = self._found.get(key)
        if held and held.value() != beat.version:
            _ = self._found.remove(key)

    def forget(mut self, service: String, id: HostId):
        """Forgets the host and service: it was ordered, or the fleet forgot it."""
        _ = self._found.remove(pair_key(service, id.as_str()))

    def forget_host(mut self, id: HostId):
        """Forgets the host `id` for every service."""
        var keys = self._found.keys()
        for i in range(len(keys)):
            if pair_second(keys[i]) == id.as_str():
                _ = self._found.remove(keys[i])

    def at(self, service: String, id: HostId, version: Version) -> Bool:
        """Whether the host `id` was found settled at `version` of `service` and has not moved since."""
        var held = self._found.get(pair_key(service, id.as_str()))
        return Bool(held) and held.value() == version

