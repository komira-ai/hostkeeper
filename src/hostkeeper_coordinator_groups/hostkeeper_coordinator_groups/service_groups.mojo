# =============================================================================
# service_groups.mojo -- `Releases.SetDesired` for a coordinator that holds a host group: the desired version of a package is set
# in a group.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/service_groups.rs (docs/design/hostgroups.md, section 2.1). A set that names a group
# deploys the package to that group alone: one deployment, one audit entry `set_desired` naming the group. A set that names none is
# read as one deployment to each group that lists the package, written in one change, with one audit entry for each. A CI token
# whose allow-list entry names `host_groups` deploys to those groups alone: a set naming another group is refused `forbidden`
# before the group is looked up, a set naming none deploys to each of those groups that lists the package, and is `forbidden` when
# only other groups list it. The package must be listed by the group (`not_in_host_group`); `if_generation` with no group is
# accepted only when exactly one group (of the token's, for a limited token) lists the package (`ambiguous_host_group`); the limits
# of the desired state are a group's policy (`limits_in_host_group`). A set refused for any group writes nothing for any: the
# refusals of a set of a service (the version's scheme, the minimum version of the package and of the group, a version marked bad,
# a digest or a release set before as another, a repository the registry lacks) are decided for every group before the change is
# made.
#
# The change is one commit: each group's desired version and generation, the version's release, the audit entries, and for each
# group the force of another version that ends and the halt the updater raised that lifts, both audited by the setter. The answer is
# the desired state and the write record of the group, or, when the set made more than one deployment, of the first group by name,
# with no record.
#
# The set is decided on the desired state in memory and committed with the operations state in one transaction, which refuses it
# when the desired state it reads under its locks is not the copy the set was decided on (a commit came between: another
# coordinator's, or this one's own set just before it, whose queue number only the rows hold). Memory then holds the rows as read,
# and the set is decided again on them, refusals and all: `SET_ATTEMPTS` times in all, and then it is refused with nothing changed.
#
# Differences from the Rust: a refusal is raised as a `SetError`; the fleet's lock is taken with the seams the call is given and
# let go on every path; the body is text.
# =============================================================================

from log import ArgStr, ArgU64, Field, error, info

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.state_json import key_at, value_at
from json import JsonValue
from hostkeeper_proto.release import TargetList
from hostkeeper_wire import Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired, Requested
from hostkeeper_coordinator_store.desired_edit import Staged
from hostkeeper_coordinator_store.registry import Release
from hostkeeper_coordinator_store.errors import DesiredError, OpsError
from hostkeeper_coordinator_store.host_groups import GroupName, HostGroup
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import Replaced, WriteAsk, WriteId, WriteRecord
from hostkeeper_coordinator_store.role_limits import RoleLimits

from hostkeeper_decide.group_scope import higher
from hostkeeper_decide.services import ServiceDef, Services

from hostkeeper_coordinator_fleet.desired_groups import group_desired
from hostkeeper_coordinator_fleet.force_end import end
from hostkeeper_coordinator_fleet.force_release import KeptVersions
from hostkeeper_coordinator_fleet.halt import lift
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_reach import lists
from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.service_set import (
    Set,
    SetOutcome,
    Setter,
    audit_text,
    ci_admits,
    named_text,
    refuse,
    refuse_release,
    refuse_repository,
    release_of,
)

comptime SET_ATTEMPTS: Int = 3
"""How many times a set in host groups is decided and staged before the store's answer that the desired state changed after it was
staged refuses it: once, and again after each such answer. Every attempt after the first follows a commit that came between the
copy the set was decided on and its edit's locks; only the first can follow this coordinator's own commit, since memory then
holds the rows that edit read."""


def _allowed(permitted: Optional[List[String]], name: String) -> Bool:
    if not permitted:
        return True
    for i in range(len(permitted.value())):
        if permitted.value()[i] == name:
            return True
    return False


