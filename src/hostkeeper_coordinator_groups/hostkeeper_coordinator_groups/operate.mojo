# =============================================================================
# operate.mojo -- the operator actions of the JSON route `/v1/operator`: exclusions, labels and the clear of a halt.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/operate.rs (`operate`, `exclude`, `reason`, `label`, `clear_in_groups`) and the part of
# `Coordinator::operate_as` of service.rs that follows it. `operate` does the action in a body, as an operator, over the
# operations state, the services the rollout file defines and the host groups the coordinator holds: the body is read and checked
# first, before anything changes; a service is managed when the rollout file defines it or a host group lists it; the change is
# written with its audit entry in one commit. A clear of a halt, with host groups, clears the halt of every group that lists the
# service in one change (one entry for each, the first answered); `held` is the highest generation a host reports holding a halt of
# the service under, so a clear issues a generation past it, and clears a service no halt of which stands while a host holds one.
# The lift itself (`clear_standing`, `past_held`, `lifted_entry`) is the fleet's `halt_clear.mojo`.
#
# Differences from the Rust: the body is read into an `Action` by `parse_action` and `operate_action` does it, so that a caller
# reads `held` only for a clear (the Rust passes a closure); the refusal is the value `OperateError` (its texts are the Rust's);
# the change is an open change that a refusal abandons; the transport that checks the token is a later step's (H11), so
# `operate_as` takes the operator `by` as `Coordinator::operate_as` does.
# =============================================================================

from hostkeeper_coordinator_store._json import JsonError, deny_unknown, expect_object, field_names, parse_document, read_string, required
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.services import Services

from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.caller import label, valid_reason
from hostkeeper_coordinator_fleet.halt_clear import lifted_entry, past_held
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_reach import listing
from hostkeeper_coordinator_store.host_groups import GroupName, HostGroup

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_state import Exclusion, HostOps, MAX_EXCLUDED, MAX_HOSTS, MAX_LABELS
from hostkeeper_coordinator_store.ops_store import OpenChange, OpsStore, Write


struct ExcludeRefused(Copyable, Movable, Writable):
    """Why an exclusion was not written: the file holds the most it keeps, or the store failed."""

    var capped: Bool
    var store: Optional[OpsError]

    def __init__(out self, capped: Bool, var store: Optional[OpsError]):
        self.capped = capped
        self.store = store^

    def write_to(self, mut writer: Some[Writer]):
        if self.capped:
            writer.write("the ops file holds at most ", MAX_EXCLUDED, " exclusions")
        elif self.store:
            writer.write(self.store.value())


def exclude_change[
    B: Backend
](ops: OpsStore[B], var exclusion: Exclusion, var entry: AuditEntry) raises ExcludeRefused -> AuditEntry:
    """Writes `exclusion`, over the exclusion of the same service and host if there is one, with `entry`. Raises `capped` for a
    new one when the file holds the most, or the store's error."""
    var capped = False
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = ops.open_change(Write.BEFORE_MEMORY)
        var before = len(open.state.excluded)
        var kept = List[Exclusion]()
        for i in range(len(open.state.excluded)):
            ref held = open.state.excluded[i]
            if not (held.service == exclusion.service and held.node_id == exclusion.node_id):
                kept.append(held.copy())
        if len(kept) == before and before >= MAX_EXCLUDED:
            capped = True
            ops.abandon(open^)
        else:
            kept.append(exclusion^)
            open.state.excluded = kept^
            done = Optional[AuditEntry](ops.land(open^, entry^))
    except e:
        failure = Optional[OpsError](e^)
    if capped:
        raise ExcludeRefused(True, Optional[OpsError]())
    if failure:
        raise ExcludeRefused(False, failure^)
    return done.take()


