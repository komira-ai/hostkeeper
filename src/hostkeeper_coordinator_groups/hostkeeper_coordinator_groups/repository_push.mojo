# =============================================================================
# repository_push.mojo -- the repositories the coordinator sends a host, and what `Hosts.Get` shows of them.
# =============================================================================
#
# The port of the `impl Coordinator` of crates/hostkeeper-coordinator/src/repository_push.rs (docs/design/
# packages-repositories.md, section 3.2); what a daemon reported (`Report`, `Reports`) is repository_report.mojo's.
#
# The set a host needs is the repositories of the services assigned to it and not excluded, and of those it announced (`needed`).
# It is sent, whole, in the answer to a heartbeat over gRPC (`repository_set`) when it names at least one repository and at most
# `MAX_SET`, the registry holds every one, and the host's report holds neither the set's digest in force nor that digest refused. A
# host that does not announce the feature, a host that beats over the JSON route and a Mac are sent nothing and shown nothing.
#
# The set is made for the host, by its group (`host_group`): each entry goes through `for_host`, so a private repository reaches a
# host only when its suites list the host's group, with that group as its one suite and without its credential file; one that
# does not list it is left out and the rest is sent. A private repository is sent only to a daemon that announced
# `PRIVATE_FEATURE` (it mirrors); a set made of nothing a host may be sent is not sent. The digest is the digest of the host's own
# set.
#
# Differences from the Rust: a call takes the `Seams` the placement of a host by its group is asked through (`basis_of`), where
# the Rust asks its `Coordinator`; the fleet a `show_repositories` reads is the one its caller gives, and `Hosts.List` and
# `Hosts.Get` themselves are step H11's.
# =============================================================================

from hostkeeper_proto.agent import HeartbeatRequest, RepositorySet
from hostkeeper_proto.operator import Host as ProtoHost
from hostkeeper_proto.repositories import HostRepositories
from hostkeeper_proto.release import Repository
from hostkeeper_wire import HostId, Identity

from hostkeeper_release.registry import MAX_SET, for_host, is_private
from hostkeeper_release.registry_files import repositories_digest

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SSet

from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_assign import repository_of_state
from hostkeeper_coordinator_groups.repository_report import FEATURE, PRIVATE_FEATURE, Report, report_of


struct PlannedSet(Copyable, Movable):
    """The set a host would be sent, if it needs one the registry can make."""

    var digest: String
    var entries: List[Repository]

    def __init__(out self, var digest: String, var entries: List[Repository]):
        self.digest = digest^
        self.entries = entries^


struct Plan(Movable):
    """What the registry makes of a host's needs."""

    var named: List[String]
    """The repositories its services name."""
    var unregistered: List[String]
    """Those the registry does not hold."""
    var set: Optional[PlannedSet]
    """The set it would be sent, if it needs one the registry can make: its digest and entries."""
    var generation: UInt64
    """The registry's generation the set is made at."""

    def __init__(
        out self,
        var named: List[String],
        var unregistered: List[String],
        var set: Optional[PlannedSet],
        generation: UInt64,
    ):
        self.named = named^
        self.unregistered = unregistered^
        self.set = set^
        self.generation = generation


def host_group(id: HostId, role: String) -> String:
    """The group of the host `id`, whose certificate names `role`: the role. A coordinator that holds host groups judges a
    request to read a repository by `group_of` of repository_serve.mojo instead (`host_group` of repository_serve.rs)."""
    return role.copy()


def needed[
    B: Backend, S: Seams
](c: Coordinator[B], seams: S, fleet: Fleet, id: HostId) -> List[String]:
    """The names of the repositories the host `id` needs: those of the services assigned to it and not excluded, and of the
    services it announced. In group mode the services placed on it are the packages of its group, not what the rollout file and
    the assignments place."""
    var grouped = c.core.in_group_mode()
    var state = c.core.ops.state()
    var names = SSet()
    if grouped:
        var basis = seams.basis_of(id, c.core.services.copy(), grouped)
        var defs = basis.services.defs()
        for i in range(len(defs)):
            _ = names.add(repository_of_state(c.core.services, state, defs[i].name))
    var of_file = c.core.services.defs()
    for i in range(len(of_file)):
        ref def_ = of_file[i]
        if (not grouped and fleet.is_assigned(def_, id) and not fleet.is_excluded(def_.name, id)) or fleet.lists(
            id, def_.name
        ):
            _ = names.add(repository_of_state(c.core.services, state, def_.name))
    return names.keys()