def deployment_targets(
    groups: OrderedMap[HostGroup], package: String, host_group: String, ask: WriteAsk, permitted: Optional[List[String]]
) raises SetError -> List[GroupName]:
    """The groups a set of `package` that names `host_group` (none: empty) deploys to, in name order. `permitted` is the
    `host_groups` of the CI token's allow-list entry, none for an operator or an entry that names none: the set may deploy to
    those groups alone."""
    if host_group != "":
        if not _allowed(permitted, host_group):
            raise SetError(SetError.FORBIDDEN)
        var name: GroupName
        try:
            name = GroupName.parse(host_group)
        except:
            raise SetError.invalid(DesiredError.malformed("host_group is not a host group name"))
        var listed = groups.get(name.as_str())
        if listed and lists(listed.value(), package):
            return [name^]
        raise SetError(SetError.NOT_IN_HOST_GROUP)
    var listing = List[GroupName]()
    var names = List[GroupName]()
    for i in range(len(groups)):
        if lists(groups.value_at(i), package):
            var name = GroupName(_checked=groups.key_at(i))
            if _allowed(permitted, name.as_str()):
                names.append(name.copy())
            listing.append(name^)
    if len(names) == 0 and len(listing) == 0:
        raise SetError(SetError.NOT_IN_HOST_GROUP)
    if len(names) == 0:
        raise SetError(SetError.FORBIDDEN)
    if len(names) > 1 and ask.if_generation:
        raise SetError(SetError.AMBIGUOUS_HOST_GROUP)
    return names^


def reason_of(setter: Setter, desired: Desired, release: Optional[Kept]) raises SetError -> String:
    """The reason of the audit entry of a set of `desired`: the version, with the release it was set with, and for CI the
    workflow that set it."""
    var workflow = Optional[String]()
    if setter.kind == Setter.CI:
        workflow = Optional[String](setter.verified.value().job_workflow_ref.copy())
    if release:
        return audit_text(desired.version, release.value(), workflow)
    var text = named_text(desired)
    if workflow:
        return String(text, " set by ", workflow.value())
    return text^


def names_limits(body: String) -> Bool:
    """Whether the body's `max_updating` or `min_up` names a limit."""
    try:
        var fields = parse_document(body)
        if not fields.is_object():
            return False
        for key in ["max_updating", "min_up"]:
            var last = Optional[Int]()
            for i in range(fields.num_members()):
                if key_at(fields, i) == key:
                    last = Optional[Int](i)
            if last:
                var limits = value_at(fields, last.value())
                if limits.is_object() and limits.num_members() > 0:
                    return True
    except:
        pass
    return False


def package_of(body: String, legacy: Optional[String]) raises SetError -> String:
    """The package a set names: its `service`, else the legacy service."""
    var fields: JsonValue
    try:
        fields = parse_document(body)
    except why:
        raise SetError.invalid(DesiredError.malformed(why.text))
    if not fields.is_object():
        raise SetError.invalid(DesiredError.malformed("invalid type: expected a map"))
    var last = Optional[Int]()
    for i in range(fields.num_members()):
        if key_at(fields, i) == "service":
            last = Optional[Int](i)
    if not last:
        if legacy:
            return legacy.value().copy()
        raise SetError.invalid(DesiredError.malformed("service is required"))
    var named = value_at(fields, last.value())
    if named.is_string():
        return named.text.copy()
    raise SetError.invalid(DesiredError.malformed("service is not text"))


struct GroupSet(Copyable, Movable):
    """What a set in host groups is decided from, read from its request before the fleet's lock."""

    var service: String
    var base: ServiceDef
    """What the package has alone: the rollout file's definition, else the defaults."""
    var desired: Desired
    var release: Optional[Kept]
    var names_release: Bool
    """Whether the body named a package digest or a release index."""
    var host_group: String
    var ask: WriteAsk
    var permitted: Optional[List[String]]
    var set_by: String
    var reason: String

    def __init__(
        out self,
        var service: String,
        var base: ServiceDef,
        var desired: Desired,
        var release: Optional[Kept],
        names_release: Bool,
        var host_group: String,
        var ask: WriteAsk,
        var permitted: Optional[List[String]],
        var set_by: String,
        var reason: String,
    ):
        self.service = service^
        self.base = base^
        self.desired = desired^
        self.release = release^
        self.names_release = names_release
        self.host_group = host_group^
        self.ask = ask^
        self.permitted = permitted^
        self.set_by = set_by^
        self.reason = reason^