struct OperateError(Copyable, Movable, Writable):
    """Why an operator action was not done."""

    comptime INVALID = 0
    """The body is no action this coordinator accepts; `text` says which part."""
    comptime CAPPED = 1
    """The file already holds the most of something it keeps: `text` says what, `max` is the most."""
    comptime STORE = 2
    """The ops file could not be written."""

    var kind: Int
    var text: String
    var max: Int
    var store: Optional[OpsError]

    def __init__(out self, kind: Int, var text: String, max: Int = 0, var store: Optional[OpsError] = Optional[OpsError]()):
        self.kind = kind
        self.text = text^
        self.max = max
        self.store = store^

    @staticmethod
    def invalid(text: String) -> Self:
        return Self(Self.INVALID, text.copy())

    @staticmethod
    def capped(what: String, max: Int) -> Self:
        return Self(Self.CAPPED, what.copy(), max)

    @staticmethod
    def failed(var why: OpsError) -> Self:
        return Self(Self.STORE, String(), 0, Optional[OpsError](why^))

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.CAPPED:
            writer.write("the ops file holds at most ", self.max, " ", self.text, ": remove some, or raise the constant in ops.rs")
        elif self.kind == Self.STORE:
            writer.write(self.store.value())
        else:
            writer.write(self.text)


comptime NOT_AN_ACTION: StaticString = "the body is not an operator action"
comptime NOT_A_SERVICE: StaticString = "service is not one this coordinator manages"
comptime NOT_A_NODE: StaticString = "node_id is not a node id"
comptime NOT_HALTED: StaticString = "the service is not halted"


struct Action(Copyable, Movable):
    """An operator action: `{"action": "<name>", ...}`, the name from a closed set."""

    comptime EXCLUDE = 0
    """Takes a host out of a service: its beats are not counted and it is not ordered."""
    comptime INCLUDE = 1
    """Puts it back."""
    comptime SET_LABELS = 2
    """Replaces the labels of a host (none removes them all)."""
    comptime CLEAR_HALT = 3
    """Lifts the halt of a service: orders resume, and the report that raised it is not raised again."""

    var kind: Int
    var service: String
    var node_id: String
    var reason: String
    var labels: List[Tuple[String, String]]

    def __init__(out self, kind: Int, var service: String, var node_id: String, var reason: String):
        self.kind = kind
        self.service = service^
        self.node_id = node_id^
        self.reason = reason^
        self.labels = List[Tuple[String, String]]()


def _read_action(body: String) raises JsonError -> Action:
    var doc = parse_document(body)
    expect_object(doc, "an operator action")
    var name = read_string(required(doc, "action", True))
    if name == "exclude":
        deny_unknown(doc, field_names("action service node_id reason"))
        return Action(
            Action.EXCLUDE,
            read_string(required(doc, "service", True)),
            read_string(required(doc, "node_id", True)),
            read_string(required(doc, "reason", True)),
        )
    if name == "include":
        deny_unknown(doc, field_names("action service node_id"))
        return Action(
            Action.INCLUDE,
            read_string(required(doc, "service", True)),
            read_string(required(doc, "node_id", True)),
            String(),
        )
    if name == "set_labels":
        deny_unknown(doc, field_names("action node_id labels"))
        var labelled = Action(Action.SET_LABELS, String(), read_string(required(doc, "node_id", True)), String())
        var table = required(doc, "labels", True)
        expect_object(table, "a map")
        for i in range(table.num_members()):
            var key = String()
            var value = table.copy()
            try:
                key = table.key_at(i)
                value = table.value_at(i)
            except e:
                raise JsonError(String(e))
            for j in range(len(labelled.labels)):
                if labelled.labels[j][0] == key:
                    raise JsonError("a label key is given twice")
            labelled.labels.append((key^, read_string(value)))
        return labelled^
    if name == "clear_halt":
        deny_unknown(doc, field_names("action service reason"))
        return Action(
            Action.CLEAR_HALT,
            read_string(required(doc, "service", True)),
            String(),
            read_string(required(doc, "reason", True)),
        )
    raise JsonError("unknown variant")


def parse_action(body: String) raises OperateError -> Action:
    """The action `body` says; refused as `the body is not an operator action` when it is none (not JSON, not an object, an
    unknown action, a member the action does not know or lacks, a member of the wrong type, a label key given twice)."""
    try:
        return _read_action(body)
    except _:
        raise OperateError.invalid(String(NOT_AN_ACTION))


