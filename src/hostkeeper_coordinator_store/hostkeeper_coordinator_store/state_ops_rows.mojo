# =============================================================================
# state_ops_rows.mojo -- the operations state as the rows of `0001`'s tables, and the tables' descriptors.
# =============================================================================
#
# The port of the operations half of crates/hostkeeper-coordinator/src/store/postgres/state.rs: the `OPS` descriptors
# (`ops_tables`), the spellings the tables' CHECKs allow (`hold_scope_name`, `hold_scope_target`, `entry_name`,
# `origin_name`) and `ops_rows`. Each table is written in the order of the list (a row a later table refers to first)
# and the code's lists that keep an order have a `position` column. A per-service entry whose every field is at its
# default is not stored: a load reads it as absent, which the code reads as the default. The audit ring is not stored
# apart: a load fills it from the newest rows of `audit`. The reverse, `ops_of`, is in state_ops_of.mojo.
#
# Differences from the Rust code: the `OPS` constant is the function `ops_tables`, and the first row of a key stands
# (`_first`) as `entry(key).or_insert(values)` does, in a `Rows` of each table that is put into `Tables` at the end.
# `Platform.MACOS_ARM64` is written as `darwin-arm64`, the spelling hostkeeper-wire gives it, which a load refuses
# (a record states no such platform), as in Rust.
# =============================================================================

from hostkeeper_config.platform import Platform

from hostkeeper_coordinator_store.assignment import Entry, ServiceAssignments
from hostkeeper_coordinator_store.at import int_of
from hostkeeper_coordinator_store.errors import StoreError
from hostkeeper_coordinator_store.halts import HaltOrigin
from hostkeeper_coordinator_store.holds import HoldScope
from hostkeeper_coordinator_store.ops_cells import force_val, publishers_val, report_val
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ordered import OrderedSet
from hostkeeper_coordinator_store.rollouts import Rollout
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Table, Tables, Val
from hostkeeper_coordinator_store.rows_groups_ops import (
    MIN_VERSIONS,
    ROLLOUT_DONE,
    ROLLOUTS,
    SERVICES,
    insert_marks,
)
from hostkeeper_coordinator_store.rows_maintenance import hosts_table, insert_runs, runs_table
from hostkeeper_coordinator_store.table_of import table_of


def ops_tables() -> List[Table]:
    """The operations state's tables, the host groups' (`0008`) and the maintenance runs' (`0029`) last."""
    var out = List[Table]()
    out.append(
        table_of(
            "services",
            "service",
            "last_good:t halt_generation:i force_generation:i uninstall_generation:i force:j repository:t"
            " trusted_publishers:j",
        )
    )
    out.append(table_of("bad_versions", "service version", "by_force:b position:i"))
    out.append(table_of("failure_acks", "service node_id", "report:j position:i"))
    out.append(table_of("host_labels", "node_id key", "value:t"))
    out.append(table_of("exclusions", "service node_id", "reason:t position:i"))
    out.append(table_of("holds", "service scope target", "reason:t by_name:t at_unix:i position:i"))
    out.append(table_of("assignments", "service scope target", "entry:t"))
    out.append(table_of("min_versions", "service scope target", "version:t"))
    out.append(table_of("uninstall_intents", "service node_id", "generation:i"))
    out.append(
        table_of(
            "inventory",
            "host_id",
            "role:t data_macs:x bmc_mac:t serial:t notes:t by_name:t at_unix:i position:i approve_until_unix:i"
            " used_request_id:t used_unix:i platform:t host_group:t",
        )
    )
    out.append(table_of("halts", "service", "node_id:t check_name:t target:t origin:t report:j"))
    out.append(table_of("halt_reports", "service kind node_id", "target:t report:j position:i"))
    out.append(table_of("rollouts", "service", "version:t entered:i paused_by:t paused_reason:t"))
    out.append(table_of("rollout_done", "service node_id", ""))
    out.append(MIN_VERSIONS())
    out.append(SERVICES())
    out.append(ROLLOUTS())
    out.append(ROLLOUT_DONE())
    out.append(runs_table())
    out.append(hosts_table())
    return out^


def hold_scope_name(scope: HoldScope) -> String:
    """The spelling of a hold's scope."""
    if scope.kind == HoldScope.HOST:
        return String("host")
    if scope.kind == HoldScope.ROLE:
        return String("role")
    return String("fleet")


def hold_scope_target(scope: HoldScope) -> String:
    """The target of a hold's scope: the host or the role, empty for the fleet."""
    if scope.kind == HoldScope.FLEET:
        return String()
    return scope.target.copy()


