# =============================================================================
# test_pacing.mojo -- the loop: one line per change of state, one sleep of
# `RETRY_SECS` on the monotonic clock after every step, the enrollment it
# reports after each step, and what it notes for the heartbeat (`RenewalState`).
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/pacing.rs (5 tests) and
# renewal_state.rs (3 tests), under the Rust names. The Rust loop takes three
# closures; here `ScriptedHooks` (in `fakes`) runs the steps and makes the changes
# to the world a test names, before the step it names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enroll.testcerts import T0, WEEK

from hostkeeper_enroll.enroller_types import (
    EnrollError,
    Enrollment,
    NOT_ENROLLED,
    Outcome,
    RETRY_SECS,
)
from hostkeeper_enroll.fakes import Action, HOST, ScriptedHooks, World, WorldEnroller, write_text
from hostkeeper_enroll.fakes_coordinator import csr_spki
from hostkeeper_enroll.renewal import Renewal, RenewalState
from hostkeeper_enroll.wire import HostId, RequestId


def _run(world: World, mut enroller: WorldEnroller, steps: Int, var actions: List[Action]) raises -> ScriptedHooks:
    """Runs the loop of `enroller` for `steps` steps, making `actions` before the steps they name, and returns the hooks
    with everything the loop reported; raises when an action could not be made."""
    var renewal = RenewalState()
    var hooks = ScriptedHooks(world, steps, actions^, renewal.copy())
    enroller.run_loop(hooks, renewal)
    hooks.check()
    return hooks^


def _sleeps(n: Int) -> List[UInt64]:
    """`n` sleeps of `RETRY_SECS`."""
    var out = List[UInt64]()
    for _ in range(n):
        out.append(RETRY_SECS)
    return out^


def _is(end: Optional[UInt64], value: UInt64) -> Bool:
    return Bool(end) and end.value() == value


def _enrolled_at(not_after: UInt64) raises -> Enrollment:
    return Enrollment.enrolled(HostId.new(String(HOST)).value(), not_after)


# Proves three steps report three enrollments, each beside its own step: pending with the key the first step posted, and
# enrolled once the step after the approval stored the certificate. Catches an enrollment not reported after a step,
# reported before the step it follows, or reported once for several steps, and a step reported with what another step came
# to.
def test_the_loop_reports_the_enrollment_after_each_step() raises:
    var world = World.new("pacing-seen")
    var enroller = world.open()
    var actions = List[Action]()
    actions.append(Action(2, Action.APPROVE, String(HOST)))
    var hooks = _run(world, enroller, 3, actions^)
    var posted = world.coordinator.enrolls()[0].copy()
    var key = RequestId.of_spki(Span(csr_spki(Span(posted.csr_der))))
    assert_equal(len(hooks.enrollments), 3)
    assert_true(hooks.enrollments[0] == Enrollment.pending(key))
    assert_true(hooks.enrollments[1] == Enrollment.pending(key))
    assert_true(hooks.enrollments[2] == _enrolled_at(T0 + WEEK))
    assert_equal(hooks.results[0].outcome.value().kind, Outcome.PENDING)
    assert_equal(hooks.results[1].outcome.value().kind, Outcome.PENDING)
    assert_equal(hooks.results[2].outcome.value().kind, Outcome.ENROLLED)
    assert_true(world.sleeps() == _sleeps(3))


# Proves 50 steps of an unenrolled daemon log one line and sleep 5 seconds each, post once and poll twice a step. Catches a
# log line per retry, and a retry without a sleep or with a sleep of zero: the loop must neither flood the journal nor spin.
def test_an_unenrolled_daemon_logs_once_and_retries_without_spinning() raises:
    var world = World.new("pacing")
    var enroller = world.open()
    var hooks = _run(world, enroller, 50, List[Action]())
    assert_true(hooks.lines == [String(NOT_ENROLLED)])
    assert_equal(NOT_ENROLLED, "not enrolled; waiting for approval")
    assert_true(RETRY_SECS != 0)
    assert_true(world.sleeps() == _sleeps(50))
    assert_equal(len(world.coordinator.enrolls()), 1, "posted once")
    assert_equal(len(world.coordinator.polls()), 100, "two polls a step")


# Proves a denial is logged as an error once and the steps after it are paced as before. Catches a denial taken for
# success, or polled again without the pacing.
def test_a_denied_request_is_not_retried_faster_than_the_pacing() raises:
    var world = World.new("denied")
    var enroller = world.open()
    var actions = List[Action]()
    actions.append(Action(1, Action.DENY, "operator_denied"))
    var hooks = _run(world, enroller, 4, actions^)
    assert_true(hooks.lines == [String(NOT_ENROLLED), "enrollment denied: operator_denied"])
    assert_true(world.sleeps() == _sleeps(4))
    assert_false(Bool(world.current()))
    assert_equal(len(world.coordinator.polls()), 8)


