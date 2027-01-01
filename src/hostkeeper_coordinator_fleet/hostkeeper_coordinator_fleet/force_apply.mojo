# =============================================================================
# force_apply.mojo -- what a force writes to the ops state, as the call and its plan decided it.
# =============================================================================
#
# The port of `Forcing` of crates/hostkeeper-coordinator/src/force.rs: the audit reason of the `force` entry (the
# operator's reason, the version, the targets and the slot holders passed) and the changes a force makes to the marks of its
# service, with its audit entries in this order: `force`, then `unmark_bad` (the version forced was marked bad: the mark is
# lifted), `mark_bad` (each version a downgrade leaves, from the versions the targeted hosts last reported) and `clear_halt`
# (a standing halt is cleared and its reports acknowledged). A force always raises the service's force generation and its
# halt generation by one: the order carries the halt generation, so a host that holds a halt of the service lifts it. For a
# group's package the marks are the group's (the halt, the force and their generations) beside the package's versions marked
# bad (`OpsState.edit_marks_in`), and the entries name the group.
#
# Differences from the Rust: the closure `edit_marks_in` takes is a `MarksEdit` struct that collects the entries; `Forcing`
# holds copies, not references.
# =============================================================================

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.halts import HaltAck
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import MarksEdit, OpsState, ServiceOps
from hostkeeper_coordinator_store.registry import Digest, IndexRecord, Release

from hostkeeper_coordinator_fleet.caller import Operator
from hostkeeper_coordinator_fleet.force_plan import ForcePlan


struct Forcing(Copyable, Movable):
    """What a force writes to the ops state."""

    var group: Optional[GroupName]
    """The host group whose package is forced; none for a service of the rollout file."""
    var service: String
    var version: Version
    var release: Release
    """The release the version was registered as: a package digest or a release index."""
    var by: Operator
    var reason: String
    var targets: ForceTargets
    var include_held: Bool
    var plan: ForcePlan

    def __init__(
        out self,
        var group: Optional[GroupName],
        var service: String,
        var version: Version,
        var release: Release,
        var by: Operator,
        var reason: String,
        var targets: ForceTargets,
        include_held: Bool,
        var plan: ForcePlan,
    ):
        self.group = group^
        self.service = service^
        self.version = version^
        self.release = release^
        self.by = by^
        self.reason = reason^
        self.targets = targets^
        self.include_held = include_held
        self.plan = plan^

    def summary(self) -> String:
        """The audit's reason of the `force` entry: the operator's reason, the version, the targets and the slot holders
        passed."""
        var passed = String("none")
        if len(self.plan.passed) > 0:
            passed = String(",").join(self.plan.passed)
        var held = String()
        if self.include_held:
            held = String("; include_held")
        return String(
            self.reason, "; version ", self.version, "; targets ", self.targets.describe(), held, "; passed ", passed
        )

    def entry(self, action: String, var reason: String) -> AuditEntry:
        """An entry of `action` by the operator for the service (and the group), with `reason`."""
        var made = AuditEntry.of(self.by, action)
        made.service = Optional[String](self.service.copy())
        if self.group:
            made.host_group = Optional[String](self.group.value().as_str())
        made.reason = Optional[String](reason^)
        return made^

    def apply(self, mut state: OpsState) -> List[AuditEntry]:
        """Makes the force's changes to `state` and answers its audit entries, in order: `force`, then `unmark_bad`,
        `mark_bad` and `clear_halt` as they apply."""
        var edit = _ForceEdit(self.copy())
        edit.entries.append(self.entry(String("force"), self.summary()))
        state.edit_marks_in(self.group, self.service, edit)
        return edit.entries.copy()


def _has(versions: List[Version], version: Version) -> Bool:
    for i in range(len(versions)):
        if versions[i] == version:
            return True
    return False


def _without(versions: List[Version], version: Version) -> List[Version]:
    var out = List[Version]()
    for i in range(len(versions)):
        if versions[i] != version:
            out.append(versions[i].copy())
    return out^


struct _ForceEdit(MarksEdit):
    """The edit of the marks a force makes, collecting its audit entries."""

    var forcing: Forcing
    var entries: List[AuditEntry]

    def __init__(out self, var forcing: Forcing):
        self.forcing = forcing^
        self.entries = List[AuditEntry]()

    def edit(mut self, mut marks: ServiceOps):
        var version = self.forcing.version.copy()
        if marks.force_generation != UInt64.max:
            marks.force_generation += 1
        if marks.halt_generation != UInt64.max:
            marks.halt_generation += 1
        if _has(marks.bad, version):
            marks.bad = _without(marks.bad, version)
            marks.bad_by_force = _without(marks.bad_by_force, version)
            self.entries.append(self.forcing.entry(String("unmark_bad"), String(version, " is forced")))
        for i in range(len(self.forcing.plan.left)):
            var left = self.forcing.plan.left[i].copy()
            if not _has(marks.bad, left):
                marks.bad.append(left.copy())
                marks.bad_by_force.append(left.copy())
                self.entries.append(
                    self.forcing.entry(String("mark_bad"), String(left, " is left by the force to ", version))
                )
        if marks.halt:
            var reports = List[HaltAck]()
            reports.append(HaltAck.of_halt(marks.halt.take()))
            for i in range(len(marks.halt_seen)):
                reports.append(marks.halt_seen[i].copy())
            marks.halt_seen = List[HaltAck]()
            for i in range(len(reports)):
                var kept = List[HaltAck]()
                for j in range(len(marks.halt_acked)):
                    if marks.halt_acked[j].node_id != reports[i].node_id:
                        kept.append(marks.halt_acked[j].copy())
                kept.append(reports[i].copy())
                marks.halt_acked = kept^
            self.entries.append(self.forcing.entry(String("clear_halt"), String("cleared by the force to ", version)))
        var digest: Digest
        var index = Optional[IndexRecord]()
        if self.forcing.release.kind == Release.PACKAGE:
            digest = self.forcing.release.digest.copy()
        else:
            digest = self.forcing.release.index.digest.copy()
            index = Optional[IndexRecord](self.forcing.release.index.copy())
        var hosts = List[String]()
        for i in range(len(self.forcing.plan.ordered)):
            hosts.append(self.forcing.plan.ordered[i].as_str())
        marks.force = Optional[ForceRecord](
            ForceRecord(
                version^,
                marks.force_generation,
                self.forcing.reason.copy(),
                self.forcing.by.name(),
                digest^,
                index^,
                marks.halt_generation,
                self.forcing.targets.copy(),
                self.forcing.include_held,
                hosts^,
            )
        )
