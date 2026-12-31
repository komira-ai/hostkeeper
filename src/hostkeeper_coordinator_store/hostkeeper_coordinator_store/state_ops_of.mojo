# =============================================================================
# state_ops_of.mojo -- the operations state the rows of `0001`'s tables hold.
# =============================================================================
#
# The port of `ops_of` of crates/hostkeeper-coordinator/src/store/postgres/state.rs: the operations state the rows
# hold, its ring left empty: every value parsed again, a row that does not parse refused, naming its table and its key.
# The tables are read in the order of the Rust function, so a state with several bad rows names the same one. The
# other direction, `ops_rows`, is in state_ops_rows.mojo.
#
# Differences from the Rust code: the lists the code keeps in order (`bad`, `failure_acked`, `halt_acked`,
# `halt_seen`, `excluded`, `holds`, `inventory`) are collected with their positions into parallel lists and put in
# order by a stable sort (`sort_order`, and `_by_service` for those kept per service); a map hands out copies, so an
# entry is read (`_service`), changed and put back.
# =============================================================================

from hostkeeper_config.platform import Platform
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import UpdateResult

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store.assignment import Entry, ServiceAssignments
from hostkeeper_coordinator_store.at import At
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.halts import FailureAck, Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_coordinator_store.ops_cells import acks_at, force_at, halt_at, publishers_at, report_at
from hostkeeper_coordinator_store.ops_state import Exclusion, HostOps, OpsState, ServiceOps
from hostkeeper_coordinator_store.ordered import key_less
from hostkeeper_coordinator_store.rollouts import Pause, Rollout
from hostkeeper_coordinator_store.rows import Rows, Tables, Val, rows_in
from hostkeeper_coordinator_store.rows_groups_ops import marks_of
from hostkeeper_coordinator_store.rows_maintenance import runs_of, sort_order


def _at(tables: Tables, name: String, i: Int) -> At:
    """The `i`-th row of the table `name`."""
    var rows = rows_in(tables, name)
    return At(name, rows.key_at(i), rows.value_at(i))


def _count(tables: Tables, name: String) -> Int:
    return len(rows_in(tables, name))


def _service(state: OpsState, name: String) -> ServiceOps:
    """The marks of `name`, at their default when none are held."""
    return state.services.get(name).or_else(ServiceOps())


def _assigned(state: OpsState, name: String) -> ServiceAssignments:
    """The assignments of `name`, at their default when none are held."""
    return state.assignments.get(name).or_else(ServiceAssignments())


def _by_service(services: List[String], positions: List[Int64]) -> List[Int]:
    """The indices of the rows in the order of their service, then of their position, equal ones in their own order."""
    var order = List[Int]()
    for i in range(len(services)):
        var low = 0
        var high = len(order)
        while low < high:
            var middle = (low + high) // 2
            var m = order[middle]
            var after = key_less(services[i], services[m]) or (
                services[i] == services[m] and positions[i] < positions[m]
            )
            if after:
                high = middle
            else:
                low = middle + 1
        order.insert(low, i)
    return order^


def _parse_version(at: At, text: String) raises OpsError -> Version:
    """The version `text` spells, or the row refused with the parser's words."""
    try:
        return Version.parse(text)
    except e:
        raise at.no(String(e))


def _unknown(at: At, what: String, name: String) -> OpsError:
    return at.no(String("the ") + what + " " + debug_str(name) + " is not one this build reads")


def _read_services(tables: Tables, mut state: OpsState) raises OpsError:
    for i in range(_count(tables, "services")):
        var at = _at(tables, "services", i)
        var service = at.key(0)
        var marks = _service(state, service)
        marks.last_good = at.version(0)
        marks.halt_generation = at.count(1)
        marks.force_generation = at.count(2)
        marks.force = force_at(at, 4)
        marks.repository = at.text(5)
        marks.trusted_publishers = publishers_at(at, 6)
        _ = state.services.insert(service, marks^)
        var uninstall = at.count(3)
        if uninstall != 0:
            var assigned = _assigned(state, service)
            assigned.uninstall_generation = uninstall
            _ = state.assignments.insert(service, assigned^)


def _read_bad_versions(tables: Tables, mut state: OpsState) raises OpsError:
    var services = List[String]()
    var positions = List[Int64]()
    var versions = List[Version]()
    var forced = List[Bool]()
    for i in range(_count(tables, "bad_versions")):
        var at = _at(tables, "bad_versions", i)
        var version = _parse_version(at, at.key(1))
        var by_force = False
        if len(at.values) > 0 and at.values[0].kind == Val.BOOL:
            by_force = at.values[0].bool_value
        services.append(at.key(0))
        positions.append(at.position(1))
        versions.append(version^)
        forced.append(by_force)
    for i in _by_service(services, positions):
        var marks = _service(state, services[i])
        if forced[i]:
            marks.bad_by_force.append(versions[i].copy())
        marks.bad.append(versions[i].copy())
        _ = state.services.insert(services[i], marks^)


