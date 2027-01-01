# =============================================================================
# release_beat.mojo -- whether a heartbeat reports a failure that is the release's fault.
# =============================================================================
#
# The port of `is_release_failure_beat` of crates/hostkeeper-coordinator/src/reconcile.rs: the one function of that
# module the verdicts (verdicts.mojo) read. A heartbeat's last update is a release failure of `version` when it failed
# the update to `version`, the host does not run `version`, and it failed after the commit or at the release gate, and
# the hook did not blame the environment. A failure that says nothing about where it happened (an updater without
# phases) is not counted, nor is one before the commit, at the environment gate, or a halt. The rest of reconcile.rs
# (the plan of changes) is reconcile.mojo's.
#
# Differences from the Rust: none.
# =============================================================================

from hostkeeper_wire import Class, Heartbeat, Outcome, Phase, Version


def is_release_failure_beat(beat: Heartbeat, version: Version) -> Bool:
    """Whether `beat` reports that the update to `version` failed for the release's fault: it failed after the commit or
    at the release gate, the hook did not blame the environment, and the host does not run `version`."""
    if not beat.last_update:
        return False
    var last = beat.last_update.value().copy()
    if last.outcome != Outcome.FAILED or last.target != version or beat.version == version:
        return False
    if not last.phase:
        return False
    var phase = last.phase.value()
    if phase != Phase.AFTER_COMMIT and phase != Phase.GATE_RELEASE:
        return False
    if last.class_ and last.class_.value() == Class.ENVIRONMENT:
        return False
    return True
