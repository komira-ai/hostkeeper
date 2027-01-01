# =============================================================================
# test_prerequisite_values.mojo -- the host prerequisites as the loop carries them: the set pushed, the refusal, the state of each
# prerequisite, the report and the sink that takes them.
# =============================================================================
#
# New in the Mojo port: the Rust crate has no test of these plain values of its own (its tests are the loop's); the wire names of
# the six statuses are asserted here because `proto_map` will map them by name.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.prerequisites import (
    MAX_PREREQUISITE_REASON,
    MAX_PREREQUISITE_VERSION,
    PrerequisiteState,
    PrerequisiteStatus,
    PrerequisitesRefusal,
    PrerequisitesReport,
    PrerequisitesSink,
    PushedPrerequisites,
)


# Proves each of the six statuses has the wire's name `PREREQUISITE_STATUS_` and its name in capitals, and the bounds the coordinator
# reads are 256 and 64 bytes. Catches a status written under another name, which the coordinator would read as unspecified.
def test_the_six_statuses_have_their_wire_names_and_the_bounds_are_the_coordinators() raises:
    assert_equal(PrerequisiteStatus.pending().as_str(), "PREREQUISITE_STATUS_PENDING")
    assert_equal(PrerequisiteStatus.present().as_str(), "PREREQUISITE_STATUS_PRESENT")
    assert_equal(PrerequisiteStatus.installing().as_str(), "PREREQUISITE_STATUS_INSTALLING")
    assert_equal(PrerequisiteStatus.failed().as_str(), "PREREQUISITE_STATUS_FAILED")
    assert_equal(PrerequisiteStatus.not_applicable().as_str(), "PREREQUISITE_STATUS_NOT_APPLICABLE")
    assert_equal(PrerequisiteStatus.unknown().as_str(), "PREREQUISITE_STATUS_UNKNOWN")
    assert_equal(String(PrerequisiteStatus.failed()), "PREREQUISITE_STATUS_FAILED")
    assert_true(PrerequisiteStatus.pending() != PrerequisiteStatus.failed())
    assert_equal(MAX_PREREQUISITE_REASON, 256)
    assert_equal(MAX_PREREQUISITE_VERSION, 64)


# Proves a state starts pending with nothing known of it, and two states are equal only when every field is. Catches a state that
# starts with a version or a wait, and a field the comparison forgets.
def test_a_state_starts_pending_and_equal_means_every_field() raises:
    var state = PrerequisiteState(String("xcode-command-line-tools"))
    assert_true(state.status == PrerequisiteStatus.pending())
    assert_equal(state.failures, UInt32(0))
    assert_equal(state.next_try_unix, UInt64(0))
    assert_equal(state.seen_unix, UInt64(0))
    assert_equal(state.version, "")
    assert_equal(state.reason, "")
    assert_true(state == state.copy())
    for i in range(7):
        var other = state.copy()
        if i == 0:
            other.name = String("x")
        elif i == 1:
            other.status = PrerequisiteStatus.present()
        elif i == 2:
            other.version = String("1")
        elif i == 3:
            other.reason = String("r")
        elif i == 4:
            other.failures = 1
        elif i == 5:
            other.next_try_unix = 1
        else:
            other.seen_unix = 1
        assert_true(other != state)
    assert_true(PrerequisiteState(String("a"), PrerequisiteStatus.unknown()).status == PrerequisiteStatus.unknown())
    assert_equal(
        String(PrerequisiteState(String("a"))),
        "PrerequisiteState { name: a, status: PREREQUISITE_STATUS_PENDING, version: , reason: , failures: 0, next_try_unix: 0,"
        " seen_unix: 0 }",
    )


# Proves a pushed set and a refusal are equal by their digest and names, or digest and reason, and a report by its digest, its
# refusal and its states. Catches a report that ignores the refusal, which would hide a refused set from the coordinator.
def test_sets_refusals_and_reports_compare_whole() raises:
    var names = List[String]()
    names.append(String("a"))
    var set = PushedPrerequisites(String("d"), names.copy())
    assert_true(set == PushedPrerequisites(String("d"), names.copy()))
    assert_true(set != PushedPrerequisites(String("e"), names.copy()))
    assert_true(set != PushedPrerequisites(String("d")))
    assert_true(PrerequisitesRefusal(String("d"), String("r")) == PrerequisitesRefusal(String("d"), String("r")))
    assert_true(PrerequisitesRefusal(String("d"), String("r")) != PrerequisitesRefusal(String("d"), String("s")))
    assert_true(PrerequisitesRefusal(String("d"), String("r")) != PrerequisitesRefusal(String("e"), String("r")))
    var report = PrerequisitesReport()
    assert_equal(report.digest, "")
    assert_false(Bool(report.refused))
    assert_true(report == PrerequisitesReport())
    var refused = PrerequisitesReport()
    refused.refused = Optional[PrerequisitesRefusal](PrerequisitesRefusal(String("d"), String("r")))
    assert_true(refused != report)
    assert_true(report != refused)
    assert_true(refused == refused.copy())
    var listed = PrerequisitesReport()
    listed.states.append(PrerequisiteState(String("a")))
    assert_true(listed != report)
    var digested = PrerequisitesReport()
    digested.digest = String("d")
    assert_true(digested != report)
    assert_equal(String(set), "PushedPrerequisites { digest: d, names: 1 }")


struct _Sink(PrerequisitesSink, Copyable, Movable):
    def __init__(out self):
        pass

    def report(self) -> PrerequisitesReport:
        var report = PrerequisitesReport()
        report.digest = String("held")
        return report^

    def apply(self, set: PushedPrerequisites):
        pass


# Proves the sink port is a handle the loop calls with the set and reads a report from. Catches a trait the daemon's sink cannot
# implement as a handle (its methods taking `mut self`).
def test_the_sink_port_takes_a_set_and_gives_a_report() raises:
    var sink = _Sink()
    sink.apply(PushedPrerequisites(String("d")))
    assert_equal(sink.report().digest, "held")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
