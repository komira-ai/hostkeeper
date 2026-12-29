# =============================================================================
# beat.mojo -- what an observation puts in the heartbeat: the `Health` and the version of a `ServiceBeat`.
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/beat.rs. The hook's verdict is not an input: only what the daemon observed reaches
# the beat, so a hook that says ok while the service is down never makes a healthy beat (design section 8.5).
#
#   Observation                                   Health        Version
#   `absent`                                      ABSENT        empty
#   `unmonitored`, no `[health]`                  UNSPECIFIED   recorded
#   `unmonitored`, health `healthy`               HEALTHY       recorded
#   `unmonitored`, health `unhealthy`             UNHEALTHY     recorded
#   `stopped`, `transitioning`, `unobserved`      UNHEALTHY     recorded
#   `live`, version `mismatch`                    UNHEALTHY     recorded
#   `live`, health `unhealthy`                    UNHEALTHY     recorded
#   `live`, health `healthy`                      HEALTHY       recorded
#   `live`, no `[health]`, version not contradicted   HEALTHY   recorded
#
# `HEALTH_UNHEALTHY` reads "does not, or the daemon cannot tell"; the reason apart (`stopped`, `version_mismatch`,
# `unobserved`, ...) is `Observation.reason_token`, for the daemon's status. `HEALTH_UNSPECIFIED` never reaches the wire: the
# daemon's heartbeat sends an `unmonitored` service with no `[health]` (a configuration package) as `HEALTH_HEALTHY`.
#
# Deviations from the Rust: the generated enum is `Health(Health.HEALTH_...)`; the pair is a `Tuple`.
# =============================================================================

from hostkeeper_proto.agent import Health

from hostkeeper_observe.observe import HealthView, Observation, ServiceState, VersionView


def beat_health(observation: Observation) -> Tuple[Health, Optional[String]]:
    """The `Health` of the beat, and its version (none for an empty one)."""
    var kind = observation.state.kind
    if kind == ServiceState.ABSENT:
        return (Health(Health.HEALTH_ABSENT), Optional[String]())
    var health = Health(Health.HEALTH_HEALTHY)
    if kind == ServiceState.UNMONITORED:
        if observation.health.kind == HealthView.HEALTHY:
            health = Health(Health.HEALTH_HEALTHY)
        elif observation.health.kind == HealthView.UNHEALTHY:
            health = Health(Health.HEALTH_UNHEALTHY)
        else:
            health = Health(Health.HEALTH_UNSPECIFIED)
    elif kind == ServiceState.LIVE:
        if observation.version.kind == VersionView.MISMATCH or observation.health.kind == HealthView.UNHEALTHY:
            health = Health(Health.HEALTH_UNHEALTHY)
    else:
        health = Health(Health.HEALTH_UNHEALTHY)
    return (health, observation.recorded.copy())