def _read_failure_acks(tables: Tables, mut state: OpsState) raises OpsError:
    var services = List[String]()
    var positions = List[Int64]()
    var acks = List[FailureAck]()
    for i in range(_count(tables, "failure_acks")):
        var at = _at(tables, "failure_acks", i)
        var report = report_at(at, 0)
        if not report:
            raise at.no("the report is empty")
        services.append(at.key(0))
        positions.append(at.position(1))
        acks.append(FailureAck(at.key(1), report.take()))
    for i in _by_service(services, positions):
        var marks = _service(state, services[i])
        marks.failure_acked.append(acks[i].copy())
        _ = state.services.insert(services[i], marks^)


def _read_labels_and_lists(tables: Tables, mut state: OpsState) raises OpsError:
    for i in range(_count(tables, "host_labels")):
        var at = _at(tables, "host_labels", i)
        var node = at.key(0)
        var host = state.hosts.get(node).or_else(HostOps())
        _ = host.labels.insert(at.key(1), at.required(0))
        _ = state.hosts.insert(node, host^)
    var positions = List[Int64]()
    var excluded = List[Exclusion]()
    for i in range(_count(tables, "exclusions")):
        var at = _at(tables, "exclusions", i)
        positions.append(at.position(1))
        excluded.append(Exclusion(at.key(0), at.key(1), at.required(0)))
    state.excluded = List[Exclusion]()
    for i in sort_order(positions):
        state.excluded.append(excluded[i].copy())
    var hold_positions = List[Int64]()
    var holds = List[HoldMark]()
    for i in range(_count(tables, "holds")):
        var at = _at(tables, "holds", i)
        var target = at.key(2)
        var name = at.key(1)
        var scope: HoldScope
        if name == "host":
            scope = HoldScope.host(target)
        elif name == "role":
            scope = HoldScope.role(target)
        elif name == "fleet":
            scope = HoldScope.fleet()
        else:
            raise at.no(String("the scope ") + debug_str(name) + " is not one this build reads")
        hold_positions.append(at.position(3))
        holds.append(HoldMark(at.key(0), scope^, at.required(0), at.required(1), at.count(2)))
    state.holds = List[HoldMark]()
    for i in sort_order(hold_positions):
        state.holds.append(holds[i].copy())


def _read_assignments(tables: Tables, mut state: OpsState) raises OpsError:
    for i in range(_count(tables, "assignments")):
        var at = _at(tables, "assignments", i)
        var name = at.required(0)
        var entry: Entry
        if name == "include":
            entry = Entry.INCLUDE
        elif name == "exclude":
            entry = Entry.EXCLUDE
        else:
            raise _unknown(at, "entry", name)
        var service = at.key(0)
        var assigned = _assigned(state, service)
        var scope = at.key(1)
        if scope == "role":
            _ = assigned.roles.insert(at.key(2), entry)
        elif scope == "host":
            _ = assigned.hosts.insert(at.key(2), entry)
        else:
            raise _unknown(at, "scope", scope)
        _ = state.assignments.insert(service, assigned^)
    for i in range(_count(tables, "min_versions")):
        var at = _at(tables, "min_versions", i)
        var version = at.version(0)
        if not version:
            raise at.no("the version is empty")
        var service = at.key(0)
        var assigned = _assigned(state, service)
        var scope = at.key(1)
        if scope == "role":
            _ = assigned.role_min_versions.insert(at.key(2), version.take())
        elif scope == "host":
            _ = assigned.host_min_versions.insert(at.key(2), version.take())
        else:
            raise _unknown(at, "scope", scope)
        _ = state.assignments.insert(service, assigned^)
    for i in range(_count(tables, "uninstall_intents")):
        var at = _at(tables, "uninstall_intents", i)
        var generation = at.count(0)
        var service = at.key(0)
        var assigned = _assigned(state, service)
        _ = assigned.uninstall.insert(at.key(1), generation)
        _ = state.assignments.insert(service, assigned^)