def _node(text: String) raises OperateError -> String:
    try:
        return HostId.parse(text).as_str()
    except _:
        raise OperateError.invalid(String(NOT_A_NODE))


def _service(services: Services, groups: OrderedMap[HostGroup], name: String) raises OperateError -> String:
    """`name` if the coordinator manages it: the rollout file defines it, or a host group lists it."""
    if services.get(name) or len(listing(groups, name)) > 0:
        return name.copy()
    raise OperateError.invalid(String(NOT_A_SERVICE))


def _reason(text: String) raises OperateError -> String:
    var found = valid_reason(text)
    if not found:
        raise OperateError.invalid("reason must be 1 to 256 bytes with no control character")
    return found.take()


def _stored(why: OpsError) -> OperateError:
    return OperateError.failed(why.copy())


def _clear_in_groups[
    B: Backend, A: AuditBy
](
    ops: OpsStore[B], groups: OrderedMap[HostGroup], held: Optional[UInt64], by: A, service: String, reason: String
) raises OperateError -> AuditEntry:
    """Clears the halt of `service` in every group of `groups` that lists it and has one standing, in one change, as `past_held`
    does, one entry for each group naming it. Answers the first. While a host holds a halt of its own (`held`), every group that
    lists the service issues a generation past it: the highest is the fleet's, whichever group its host is in."""
    var open: OpenChange[B]
    try:
        open = ops.open_change(Write.BEFORE_MEMORY)
    except why:
        raise _stored(why)
    var entries = List[AuditEntry]()
    var named = listing(groups, service)
    for i in range(len(named)):
        var marks = open.state.marks_in(Optional[GroupName](named[i].copy()), service)
        var lifted = past_held(marks, held)
        if lifted:
            open.state.put_marks_in(Optional[GroupName](named[i].copy()), service, marks^)
            entries.append(lifted_entry(by, service, Optional[GroupName](named[i].copy()), lifted.value(), reason))
    if len(entries) == 0:
        ops.abandon(open^)
        raise OperateError.invalid(String(NOT_HALTED))
    var landed: List[AuditEntry]
    try:
        landed = ops.land_many(open^, entries^)
    except why:
        raise _stored(why)
    return landed[0].copy()


def _clear_halt[
    B: Backend, A: AuditBy
](
    ops: OpsStore[B], groups: OrderedMap[HostGroup], held: Optional[UInt64], by: A, service: String, reason: String
) raises OperateError -> AuditEntry:
    if len(groups) > 0:
        return _clear_in_groups(ops, groups, held, by, service, reason)
    # Written first: a clear that cannot be written leaves the halt standing. The halt is the one standing when the change is
    # made, under the writers' lock: one read before could have been cleared by another clear since, and a halt raised after
    # that one would be cleared with the old report's acknowledgement.
    var open: OpenChange[B]
    try:
        open = ops.open_change(Write.BEFORE_MEMORY)
    except why:
        raise _stored(why)
    var marks = open.state.marks_in(Optional[GroupName](), service)
    var lifted = past_held(marks, held)
    if not lifted:
        ops.abandon(open^)
        raise OperateError.invalid(String(NOT_HALTED))
    open.state.put_marks_in(Optional[GroupName](), service, marks^)
    var entry = lifted_entry(by, service, Optional[GroupName](), lifted.value(), reason)
    try:
        return ops.land(open^, entry^)
    except why:
        raise _stored(why)