def group_record[B: Backend](c: Coordinator[B], name: GroupName, package: String) -> Optional[WriteRecord]:
    """How the writes of `package` in the group `name` are recorded: its generation, the version its last change of version
    replaced and the write id of its last write; none for a package the group has no desired version for."""
    var group = c.core.desired.held_copy().host_groups.groups.get(name.as_str())
    if not group:
        return Optional[WriteRecord]()
    var wanted = group.value().desired.get(package)
    if not wanted:
        return Optional[WriteRecord]()
    var record = WriteRecord()
    record.generation = wanted.value().generation
    if wanted.value().replaced_version:
        record.replaced = Optional[Replaced](Replaced(wanted.value().replaced_version.value().copy(), RoleLimits()))
    if wanted.value().write_id:
        try:
            record.write_id = Optional[WriteId](WriteId.parse(wanted.value().write_id.value()))
        except:
            pass
    return Optional[WriteRecord](record^)


def deploy_group_set[
    B: Backend
](c: Coordinator[B], setter: Setter, set: GroupSet) raises SetError -> List[GroupName]:
    """Decides `set` on the state in memory and commits it: the groups it deploys to, the refusals of the version in each of them,
    then the groups' desired versions, the release and the audit entries in one commit. Answers the groups, in name order. Called
    under the fleet's lock. Raises a refusal of the set, decided before anything changes, or of its commit (`OPS`), nothing
    changed; `OpsError.DESIRED_CHANGED` means the set is to be decided again, on the desired state memory now holds."""
    var groups = deployment_targets(
        c.core.desired.held_copy().host_groups.groups, set.service, set.host_group, set.ask, set.permitted
    )
    var state = c.core.ops.state()
    for i in range(len(groups)):
        var floor = state.group_marks(groups[i], set.service).min_version.copy()
        var def_ = set.base.copy()
        def_.min_version = higher(set.base.min_version.copy(), floor)
        refuse(c, def_, set.desired)
    refuse_release(c, set.service, set.desired.version, set.release, set.names_release)
    refuse_repository(c, set.base, set.release)
    # The versions the registry keeps at its cap whatever their age: those a group recorded as good, and those marked bad.
    var kept = List[Version]()
    for i in range(len(state.host_groups.groups)):
        var marks = state.host_groups.groups.value_at(i).get(set.service)
        if marks and marks.value().last_good:
            kept.append(marks.value().last_good.value().copy())
    var bad = state.marks_in(Optional[GroupName](), set.service).bad.copy()
    for i in range(len(bad)):
        kept.append(bad[i].copy())
    var staged: Staged[B]
    try:
        staged = c.core.desired.stage_group_set(
            groups, set.service, set.desired, set.release.copy(), KeptVersions(kept^), set.ask
        )
    except why:
        raise SetError.of_write(why)
    try:
        var open = c.core.ops.open_change_staged(staged^)
        var entries = List[AuditEntry]()
        for i in range(len(groups)):
            var entry = AuditEntry.of(setter, String("set_desired"))
            entry.service = Optional[String](set.service.copy())
            entry.host_group = Optional[String](groups[i].as_str())
            entry.reason = Optional[String](set.reason.copy())
            entries.append(entry^)
            var ended = end(open.state, Optional[GroupName](groups[i].copy()), set.service, set.desired.version, setter, set.set_by)
            if ended:
                entries.append(ended.take())
            var lifted = lift(open.state, Optional[GroupName](groups[i].copy()), set.service, set.desired.version, setter, set.set_by)
            if lifted:
                entries.append(lifted.take())
        _ = c.core.ops.land_staged(open^, entries^)
    except why:
        raise SetError.of_ops(why)
    return groups^