def entry_name(entry: Entry) -> String:
    """The spelling of an assignment's entry."""
    return entry.as_str()


def origin_name(origin: HaltOrigin) -> String:
    """The spelling of a halt's origin."""
    return origin.as_str()


def platform_name(platform: Optional[Platform]) -> String:
    """The spelling of a record's platform, empty for none."""
    if not platform:
        return String()
    if platform.value() == Platform.MACOS_ARM64:
        return String("darwin-arm64")
    return platform.value().as_str()


def _first(mut rows: Rows, var key: List[KeyVal], var values: List[Val]):
    """The first of a key the code holds twice stands, as the file's first line would."""
    if not rows.contains(key):
        _ = rows.insert(key^, values^)


def _k1(a: String) -> List[KeyVal]:
    return [KeyVal.text(a)]


def _k2(a: String, b: String) -> List[KeyVal]:
    return [KeyVal.text(a), KeyVal.text(b)]


def _k3(a: String, b: String, c: String) -> List[KeyVal]:
    return [KeyVal.text(a), KeyVal.text(b), KeyVal.text(c)]


def _none_if_empty(text: String) -> Optional[String]:
    if text.byte_length() == 0:
        return Optional[String]()
    return Optional[String](text.copy())


def ops_rows(state: OpsState) raises StoreError -> Tables:
    """The rows of the operations state `state`, its ring left out.

    Raises `StoreError`'s `IO`: a counter is above what the database keeps."""
    var services = Rows()
    var bad_versions = Rows()
    var failure_acks = Rows()
    var host_labels = Rows()
    var exclusions = Rows()
    var holds = Rows()
    var assignments = Rows()
    var min_versions = Rows()
    var uninstall_intents = Rows()
    var inventory = Rows()
    var halts = Rows()
    var halt_reports = Rows()
    var rollouts = Rows()
    var rollout_done = Rows()
    var names = OrderedSet()
    for i in range(len(state.services)):
        _ = names.insert(state.services.key_at(i))
    for i in range(len(state.assignments)):
        _ = names.insert(state.assignments.key_at(i))
    for n in range(len(names)):
        var service = names.key_at(n)
        var marks = state.services.get(service).or_else(ServiceOps())
        var assigned = state.assignments.get(service).or_else(ServiceAssignments())
        var last_good = Optional[String]()
        if marks.last_good:
            last_good = Optional[String](marks.last_good.value().as_str())
        var repository = Optional[String]()
        if marks.repository:
            repository = Optional[String](marks.repository.value().copy())
        var row = List[Val]()
        row.append(Val.text_or_null(last_good^))
        row.append(Val.integer(int_of(marks.halt_generation)))
        row.append(Val.integer(int_of(marks.force_generation)))
        row.append(Val.integer(int_of(assigned.uninstall_generation)))
        row.append(force_val(marks.force))
        row.append(Val.text_or_null(repository^))
        row.append(publishers_val(marks.trusted_publishers))
        var is_default = (
            row[0] == Val.null()
            and row[1] == Val.integer(0)
            and row[2] == Val.integer(0)
            and row[3] == Val.integer(0)
            and row[4] == Val.null()
            and row[5] == Val.null()
            and row[6] == Val.null()
        )
        if not is_default:
            _first(services, _k1(service), row^)
        for position in range(len(marks.bad)):
            var version = marks.bad[position].copy()
            var by_force = False
            for forced in marks.bad_by_force:
                if forced == version:
                    by_force = True
            _first(
                bad_versions,
                _k2(service, version.as_str()),
                [Val.boolean(by_force), Val.integer(Int64(position))],
            )
        for position in range(len(marks.failure_acked)):
            ref ack = marks.failure_acked[position]
            _first(
                failure_acks,
                _k2(service, ack.node_id),
                [Val.json(ack.report.to_json()), Val.integer(Int64(position))],
            )
        if marks.halt:
            ref halt = marks.halt.value()
            _first(
                halts,
                _k1(service),
                [
                    Val.text(halt.node_id),
                    Val.text(halt.check),
                    Val.text(halt.target.as_str()),
                    Val.text(origin_name(halt.origin)),
                    report_val(halt.report),
                ],
            )
        for round in range(2):
            var kind = String("acked") if round == 0 else String("seen")
            var list = marks.halt_acked.copy() if round == 0 else marks.halt_seen.copy()
            for position in range(len(list)):
                ref ack = list[position]
                _first(
                    halt_reports,
                    _k3(service, kind, ack.node_id),
                    [Val.text(ack.target.as_str()), report_val(ack.report), Val.integer(Int64(position))],
                )
        for round in range(2):
            var scope = String("role") if round == 0 else String("host")
            var entries = assigned.roles.copy() if round == 0 else assigned.hosts.copy()
            for e in range(len(entries)):
                _first(
                    assignments,
                    _k3(service, scope, entries.key_at(e)),
                    [Val.text(entry_name(entries.value_at(e)))],
                )
        for round in range(2):
            var scope = String("role") if round == 0 else String("host")
            var versions = assigned.role_min_versions.copy() if round == 0 else assigned.host_min_versions.copy()
            for v in range(len(versions)):
                _first(
                    min_versions,
                    _k3(service, scope, versions.key_at(v)),
                    [Val.text(versions.value_at(v).as_str())],
                )
        for u in range(len(assigned.uninstall)):
            _first(
                uninstall_intents,
                _k2(service, assigned.uninstall.key_at(u)),
                [Val.integer(int_of(assigned.uninstall.value_at(u)))],
            )
    for h in range(len(state.hosts)):
        var node = state.hosts.key_at(h)
        var labels = state.hosts.value_at(h).labels.copy()
        for l in range(len(labels)):
            _first(host_labels, _k2(node, labels.key_at(l)), [Val.text(labels.value_at(l))])
    for position in range(len(state.excluded)):
        ref exclusion = state.excluded[position]
        _first(
            exclusions,
            _k2(exclusion.service, exclusion.node_id),
            [Val.text(exclusion.reason), Val.integer(Int64(position))],
        )
    for position in range(len(state.holds)):
        ref hold = state.holds[position]
        _first(
            holds,
            _k3(hold.service, hold_scope_name(hold.scope), hold_scope_target(hold.scope)),
            [
                Val.text(hold.reason),
                Val.text(hold.by),
                Val.integer(int_of(hold.at_unix)),
                Val.integer(Int64(position)),
            ],
        )
    for position in range(len(state.inventory)):
        ref record = state.inventory[position]
        var used_request = Optional[String]()
        var used_at = Val.null()
        if record.used:
            used_request = Optional[String](record.used.value().request_id.copy())
            used_at = Val.integer(int_of(record.used.value().at_unix))
        var values = List[Val]()
        values.append(Val.text(record.role))
        values.append(Val.texts(record.data_macs.copy()))
        values.append(Val.text(record.bmc_mac))
        values.append(Val.text(record.serial))
        values.append(Val.text(record.notes))
        values.append(Val.text(record.by))
        values.append(Val.integer(int_of(record.at_unix)))
        values.append(Val.integer(Int64(position)))
        values.append(Val.integer(int_of(record.approve_until_unix)))
        values.append(Val.text_or_null(used_request^))
        values.append(used_at^)
        values.append(Val.text(platform_name(record.platform)))
        values.append(Val.text_or_null(_none_if_empty(record.host_group)))
        _first(inventory, _k1(record.host_id), values^)
    for r in range(len(state.rollouts)):
        var service = state.rollouts.key_at(r)
        var rollout = state.rollouts.value_at(r)
        if rollout == Rollout():
            continue
        var by = Optional[String]()
        var reason = Optional[String]()
        if rollout.paused:
            by = Optional[String](rollout.paused.value().by.copy())
            reason = Optional[String](rollout.paused.value().reason.copy())
        var version = Optional[String]()
        if rollout.version:
            version = Optional[String](rollout.version.value().as_str())
        _first(
            rollouts,
            _k1(service),
            [
                Val.text_or_null(version^),
                Val.integer(Int64(rollout.entered)),
                Val.text_or_null(by^),
                Val.text_or_null(reason^),
            ],
        )
        for node in rollout.done.keys():
            _first(rollout_done, _k2(service, node), List[Val]())
    var tables = Tables()
    for table in ops_tables():
        _ = tables.insert(table.name, Rows())
    _ = tables.insert("services", services^)
    _ = tables.insert("bad_versions", bad_versions^)
    _ = tables.insert("failure_acks", failure_acks^)
    _ = tables.insert("host_labels", host_labels^)
    _ = tables.insert("exclusions", exclusions^)
    _ = tables.insert("holds", holds^)
    _ = tables.insert("assignments", assignments^)
    _ = tables.insert("min_versions", min_versions^)
    _ = tables.insert("uninstall_intents", uninstall_intents^)
    _ = tables.insert("inventory", inventory^)
    _ = tables.insert("halts", halts^)
    _ = tables.insert("halt_reports", halt_reports^)
    _ = tables.insert("rollouts", rollouts^)
    _ = tables.insert("rollout_done", rollout_done^)
    insert_marks(state.host_groups, tables)
    insert_runs(state.maintenance_runs, tables)
    return tables^
