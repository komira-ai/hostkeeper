# =============================================================================
# test_release_beat.mojo -- which heartbeats report a failure that is the release's fault.
# =============================================================================
#
# New behaviour tests of `is_release_failure_beat` of crates/hostkeeper-coordinator/src/reconcile.rs, which the Rust crate
# tests through the reconcile's plan (rollback_tests.rs, verdict_acks_tests.rs). The plan itself is reconcile.mojo's
# (test_rollback.mojo).
# =============================================================================

from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_wire import Class, Heartbeat, Outcome, Phase, UpdateResult

from hostkeeper_decide.testing import beat, version

from hostkeeper_coordinator_fleet.release_beat import is_release_failure_beat


def _failed(phase: Optional[Phase], class_: Optional[Class]) raises -> Heartbeat:
    """A host that runs 1.0 and failed the update to 2.0 in `phase`, blamed on `class_`."""
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.phase = phase.copy()
    report.class_ = class_.copy()
    var b = beat("1.0")
    b.last_update = Optional[UpdateResult](report^)
    return b^


# Proves: a failure after the commit or at the release gate of the version asked about, of a host that does not run it,
# is the release's fault, whether the hook blamed the release or said nothing of the class.
# Catches: a release failure that is not counted, and so never rolls back.
def test_a_failure_after_the_commit_or_at_the_release_gate_is_the_releases() raises:
    """A failure after the commit or at the release gate is the release's."""
    var after = _failed(Optional[Phase](Phase.AFTER_COMMIT), Optional[Class]())
    assert_true(is_release_failure_beat(after, version("2.0")))
    var gate = _failed(Optional[Phase](Phase.GATE_RELEASE), Optional[Class](Class.RELEASE))
    assert_true(is_release_failure_beat(gate, version("2.0")))


# Proves: a failure that says nothing of where it happened, one before the commit, and one the hook blamed on the
# environment are not the release's fault.
# Catches: a failure of the network or of a full disk counted against a release and rolled back for it.
def test_a_failure_with_no_phase_before_the_commit_or_of_the_environment_is_not() raises:
    """A failure with no phase, before the commit or of the environment is not the release's."""
    var version2 = version("2.0")
    assert_false(is_release_failure_beat(_failed(Optional[Phase](), Optional[Class]()), version2))
    assert_false(is_release_failure_beat(_failed(Optional[Phase](Phase.BEFORE_COMMIT), Optional[Class]()), version2))
    assert_false(
        is_release_failure_beat(
            _failed(Optional[Phase](Phase.AFTER_COMMIT), Optional[Class](Class.ENVIRONMENT)), version2
        )
    )


# Proves: no report, a success, a failure of another version, and a host that runs the version it failed are not release
# failures of that version.
# Catches: a verdict counted for a version it is not about, and a halted host (it runs the version it failed) counted as a
# failure the plan rolls back for.
def test_only_a_failure_of_the_version_a_host_does_not_run_counts() raises:
    """Only a failure of the version a host does not run counts."""
    var version2 = version("2.0")
    assert_false(is_release_failure_beat(beat("1.0"), version2))
    var done = beat("1.0")
    done.last_update = Optional[UpdateResult](UpdateResult(version("2.0"), Outcome.SUCCEEDED))
    assert_false(is_release_failure_beat(done, version2))
    var after = _failed(Optional[Phase](Phase.AFTER_COMMIT), Optional[Class]())
    assert_false(is_release_failure_beat(after, version("3.0")))
    var running = _failed(Optional[Phase](Phase.AFTER_COMMIT), Optional[Class]())
    running.version = version("2.0")
    assert_false(is_release_failure_beat(running, version2))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