def set_desired_by_group[
    B: Backend, S: Seams
](
    c: Coordinator[B],
    mut seams: S,
    setter: Setter,
    body: String,
    ask: WriteAsk,
    targets: Optional[Dict[String, TargetList]],
    host_group: String,
) raises SetError -> SetOutcome:
    """Sets the desired version of the package `body` names in the group `host_group`, or, with none, in each group that lists
    it (the module says how). Raises as `set_desired_with`, and `NOT_IN_HOST_GROUP`, `AMBIGUOUS_HOST_GROUP` and
    `LIMITS_IN_HOST_GROUP`; `FORBIDDEN` also when the token's entry names `host_groups` that exclude the group the set names, or,
    with none named, every group that lists the package. The audit entries are written with the desired state: every `OPS`
    refusal means nothing is set; `DESIRED_CHANGED` means the desired state changed in the store each of the `SET_ATTEMPTS` times
    the set was decided."""
    if names_limits(body):
        raise SetError(SetError.LIMITS_IN_HOST_GROUP)
    # The package need not be defined by the rollout file: what a package has alone (its version scheme, its repository, the floor
    # of its minimum version) is the file's when it defines the package, else the defaults.
    var service = package_of(body, c.core.legacy)
    var base = c.core.services.get(service).or_else(ServiceDef(service, List[String]()))
    var known = Services.from_defs([base.copy()])
    var requested: Requested
    try:
        requested = Desired.parse_request_noting(body, known, c.core.legacy)
    except why:
        raise SetError.invalid(why)
    var desired = requested.desired.copy()
    var names_release = Bool(desired.release())
    var release = Optional[Kept]()
    if targets:
        release = Optional[Kept](release_of(service, desired, targets.value().copy()))
        desired.set_release(Optional[Release]())
    var permitted = Optional[List[String]]()
    if setter.kind == Setter.CI:
        permitted = ci_admits(c, setter.verified.value(), service)
    var set = GroupSet(
        service.copy(),
        base^,
        desired.copy(),
        release.copy(),
        names_release,
        host_group.copy(),
        ask.copy(),
        permitted^,
        setter.set_by(),
        reason_of(setter, desired, release),
    )
    # The fleet's lock is held to the end of the set, as for a set of a service: the groups and the marks the refusals are decided
    # on do not change under it. A set staged on a copy of the desired state older than the rows is decided again on the rows the
    # edit read, which memory took: what a commit just before it on this coordinator (whose queue number memory does not hold) or
    # on another one leaves behind.
    c.core.lock_fleet(seams)
    var groups = List[GroupName]()
    var failure = Optional[SetError]()
    var attempt = 1
    while True:
        try:
            groups = deploy_group_set(c, setter, set)
            break
        except why:
            if why.kind == SetError.OPS and why.ops.value().kind == OpsError.DESIRED_CHANGED and attempt < SET_ATTEMPTS:
                info["a set in host groups was staged on a desired state older than the store's: it is decided again on the state as stored", "hostkeeper_coordinator_groups.service_groups"](
                    Field("service", ArgStr(service.copy())), Field("attempt", ArgU64(UInt64(attempt)))
                )
                attempt += 1
                continue
            if why.kind == SetError.OPS:
                error["a set in host groups was refused at its commit of the groups' desired versions, the release and the audit entries: nothing changed", "hostkeeper_coordinator_groups.service_groups"](
                    Field("service", ArgStr(service.copy())),
                    Field("host_group", ArgStr(host_group.copy())),
                    Field("attempt", ArgU64(UInt64(attempt))),
                    Field("why", ArgStr(String(why))),
                )
            failure = Optional[SetError](why^)
            break
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    var record = Optional[WriteRecord]()
    if len(groups) == 1:
        record = group_record(c, groups[0], service)
    var shown = desired.copy()
    if len(groups) > 0:
        var held = group_desired(c.core.desired, groups[0], service)
        if held:
            shown = held.take()
    return SetOutcome(Set(shown^, requested.dropped.copy()), record^)