def _read_inventory(tables: Tables, mut state: OpsState) raises OpsError:
    var positions = List[Int64]()
    var records = List[InventoryRecord]()
    for i in range(_count(tables, "inventory")):
        var at = _at(tables, "inventory", i)
        if not (1 < len(at.values) and at.values[1].kind == Val.TEXTS):
            raise at.no("the data MACs are not a list")
        var macs = at.values[1].texts_value.copy()
        var request_id = at.text(9)
        var used = Optional[RecordUse]()
        var kind = at.values[10].kind if 10 < len(at.values) else UInt8(255)
        if Bool(request_id) and kind == Val.INT:
            used = Optional[RecordUse](RecordUse(request_id.take(), at.count(10)))
        elif (not Bool(request_id)) and kind == Val.NULL:
            pass
        else:
            raise at.no("a record's use is half there")
        var name = at.required(11)
        var platform = Optional[Platform]()
        if name == "linux-x86_64":
            platform = Optional[Platform](Platform.LINUX_X86_64)
        elif name == "linux-arm64":
            platform = Optional[Platform](Platform.LINUX_ARM64)
        elif name != "":
            raise at.no(String("the platform ") + debug_str(name) + " is not one a record states")
        positions.append(at.position(7))
        records.append(
            InventoryRecord(
                at.key(0),
                at.required(0),
                at.text(12).or_else(String()),
                macs^,
                at.required(2),
                at.required(3),
                at.required(4),
                at.required(5),
                at.count(6),
                at.count(8),
                used^,
                platform^,
            )
        )
    state.inventory = List[InventoryRecord]()
    for i in sort_order(positions):
        state.inventory.append(records[i].copy())


def _read_halts(tables: Tables, mut state: OpsState) raises OpsError:
    for i in range(_count(tables, "halts")):
        var at = _at(tables, "halts", i)
        var name = at.required(3)
        var origin: HaltOrigin
        if name == "hook":
            origin = HaltOrigin.HOOK
        elif name == "updater":
            origin = HaltOrigin.UPDATER
        elif name == "operator":
            origin = HaltOrigin.OPERATOR
        else:
            raise _unknown(at, "origin", name)
        var node_id = at.required(0)
        var check = at.required(1)
        var target = at.version(2)
        if not target:
            raise at.no("the target is empty")
        var halt = Halt(node_id^, check^, target.take(), report_at(at, 4), origin)
        var service = at.key(0)
        var marks = _service(state, service)
        marks.halt = Optional[Halt](halt^)
        _ = state.services.insert(service, marks^)
    var services = List[String]()
    var kinds = List[String]()
    var positions = List[Int64]()
    var acks = List[HaltAck]()
    for i in range(_count(tables, "halt_reports")):
        var at = _at(tables, "halt_reports", i)
        var kind = at.key(1)
        if kind != "acked" and kind != "seen":
            raise _unknown(at, "kind", kind)
        var target = at.version(0)
        if not target:
            raise at.no("the target is empty")
        var ack = HaltAck(at.key(2), target.take(), report_at(at, 1))
        services.append(at.key(0))
        kinds.append(kind^)
        positions.append(at.position(2))
        acks.append(ack^)
    for i in _by_service(services, positions):
        var marks = _service(state, services[i])
        if kinds[i] == "acked":
            marks.halt_acked.append(acks[i].copy())
        else:
            marks.halt_seen.append(acks[i].copy())
        _ = state.services.insert(services[i], marks^)


def _read_rollouts(tables: Tables, mut state: OpsState) raises OpsError:
    for i in range(_count(tables, "rollouts")):
        var at = _at(tables, "rollouts", i)
        var entered = at.count(1)
        var by = at.text(2)
        var reason = at.text(3)
        var paused = Optional[Pause]()
        if Bool(by) and Bool(reason):
            paused = Optional[Pause](Pause(by.take(), reason.take()))
        var service = at.key(0)
        var version = at.version(0)
        if entered > UInt64(UInt32.max):
            raise at.no("the stages entered are too many")
        var rollout = Rollout()
        rollout.version = version^
        rollout.entered = UInt32(entered)
        rollout.paused = paused^
        _ = state.rollouts.insert(service, rollout^)
    for i in range(_count(tables, "rollout_done")):
        var at = _at(tables, "rollout_done", i)
        var service = at.key(0)
        var rollout = state.rollouts.get(service).or_else(Rollout())
        _ = rollout.done.insert(at.key(1))
        _ = state.rollouts.insert(service, rollout^)


def ops_of(tables: Tables) raises OpsError -> OpsState:
    """The operations state the rows `tables` hold, its ring left empty: every value parsed again, a row that does not
    parse refused, naming its table and its key.

    Raises `OpsError.INVALID`: a row holds what this build cannot read."""
    var state = OpsState()
    _read_services(tables, state)
    _read_bad_versions(tables, state)
    _read_failure_acks(tables, state)
    _read_labels_and_lists(tables, state)
    _read_assignments(tables, state)
    _read_inventory(tables, state)
    _read_halts(tables, state)
    _read_rollouts(tables, state)
    state.host_groups = marks_of(tables)
    state.maintenance_runs = runs_of(tables)
    return state^