def for_group(entries: List[Repository], group: String, private: Bool) -> List[Repository]:
    """The entries of `entries` the host of `group` is sent: every public one, and the private ones when its daemon reads them
    (`private`), as `for_host` makes them."""
    var out = List[Repository]()
    for i in range(len(entries)):
        if is_private(entries[i]) and not private:
            continue
        var sent = for_host(entries[i], group)
        if sent:
            out.append(sent.take())
    return out^


def repository_plan[
    B: Backend, S: Seams
](c: Coordinator[B], seams: S, fleet: Fleet, id: HostId) -> Plan:
    """What the registry makes of the needs of the host `id`."""
    var named = needed(c, seams, fleet, id)
    var group = host_group(id, fleet.role_in(String(), id))
    var private = fleet.announced(id, String(PRIVATE_FEATURE))
    var registry = c.core.desired.repositories()
    var unregistered = List[String]()
    for i in range(len(named)):
        if not registry.get(named[i]):
            unregistered.append(named[i].copy())
    var set = Optional[PlannedSet]()
    if len(unregistered) == 0 and len(named) > 0 and len(named) <= MAX_SET:
        var held = registry.entries_of(named)
        if held:
            var entries = for_group(held.value(), group, private)
            if len(entries) > 0:
                set = Optional[PlannedSet](PlannedSet(repositories_digest(entries), entries^))
    return Plan(named^, unregistered^, set^, registry.generation)


def hear_repositories[B: Backend](c: Coordinator[B], who: Identity, request: HeartbeatRequest):
    """Notes what a heartbeat over gRPC from `who` said of the repositories, when its daemon announced `FEATURE`: the report, or,
    when it breaks a rule, nothing (counted and logged as a dropped fact; the report read before is kept)."""
    if String(FEATURE) not in request.features:
        return
    var report: Optional[Report]
    if request.repositories:
        report = report_of(request.repositories.value())
    else:
        report = Optional[Report](Report())
    if not report:
        var facts = List[String]()
        facts.append(String("repositories"))
        _ = c.core.note_extras_dropped(who, String("the repositories report breaks a rule"), facts^)
    c.repository_reports.note(who.host_id.as_str(), report^)


def repository_set[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, id: HostId) -> Optional[RepositorySet]:
    """The set the answer to a heartbeat over gRPC from the host `id` carries, if it carries one: the registry's generation, the
    digest of the set and its entries, when the host announced `FEATURE`, needs a set the registry can make, and its report
    holds neither the set's digest in force nor refused."""
    var report = c.repository_reports.of(id.as_str())
    if not report:
        return Optional[RepositorySet]()
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var plan = Optional[Plan]()
    if state.fleet.announced(id, String(FEATURE)):
        plan = Optional[Plan](repository_plan(c, seams, state.fleet, id))
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if not plan or not plan.value().set:
        return Optional[RepositorySet]()
    ref planned = plan.value().set.value()
    if report.value().holds(planned.digest):
        return Optional[RepositorySet]()
    return Optional[RepositorySet](RepositorySet(plan.value().generation, planned.digest.copy(), planned.entries.copy()))


def show_repositories[
    B: Backend, S: Seams
](c: Coordinator[B], seams: S, fleet: Fleet, id: HostId, mut host: ProtoHost):
    """Fills in `host`, as `Hosts.List` and `Hosts.Get` made it for the host `id` (`fleet` is the fleet as they read it), with the
    repositories it needs and what its daemon reported of them, when the daemon announced `FEATURE`."""
    var report = c.repository_reports.of(id.as_str())
    if not report:
        return
    if not fleet.announced(id, String(FEATURE)):
        return
    var plan = repository_plan(c, seams, fleet, id)
    var digest = String()
    if plan.set:
        digest = plan.set.value().digest.copy()
    var refused = String()
    if report.value().refused and report.value().refused.value().digest == digest:
        refused = report.value().refused.value().reason.copy()
    host.repositories = Optional[HostRepositories](
        HostRepositories(
            named=plan.named.copy(),
            unregistered=plan.unregistered.copy(),
            digest=digest.copy(),
            generation=report.value().generation,
            current=digest.byte_length() > 0 and report.value().digest == digest,
            refused=refused^,
        )
    )
