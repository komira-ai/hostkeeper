# =============================================================================
# gate_order.mojo -- the rollout gate's order for a heartbeat.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/service_orders.rs: the update, the install or the uninstall of the first
# service, in the order the gate goes by, that the gate orders the host now (`hostkeeper_decide` and `halt.decide`). The
# operator's orders, which go past the gate, are decided before this (`next` of orders.mojo).
#
# The services of `names` (those the heartbeat speaks for, in the gate's order) come first, then every other service the
# coordinator manages, which the host may be told to install; the packages of a group are offered in the order of its list. An
# update is the reply, with its terms for an `order-v1` agent; an install or an uninstall is a typed order and the reply says
# nothing. None when the gate orders nothing.
#
# Differences from the Rust: the plans each decision builds once (`stages::Memo`) are not memoised here; `names` is a list of
# owned names.
# =============================================================================

from hostkeeper_proto.release import Target
from hostkeeper_wire import HostId, Identity, ServiceReply

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.registry import Digest

from hostkeeper_decide.decide_types import Decision
from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.acks import release_ack
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt import decide
from hostkeeper_coordinator_fleet.order_terms import Terms, order_id_text, terms, typed
from hostkeeper_coordinator_fleet.orders import Order, hooked, install_order_id, target_of
from hostkeeper_coordinator_fleet.seams import Basis
from hostkeeper_decide.picks import order_of


struct Asked(Movable):
    """What the gate's order for one heartbeat is decided from."""

    var who: Identity
    """The host that sent the heartbeat."""
    var legacy: Optional[String]
    """The legacy service the heartbeat's top level speaks for, if any."""
    var held: List[String]
    """The services a halt the heartbeat raised holds: nothing is ordered of them."""
    var basis: Basis
    """What the heartbeat is decided over: the services of the rollout file, or of the host's group."""
    var orders: Bool
    """Whether the transport carries typed orders: only then is an install or an uninstall ordered."""
    var now: Int
    """The coordinator's time."""

    def __init__(out self, var who: Identity, var legacy: Optional[String], var held: List[String], var basis: Basis, orders: Bool, now: Int):
        self.who = who^
        self.legacy = legacy^
        self.held = held^
        self.basis = basis^
        self.orders = orders
        self.now = now


struct Gated(Movable):
    """The gate's order: the reply, the typed order and the terms of an update."""

    var reply: ServiceReply
    var order: Optional[Order]
    var terms: Optional[Terms]

    def __init__(out self, var reply: ServiceReply, var order: Optional[Order], var terms: Optional[Terms]):
        self.reply = reply^
        self.order = order^
        self.terms = terms^


def _digest_of(text: String) -> Digest:
    """The digest `text` names: a package digest keeps the grammar of a registry's."""
    try:
        return Digest.parse(text)
    except:
        return Digest(_checked=text)


def _listed(names: List[String], name: String) -> Bool:
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


def _priority(services: Services, name: String) -> Int:
    var def_ = services.get(name)
    if def_:
        return def_.value().priority
    return 0


def sort_by_priority(services: Services, mut names: List[String]):
    """`names` by priority, the highest first; services of one priority keep their order (a stable sort)."""
    for i in range(1, len(names)):
        var at = i
        while at > 0 and _priority(services, names[at - 1]) < _priority(services, names[at]):
            var before = names[at - 1].copy()
            names[at - 1] = names[at].copy()
            names[at] = before^
            at -= 1


def gate_order[B: Backend](c: Core[B], mut state: FleetState, asked: Asked, var names: List[String]) -> Optional[Gated]:
    """The gate's order for the heartbeat `asked`, under the fleet's lock."""
    var id = asked.who.host_id.copy()
    var now = asked.now
    ref services = asked.basis.services
    var wants = c.desired_for(services)
    # The releases the picks below read: a rollback just made under this lock set another desired version.
    c.keep_releases(state)
    var all = services.names()
    for i in range(len(all)):
        if not _listed(names, all[i]):
            names.append(all[i].copy())
    # The packages of a group are offered in the order of its list.
    if services.group():
        sort_by_priority(services, names)
    for i in range(len(names)):
        var name = names[i].copy()
        if _listed(asked.held, name):
            continue
        var decision = decide(c.ops, services, wants, name, state.fleet, id, now)
        if decision.kind == Decision.UPDATE:
            var version = decision.version.value().copy()
            var order_try = state.fleet.order_try(name, id, version, False, now)
            # The entry picked for the host goes out only over gRPC: the JSON route carries no order, and its host waits for
            # its next gRPC heartbeat.
            var picked = order_of(state.fleet, name, version, id)
            if not picked or not asked.orders:
                continue
            var index = Optional[Digest]()
            if picked.value().index_digest:
                try:
                    index = Optional[Digest](Digest.parse(picked.value().index_digest.value().as_str()))
                except:
                    pass
            var package = Optional[Digest]()
            try:
                package = Optional[Digest](Digest.parse(picked.value().digest.as_str()))
            except:
                pass
            var made = Optional[Terms]()
            if package:
                made = terms(name, version, package.value(), index^, order_try)
            # The host's ack goes from the file before the order exists.
            if not release_ack(c.ops, name, id):
                continue
            state.fleet.order(name, id, version.copy(), now)
            state.name_order(name, id, version, order_id_text(name, version))
            var service = Optional[String]()
            if not asked.legacy or asked.legacy.value() != name:
                service = Optional[String](name.copy())
            var reply = ServiceReply.update(service^, version.copy())
            # Below the version the host runs, the update is a `force_rollback` to a daemon that takes one.
            var order = typed(reply, made, target_of(picked.value().entry))
            if order:
                order = Optional[Order](hooked(order.value(), state.fleet, id))
            return Optional[Gated](Gated(reply^, order^, made^))
        if decision.kind == Decision.INSTALL and asked.orders:
            if not release_ack(c.ops, name, id):
                continue
            var version = decision.version.value().copy()
            var digest = _digest_of(decision.digest.value().as_str())
            var order_id = install_order_id(digest)
            var order_try = state.fleet.order_try(name, id, version, False, now)
            var picked = order_of(state.fleet, name, version, id)
            var target = Optional[Target]()
            if picked:
                target = target_of(picked.value().entry)
            state.fleet.order(name, id, version.copy(), now)
            state.name_order(name, id, version, order_id.copy())
            var index = Optional[String]()
            if decision.index_digest:
                index = Optional[String](decision.index_digest.value().as_str())
            return Optional[Gated](
                Gated(
                    ServiceReply.nothing(),
                    Optional[Order](Order.install(name.copy(), version^, decision.digest.value().as_str(), index^, order_id^, order_try, target^)),
                    Optional[Terms](),
                )
            )
        if decision.kind == Decision.UNINSTALL and asked.orders:
            var running = decision.running.value().copy()
            var order_id = decision.order_id.value().copy()
            var order_try = state.fleet.order_try(name, id, running, True, now)
            state.fleet.order_uninstall(name, id, running^, order_id.copy(), now)
            return Optional[Gated](
                Gated(ServiceReply.nothing(), Optional[Order](Order.uninstall(name.copy(), order_id^, order_try)), Optional[Terms]())
            )
    return Optional[Gated]()