def operate_action[
    B: Backend, A: AuditBy
](
    ops: OpsStore[B],
    services: Services,
    groups: OrderedMap[HostGroup],
    held: Optional[UInt64],
    by: A,
    action: Action,
) raises OperateError -> AuditEntry:
    """Does `action` as `by` over the operations state `ops`, the services `services` and the host groups `groups` of the
    coordinator (none: a coordinator without groups). The action's fields are validated here before anything changes. `held` is
    read only by a clear of a halt (the highest generation a host holds a halt of the service under).

    Raises `OperateError.INVALID`: the action names an unknown service, a bad node id, a bad reason or bad labels, or clears a
    service that is not halted; `CAPPED`: the file holds the most; `STORE`: the file could not be written."""
    if action.kind == Action.EXCLUDE:
        var exclusion = Exclusion(_service(services, groups, action.service), _node(action.node_id), _reason(action.reason))
        var entry = AuditEntry.of(by, "exclude")
        entry.service = Optional[String](exclusion.service.copy())
        entry.node_id = Optional[String](exclusion.node_id.copy())
        entry.reason = Optional[String](exclusion.reason.copy())
        try:
            return exclude_change(ops, exclusion^, entry^)
        except refused:
            if refused.capped:
                raise OperateError.capped("exclusions (MAX_EXCLUDED)", MAX_EXCLUDED)
            raise _stored(refused.store.value())
    if action.kind == Action.INCLUDE:
        var name = _service(services, groups, action.service)
        var id = _node(action.node_id)
        var entry = AuditEntry.of(by, "include")
        entry.service = Optional[String](name.copy())
        entry.node_id = Optional[String](id.copy())
        var open: OpenChange[B]
        try:
            open = ops.open_change(Write.BEFORE_MEMORY)
        except why:
            raise _stored(why)
        var kept = List[Exclusion]()
        for i in range(len(open.state.excluded)):
            ref one = open.state.excluded[i]
            if not (one.service == name and one.node_id == id):
                kept.append(one.copy())
        open.state.excluded = kept^
        try:
            return ops.land(open^, entry^)
        except why:
            raise _stored(why)
    if action.kind == Action.SET_LABELS:
        var id = _node(action.node_id)
        var fits = len(action.labels) <= MAX_LABELS
        for i in range(len(action.labels)):
            if not (label(action.labels[i][0]) and label(action.labels[i][1])):
                fits = False
        if not fits:
            raise OperateError.invalid("labels are at most 8, each key and value 1 to 32 bytes of [a-z0-9-]")
        var entry = AuditEntry.of(by, "set_labels")
        entry.node_id = Optional[String](id.copy())
        var open: OpenChange[B]
        try:
            open = ops.open_change(Write.BEFORE_MEMORY)
        except why:
            raise _stored(why)
        if len(action.labels) == 0:
            _ = open.state.hosts.remove(id)
        else:
            if not open.state.hosts.contains(id) and len(open.state.hosts) >= MAX_HOSTS:
                ops.abandon(open^)
                raise OperateError.capped("hosts with labels (MAX_HOSTS)", MAX_HOSTS)
            var labels = OrderedMap[String]()
            for i in range(len(action.labels)):
                _ = labels.insert(action.labels[i][0], action.labels[i][1])
            _ = open.state.hosts.insert(id, HostOps(labels^))
        try:
            return ops.land(open^, entry^)
        except why:
            raise _stored(why)
    var name = _service(services, groups, action.service)
    var said = _reason(action.reason)
    return _clear_halt(ops, groups, held, by, name, said)


def operate_as[
    B: Backend, S: Seams, A: AuditBy
](c: Coordinator[B], mut seams: S, by: A, body: String) raises OperateError -> AuditEntry:
    """`Coordinator::operate_as`: does the operator action in `body` as `by`, whom the transport has already identified, and
    answers the audit entry it made. After a clear of a halt the hosts that hold a halt of their own and last reported its
    refusal are set aside (they are ordered the version again once the generation the clear issued lifts the halt), and after any
    action the hosts the action took out of a service stop being counted in it."""
    var action = parse_action(body)
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    var held = Optional[UInt64]()
    if action.kind == Action.CLEAR_HALT:
        held = c.core.held_halt(seams, action.service)
    var entry = operate_action(c.core.ops, c.core.services, groups, held, by, action)
    if action.kind == Action.CLEAR_HALT:
        c.core.set_aside_halted(seams, action.service)
    c.core.reconcile_services(seams)
    return entry^
