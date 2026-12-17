# =============================================================================
# readiness.mojo -- the readiness restart policy of a manifest.
# =============================================================================
#
# The port of crates/hostkeeper-release/src/readiness.rs: the rules of
# `Manifest.readiness` and the policy the coordinator acts on, with the default
# applied.
# =============================================================================

from hostkeeper_proto.release import Manifest

from hostkeeper_release.manifest_error import ManifestError

comptime MIN_RESTART_AFTER_SECS: UInt64 = 60
"""The shortest `restart_after_secs`."""
comptime MAX_RESTART_AFTER_SECS: UInt64 = 3600
"""The longest `restart_after_secs`."""
comptime MIN_RESTARTS_PER_HOUR: UInt32 = 1
"""The fewest `max_restarts_per_hour` that may be given."""
comptime MAX_RESTARTS_PER_HOUR: UInt32 = 12
"""The most `max_restarts_per_hour`."""
comptime DEFAULT_RESTARTS_PER_HOUR: UInt32 = 3
"""The `max_restarts_per_hour` of a readiness that leaves it out."""


@fieldwise_init
struct ReadinessPolicy(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a manifest's `readiness` asks, with the default applied."""

    var restart_after_secs: UInt64
    """Seconds the service must be seen running and not ready before a restart is ordered; never 0."""
    var max_per_hour: UInt32
    """The most restarts ordered in any hour; never 0."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.restart_after_secs == other.restart_after_secs
            and self.max_per_hour == other.max_per_hour
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def check_readiness(manifest: Manifest) raises ManifestError:
    """The rules of `readiness`: absent passes; present needs a `health_url`, a `restart_after_secs` of 60 to 3600 and,
    when given, a `max_restarts_per_hour` of 1 to 12.
    """
    if not manifest.readiness:
        return
    if not manifest.health_url:
        raise ManifestError.readiness_without_health_url()
    var after = manifest.readiness.value().restart_after_secs
    if after < MIN_RESTART_AFTER_SECS or after > MAX_RESTART_AFTER_SECS:
        raise ManifestError.readiness_restart_after(after)
    if manifest.readiness.value().max_restarts_per_hour:
        var most = manifest.readiness.value().max_restarts_per_hour.value()
        if most < MIN_RESTARTS_PER_HOUR or most > MAX_RESTARTS_PER_HOUR:
            raise ManifestError.readiness_max_restarts(most)


def readiness_of(manifest: Manifest) -> Optional[ReadinessPolicy]:
    """The policy of `manifest`'s `readiness`, with 3 restarts an hour when it gives none. Empty when the manifest has
    no `readiness`, or when its `restart_after_secs` or `max_restarts_per_hour` is 0, which `check_manifest` refuses.
    """
    if not manifest.readiness:
        return None
    var after = manifest.readiness.value().restart_after_secs
    if after == 0:
        return None
    var most = DEFAULT_RESTARTS_PER_HOUR
    if manifest.readiness.value().max_restarts_per_hour:
        most = manifest.readiness.value().max_restarts_per_hour.value()
    if most == 0:
        return None
    return Optional[ReadinessPolicy](ReadinessPolicy(after, most))
