# =============================================================================
# ceiling.mojo -- the updater's ceiling on a `prepare` whose manifest bound is 0.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/ceiling.rs. A manifest may declare
# `prepare = 0` so that the hook's drain waits for the service's work to end
# however long it runs. A `prepare` that never returns would then keep the host
# `updating` for ever, and the coordinator would keep the service's rollout live,
# with every other service's rollout waiting behind it. So the runner gives such
# a `prepare` the bound `PREPARE_CEILING_SECS` (`Bounds::bound`): the dead-man
# stops it there, and the unit's own bound (`RuntimeMaxSec=`, and the launchd and
# OpenRC launchers' bounds) ends it if the dead-man is gone.
#
# A `prepare` of 0 that ended with no exit code at or after its ceiling was
# stopped by it, and the runner reads it as the hook's deferral with the reason
# `REASON_PREPARE_CEILING` (`read`): nothing of the release is at fault. As for any
# deferral of `prepare`, `rollback` runs next and undoes the drain, the update
# ends `Deferred` with that reason, and the coordinator offers the version again
# after its back-off. The service's running work is not cut: stopping the step
# ends the hook's wait, not the service. A `prepare` with a bound of its own keeps
# that bound, and is never read this way.
#
# Deviations from the Rust: `read` takes the order's `bounds.prepare_secs`, the
# one thing it reads of the order (so that this module does not import the
# runner's order, which imports it); the crate-private `PREPARE_CEILING` is the
# function `prepare_ceiling`.
# =============================================================================

from hostkeeper_hook import Outcome, Step

from hostkeeper_steps.launcher import Bound, StepExit

comptime PREPARE_CEILING_SECS: UInt64 = 3600
"""The ceiling on a `prepare` whose manifest bound is 0: an hour. It is the longest wait a hook can ask for between two runs
of a step (`MAX_RETRY_SECS` of the runner)."""

comptime REASON_PREPARE_CEILING = "prepare_ceiling"
"""The reason of the `Deferred` that ends an update whose `prepare` reached the ceiling."""


def prepare_ceiling() -> Bound:
    """`PREPARE_CEILING_SECS` as the bound of a step (`PREPARE_CEILING`)."""
    return Bound(False, PREPARE_CEILING_SECS)


def read(prepare_secs: UInt64, step: Step, var ended: StepExit, reached: Bool) -> StepExit:
    """What the runner reads of `ended`, the end of the step `step` of an order whose manifest bound of `prepare` is
    `prepare_secs`; `reached` says that the step ended at or after its deadline. A `prepare` whose manifest bound is 0 that
    ended there with no exit code reads as exit 75 with the reason `REASON_PREPARE_CEILING`; every other end reads as it
    is."""
    var ceiling = step == Step.PREPARE and prepare_secs == 0
    if ceiling and reached and not ended.code:
        return StepExit(
            Optional[Int](Outcome.DEFERRED.code()),
            Optional[String]('{"reason":"' + String(REASON_PREPARE_CEILING) + '"}'),
            List[String](),
        )
    return ended^
