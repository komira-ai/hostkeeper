# =============================================================================
# test_alerts_xcode.mojo -- the alerts `xcode_release_waiting` and `xcode_version_taken` (xcode_alerts.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_xcode_tests.rs (2 of 2: xcode_version_taken_is_one_warning_per_refused_version,
# xcode_release_waiting_is_one_warning_naming_the_release), each over `version_taken` and `xcode_release_waiting` in place of `derive`
# (the Rust's `derive` adds only the sort by subject).
#
# New: `test_the_xcode_alerts_answer_as_warnings_with_the_version_in_the_subject`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.operator import AlertKind, AlertSeverity

from hostkeeper_coordinator_xcode.xcode_store import Taken
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeRelease
from hostkeeper_coordinator_xcode.testing_xcode import release

from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Said, Subject, alert_proto
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.xcode_alerts import version_taken, xcode_release_waiting


def _taken(version: String, held: String, refused: String) -> Taken:
    return Taken(version, held, refused)


# Proves: facts that name no refused second build give no `xcode_version_taken` alert; each refusal that stands gives exactly one, a
# warning whose subject is the version and whose message names the version, the refused build, the held build and the verb that removes
# the held archive, so two versions give two alerts.
# Catches: an alert raised with nothing refused, one per refusal missing, two for one version, or a message that swaps the held and the
# refused build.
def test_xcode_version_taken_is_one_warning_per_refused_version() raises:
    assert_equal(len(version_taken(List[Taken]())), 0)
    var one = List[Taken]()
    one.append(_taken("27.2", "27B52", "27B53"))
    var alerts = version_taken(one)
    assert_equal(len(alerts), 1)
    assert_true(
        alerts[0]
        == Alert(
            Subject.of(Kind.XCODE_VERSION_TAKEN, version="27.2"),
            (
                "an upload of Xcode 27.2 build 27B53 was refused: the Xcode store holds build 27B52 of that version, and a version"
                " names one build on our hosts; remove the held archive with `hk xcode remove` before pushing the other build"
            ),
            Said(),
        )
    )
    assert_true(alerts[0].subject.kind.severity() == AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING))
    var held = List[Taken]()
    held.append(_taken("27.2", "27B52", "27B53"))
    held.append(_taken("26.4", "26E10", "26E11"))
    var two = version_taken(held)
    assert_equal(len(two), 2)
    assert_equal(two[0].subject.version, "27.2")
    assert_equal(two[1].subject.version, "26.4")


# Proves: facts that name a waiting Xcode release give exactly one `xcode_release_waiting` alert, a warning, whose version is the
# release's version and whose message names its version, its build, the macOS it requires and the verb that pushes it; facts that name
# none give no alert.
# Catches: an alert raised with no release waiting, or raised twice; a release's build or required macOS left out of the message; an
# alert with no version in its subject.
def test_xcode_release_waiting_is_one_warning_naming_the_release() raises:
    assert_equal(len(xcode_release_waiting(Optional[XcodeRelease]())), 0)
    var alerts = xcode_release_waiting(Optional[XcodeRelease](release("27.2", "27B52", Channel.RELEASE)))
    assert_equal(len(alerts), 1)
    assert_true(
        alerts[0]
        == Alert(
            Subject.of(Kind.XCODE_RELEASE_WAITING, version="27.2"),
            (
                "Xcode 27.2 (27B52), which requires macOS 26.6 or later, is released and the coordinator's Xcode store holds no release"
                " as new: add it from a Mac signed in to the Apple developer account with `hk xcode add 27.2`"
            ),
            Said(),
        )
    )
    assert_true(alerts[0].subject.kind.severity() == AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING))


# Proves: each of the two alerts answers `Alerts.List` under its own kind, a warning, with the version in `version`.
# Catches: the kinds wired to each other's wire value, or the version left out of the answer.
def test_the_xcode_alerts_answer_as_warnings_with_the_version_in_the_subject() raises:
    var waiting = xcode_release_waiting(Optional[XcodeRelease](release("27.2", "27B52", Channel.RELEASE)))
    var sent = alert_proto(Observed(waiting[0].copy(), 5))
    assert_equal(sent.kind.value, AlertKind.ALERT_KIND_XCODE_RELEASE_WAITING)
    assert_equal(sent.version, "27.2")
    var held = List[Taken]()
    held.append(_taken("27.2", "27B52", "27B53"))
    var taken = alert_proto(Observed(version_taken(held)[0].copy(), 5))
    assert_equal(taken.kind.value, AlertKind.ALERT_KIND_XCODE_VERSION_TAKEN)
    assert_equal(taken.version, "27.2")
    assert_equal(taken.severity.value, AlertSeverity.ALERT_SEVERITY_WARNING)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