# Proves the lines follow the host from pending to enrolled, renewed, a coordinator that cannot be reached (logged once for
# two steps), and renewed again. Catches a change of state that is not logged, or a quiet step that logs.
def test_the_loop_logs_each_change_once() raises:
    var world = World.new("changes")
    var enroller = world.open()
    var actions = List[Action]()
    actions.append(Action(1, Action.APPROVE, String(HOST)))
    actions.append(Action(3, Action.SET_NOW, String(), T0 + WEEK // 2))
    # The next renewal is due, and the coordinator is down for two steps.
    actions.append(Action(5, Action.SET_NOW, String(), T0 + WEEK))
    actions.append(Action(5, Action.DOWN, "connection refused"))
    actions.append(Action(7, Action.UP))
    var hooks = _run(world, enroller, 8, actions^)
    var expected: List[String] = [
        String(NOT_ENROLLED),
        "enrolled as host:web-1 (generation 1)",
        "renewed the certificate of host:web-1 (generation 2)",
        "the coordinator could not be reached: connection refused",
        "renewed the certificate of host:web-1 (generation 3)",
    ]
    assert_true(hooks.lines == expected)
    assert_true(world.sleeps() == _sleeps(8))


# Proves a wait for approval of 300 steps keeps one line, one sleep each, one post, and a fresh nonce for every signed
# poll. Catches a wait for approval that cannot outlast a few hundred steps.
def test_a_long_wait_for_approval_keeps_its_pacing_and_fresh_nonces() raises:
    var world = World.new("long-wait")
    var enroller = world.open()
    var hooks = _run(world, enroller, 300, List[Action]())
    assert_true(hooks.lines == [String(NOT_ENROLLED)])
    assert_true(world.sleeps() == _sleeps(300))
    assert_equal(len(world.coordinator.enrolls()), 1)
    var nonces = List[List[UInt8]]()
    var polls = world.coordinator.polls()
    for i in range(len(polls)):
        if len(polls[i].signature) > 0:
            nonces.append(polls[i].nonce.copy())
    assert_equal(len(nonces), 300)
    for i in range(len(nonces)):
        for j in range(i + 1, len(nonces)):
            assert_true(nonces[i] != nonces[j], "a nonce was used twice")


# Proves the state notes the end of each certificate and the error of each step: the host waits, is enrolled, renews, is
# refused a renewal (the error, and the old end), and renews again (no error, the new end). Catches an error that is not
# noted, a noted error that a later success does not clear, and a failed renewal that loses or moves the end of the
# certificate the host still holds.
def test_a_failed_renewal_keeps_the_old_end_with_its_error_and_a_success_clears_it() raises:
    var world = World.new("renewal-state")
    var enroller = world.open()
    var actions = List[Action]()
    actions.append(Action(1, Action.APPROVE, String(HOST)))
    actions.append(Action(2, Action.SET_NOW, String(), T0 + WEEK // 2))
    actions.append(Action(3, Action.SET_NOW, String(), T0 + WEEK))
    actions.append(Action(3, Action.REFUSE_RENEWAL, "host_excluded"))
    actions.append(Action(4, Action.ALLOW_RENEWAL))
    var hooks = _run(world, enroller, 5, actions^)
    var first = hooks.enrollments[1].not_after
    var second = hooks.enrollments[2].not_after
    var third = hooks.enrollments[4].not_after
    assert_equal(first, T0 + WEEK)
    assert_true(first < second and second < third)
    assert_false(Bool(hooks.noted[0].not_after))
    assert_true(_is(hooks.noted[1].not_after, first))
    assert_true(_is(hooks.noted[2].not_after, second))
    assert_true(_is(hooks.noted[3].not_after, second))
    assert_true(_is(hooks.noted[4].not_after, third))
    assert_equal(hooks.enrollments[3].not_after, second, "the refusal stored nothing")
    for i in range(5):
        if i == 3:
            assert_equal(hooks.noted[i].last_error.value(), "renewal refused: host_excluded")
        else:
            assert_false(Bool(hooks.noted[i].last_error))


# Proves a step that cannot read the pki directory notes its error and keeps the end noted before. Catches an unreadable
# pki directory read as a host with no certificate.
def test_a_step_that_cannot_read_the_pki_directory_keeps_the_end_noted_before() raises:
    var world = World.new("renewal-state-corrupt")
    var enroller = world.open()
    var actions = List[Action]()
    actions.append(Action(1, Action.APPROVE, String(HOST)))
    actions.append(Action(2, Action.CORRUPT_FILE, world.pki() + "/gen-1/cert.pem"))
    var hooks = _run(world, enroller, 3, actions^)
    assert_true(
        hooks.noted[2]
        == Renewal(
            Optional[UInt64](T0 + WEEK),
            Optional[String]("the pki directory's generation 1 is not a certificate and key of this host"),
        )
    )
    assert_equal(hooks.enrollments[2].kind, Enrollment.UNREADABLE)


# Proves the state starts empty, and an error noted before any step sets the error alone, for every copy of the handle.
# Catches a state that starts with something in it, and an error noted before any step (the enroller could not be opened)
# that moves the end of the certificate.
def test_the_state_starts_empty_and_an_error_before_any_step_sets_the_error_alone() raises:
    var world = World.new("renewal-state-failed")
    var enroller = world.enrolled()
    var renewal = RenewalState()
    assert_true(renewal.get() == Renewal())
    var hooks = ScriptedHooks(world, 1, List[Action](), renewal.copy())
    enroller.run_loop(hooks, renewal)
    var shared = renewal.copy()
    shared.failed("the pki directory is locked")
    assert_true(
        renewal.get()
        == Renewal(Optional[UInt64](T0 + WEEK), Optional[String]("the pki directory is locked")),
        "a clone shares the state",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
