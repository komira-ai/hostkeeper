# =============================================================================
# group_uninstall.mojo -- the uninstall intents a change of a host group writes and cancels.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/group_uninstall.rs: the intents of `OpsState.assignments` (`uninstall`,
# `uninstall_generation`), the ones an `Unassign` with `uninstall` writes, so that their order ids, their settling at the host's
# heartbeat and their audit stay what they are (intents.mojo).
#
# A change writes the intents of the packages a host runs and its group no longer lists, all in one commit. Each package's
# intents are given a generation above every generation any package has been given, the first package of the change the lowest:
# the order the caller gives the packages in is the order of the generations, and a host's intents are carried out lowest first,
# so a package listed after the one it configures goes first.
#
# Differences from the Rust: the packages are a `List` where the Rust takes an iterator; `Wanted` is a struct where the Rust's is
# a pair.
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.assignment import ServiceAssignments
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.fleet import Fleet

from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.intents import CANCELLED


struct Wanted(Copyable, Movable):
    """A package, and the hosts to uninstall it from, by node id."""

    var package: String
    var hosts: List[String]

    def __init__(out self, package: String, var hosts: List[String]):
        self.package = package.copy()
        self.hosts = hosts^


def listed_by(fleet: Fleet, packages: List[String], hosts: List[HostId]) -> List[Wanted]:
    """For each of `packages`, in the order given, the hosts among `hosts` whose last heartbeat lists it; a package no host
    lists is left out."""
    var out = List[Wanted]()
    for i in range(len(packages)):
        var listing = List[String]()
        for j in range(len(hosts)):
            if fleet.lists(hosts[j], packages[i]):
                listing.append(hosts[j].as_str())
        if len(listing) != 0:
            out.append(Wanted(packages[i], listing^))
    return out^


def order_uninstalls(mut state: OpsState, wanted: List[Wanted]):
    """Records an uninstall intent of each package of `wanted` for each of its hosts, the packages' generations rising in the
    order given, above every generation the state has given."""
    var generation = UInt64(0)
    for i in range(len(state.assignments)):
        var held = state.assignments.value_at(i).uninstall_generation
        if held > generation:
            generation = held
    for i in range(len(wanted)):
        generation += 1
        var entries = state.assignments.get(wanted[i].package).or_else(ServiceAssignments())
        entries.uninstall_generation = generation
        for j in range(len(wanted[i].hosts)):
            _ = entries.uninstall.insert(wanted[i].hosts[j], generation)
        _ = state.assignments.insert(wanted[i].package, entries^)


def _retain_held(mut state: OpsState):
    """Drops the services whose assignments hold nothing."""
    var kept = OrderedMap[ServiceAssignments]()
    for i in range(len(state.assignments)):
        var entries = state.assignments.value_at(i)
        if not entries.is_empty():
            _ = kept.insert(state.assignments.key_at(i), entries^)
    state.assignments = kept^


def _cancelled(package: String, node_id: String) -> AuditEntry:
    """The audit entry of an intent cancelled, by the coordinator."""
    var entry = AuditEntry.new(String(COORDINATOR), String(CANCELLED))
    entry.service = Optional[String](package)
    entry.node_id = Optional[String](node_id)
    return entry^


def cancel_all_uninstalls(mut state: OpsState, hosts: List[String]) -> List[AuditEntry]:
    """Drops every uninstall intent of `hosts`, for a host put in no group, and answers the audit entries of those dropped,
    `uninstall_cancelled` by the coordinator, naming no group."""
    var cancelled = List[AuditEntry]()
    for i in range(len(state.assignments)):
        var package = state.assignments.key_at(i)
        var entries = state.assignments.value_at(i)
        var changed = False
        for j in range(len(hosts)):
            if entries.uninstall.remove(hosts[j]):
                changed = True
                cancelled.append(_cancelled(package, hosts[j]))
        if changed:
            state.assignments.set_value_at(i, entries^)
    _retain_held(state)
    return cancelled^


def cancel_uninstalls(
    mut state: OpsState, group: String, packages: List[String], hosts: List[String]
) -> List[AuditEntry]:
    """Drops the uninstall intents of `hosts` for `packages`, and answers the audit entries of those dropped,
    `uninstall_cancelled` by the coordinator, in the order of `packages` and then of `hosts`; each names `group`, the group the
    change that cancels it is of."""
    var cancelled = List[AuditEntry]()
    for i in range(len(packages)):
        var held = state.assignments.get(packages[i])
        if not held:
            continue
        var entries = held.take()
        for j in range(len(hosts)):
            if entries.uninstall.remove(hosts[j]):
                var entry = _cancelled(packages[i], hosts[j])
                entry.host_group = Optional[String](group)
                cancelled.append(entry^)
        _ = state.assignments.insert(packages[i], entries^)
    _retain_held(state)
    return cancelled^
