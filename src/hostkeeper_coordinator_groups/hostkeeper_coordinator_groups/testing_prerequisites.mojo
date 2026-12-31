# =============================================================================
# testing_prerequisites.mojo -- what the tests of the host prerequisites share: files in a scratch directory, the reports a daemon
# sends, and the heartbeats that carry them.
# =============================================================================
#
# Ports the helpers of crates/hostkeeper-coordinator/src/prerequisites_tests.rs (`names`, `group`, `file`, `handle`, `holding`,
# `state`, `said`, `announcing`, `sent`). A scratch directory is a `mkdtemp` directory that the test removes with the files it
# made (`Scratch.finish`).
# =============================================================================

from std.os import remove, rmdir
from std.tempfile import mkdtemp

from hostkeeper_proto.agent import (
    HeartbeatRequest,
    PrerequisiteState,
    PrerequisiteStatus,
    PrerequisitesRefusal,
    PrerequisitesReport,
    ServiceBeat,
)

from hostkeeper_coordinator_fleet.testing import heartbeat_request

from hostkeeper_coordinator_groups.prerequisites import FEATURE

comptime EMPTY_DIGEST = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
"""The SHA-256 of no bytes: the digest of the empty set."""

comptime XCODE = "xcode-command-line-tools"
"""A prerequisite this release knows."""


def names(*of: String) -> List[String]:
    """The names as a list."""
    var out = List[String]()
    for name in of:
        out.append(String(name))
    return out^


def listed(name: String, count: Int) -> List[String]:
    """`count` times `name`."""
    var out = List[String]()
    for _ in range(count):
        out.append(name.copy())
    return out^


def group(name: String, prerequisites: List[String]) -> String:
    """The TOML of a group `name` holding `prerequisites`, each as given."""
    var quoted = String()
    for i in range(len(prerequisites)):
        if i > 0:
            quoted += ", "
        quoted += String('"', prerequisites[i], '"')
    return String("[host-groups.", name, "]\nprerequisites = [", quoted, "]\n")


struct Scratch(Movable):
    """A directory of one test's files."""

    var dir: String
    var made: List[String]

    def __init__(out self) raises:
        self.dir = mkdtemp()
        self.made = List[String]()

    def path(self, name: String) -> String:
        """The path of the file `name` of the directory."""
        return self.dir + "/" + name

    def write(mut self, name: String, text: String) raises -> String:
        """Writes `text` to the file `name` (replacing it) and answers its path."""
        var path = self.path(name)
        with open(path, "w") as file:
            file.write(text)
        self.remember(name)
        return path^

    def write_bytes(mut self, name: String, bytes: List[UInt8]) raises -> String:
        """Writes `bytes` to the file `name` and answers its path."""
        var path = self.path(name)
        with open(path, "w") as file:
            file.write_bytes(bytes)
        self.remember(name)
        return path^

    def remember(mut self, name: String):
        for i in range(len(self.made)):
            if self.made[i] == name:
                return
        self.made.append(name.copy())

    def delete(mut self, name: String) raises:
        """Removes the file `name`."""
        remove(self.path(name))

    def finish(mut self) raises:
        """Removes what the test made."""
        for i in range(len(self.made)):
            try:
                remove(self.path(self.made[i]))
            except _:
                pass
        rmdir(self.dir)


def holding(digest: String) -> PrerequisitesReport:
    """A report holding `digest`."""
    return PrerequisitesReport(digest.copy(), Optional[PrerequisitesRefusal](), List[PrerequisiteState]())


def refusing(held: String, refused: String, reason: String) -> PrerequisitesReport:
    """A report holding `held` that refused the set `refused`, for `reason`."""
    return PrerequisitesReport(
        held.copy(), Optional[PrerequisitesRefusal](PrerequisitesRefusal(refused.copy(), reason.copy())), List[PrerequisiteState]()
    )


def state(name: String, status: Int) -> PrerequisiteState:
    """A state of `name` with `status`."""
    return PrerequisiteState(name.copy(), PrerequisiteStatus(status), String(), String(), 0, 0, 0)


def with_states(digest: String, states: List[PrerequisiteState]) -> PrerequisitesReport:
    """A report holding `digest` with `states`."""
    return PrerequisitesReport(digest.copy(), Optional[PrerequisitesRefusal](), states.copy())


def same_state(a: PrerequisiteState, b: PrerequisiteState) -> Bool:
    return (
        a.name == b.name
        and a.status.number() == b.status.number()
        and a.version == b.version
        and a.reason == b.reason
        and a.failures == b.failures
        and a.next_try_unix == b.next_try_unix
        and a.seen_unix == b.seen_unix
    )


def same_report(a: PrerequisitesReport, b: PrerequisitesReport) -> Bool:
    """Whether two reports are equal, field for field."""
    var same = a.digest == b.digest and len(a.states) == len(b.states) and Bool(a.refused) == Bool(b.refused)
    if same and a.refused:
        same = a.refused.value().digest == b.refused.value().digest and a.refused.value().reason == b.refused.value().reason
    for i in range(len(a.states)):
        same = same and same_state(a.states[i], b.states[i])
    return same


def said(features: List[String], report: Optional[PrerequisitesReport]) -> HeartbeatRequest:
    """A heartbeat over gRPC that announces `features` and carries `report`."""
    var request = heartbeat_request(features.copy(), List[String](), List[ServiceBeat](), Optional[UInt64]())
    request.prerequisites = report.copy()
    return request^


def announcing(report: Optional[PrerequisitesReport]) -> HeartbeatRequest:
    """A heartbeat over gRPC that announces `heartbeat-v2` and the feature and carries `report`."""
    return said(names("heartbeat-v2", String(FEATURE)), report)
