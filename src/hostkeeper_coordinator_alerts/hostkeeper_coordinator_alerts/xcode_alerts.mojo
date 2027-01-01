# =============================================================================
# xcode_alerts.mojo -- the alerts `xcode_release_waiting` and `xcode_version_taken`.
# =============================================================================
#
# Ports `xcode_release_waiting` of crates/hostkeeper-coordinator/src/alerts.rs and `version_taken` of xcode_service.rs, which build the
# `Alert`s of the Xcode store's facts: the release the list holds that the store does not (`release_waiting`, the release the Xcode
# feed names and `waiting_message` words), and each version whose second build was refused (`Taken`, which the store keeps until the
# held archive is removed). The Xcode package does not import the alerts: it answers the facts, and the alerts word them here.
# =============================================================================

from hostkeeper_coordinator_xcode.xcode_feed import waiting_message
from hostkeeper_coordinator_xcode.xcode_store import Taken
from hostkeeper_coordinator_xcode.xcode_version import XcodeRelease

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.kind import Kind


def version_taken(taken: List[Taken]) -> List[Alert]:
    """`xcode_version_taken`: one alert for each version whose second build was refused, naming the version, the build the store
    holds and the build that was refused."""
    var out = List[Alert]()
    for i in range(len(taken)):
        out.append(
            Alert(
                Subject.of(Kind.XCODE_VERSION_TAKEN, version=taken[i].version),
                (
                    "an upload of Xcode "
                    + taken[i].version
                    + " build "
                    + taken[i].refused_build
                    + " was refused: the Xcode store holds build "
                    + taken[i].held_build
                    + " of that version, and a version names one build on our hosts; remove the held archive with `hk xcode remove`"
                    " before pushing the other build"
                ),
                Said(),
            )
        )
    return out^


def xcode_release_waiting(waiting: Optional[XcodeRelease]) -> List[Alert]:
    """`xcode_release_waiting`: one alert for the release the list holds that the Xcode store does not, with the release's version;
    none when none waits."""
    var out = List[Alert]()
    if not waiting:
        return out^
    ref release = waiting.value()
    out.append(
        Alert(
            Subject.of(Kind.XCODE_RELEASE_WAITING, version=String(release.id.version)),
            waiting_message(release),
            Said(),
        )
    )
    return out^
