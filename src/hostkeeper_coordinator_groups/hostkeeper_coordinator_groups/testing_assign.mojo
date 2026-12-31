# =============================================================================
# testing_assign.mojo -- what the tests of assignment, install and uninstall are written with.
# =============================================================================
#
# The builders of crates/hostkeeper-coordinator/src/assign_support.rs over a `World` that runs `web` and `db` on the roles
# `daemon` and `storage` (`marks_support::rig`): the calls of `Services` as the operator makes them, what a daemon that takes
# installs is told, a service it reports absent, why the gate holds a pair now, and the orders and replies those tests compare,
# written as texts. It is a public module, since a test file cannot import a sibling test file.
# =============================================================================

from hostkeeper_proto.operator import (
    AssignRequest,
    AssignResponse,
    ExcludeRequest,
    HoldRequest,
    HoldScope as ProtoScope,
    MinVersion as ProtoMinVersion,
    SetMinVersionRequest,
    SetMinVersionResponse,
    UnassignRequest,
    UnassignResponse,
    UnholdRequest,
    WholeFleet,
)
from hostkeeper_wire import Heartbeat, Identity, Platform, ServiceBeat, ServiceReply

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk

from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.decide_types import Why
from hostkeeper_decide.testing import digest, id, version

from hostkeeper_coordinator_fleet.halt import decide
from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.order_terms import order_id_text
from hostkeeper_coordinator_fleet.orders import Order, install_order_id
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import beat_of, runs, web_db_services, who
from hostkeeper_coordinator_fleet.converge_types import Convergence
from hostkeeper_coordinator_fleet.core_read import convergence_of_def
from hostkeeper_coordinator_fleet.testing_calls import Told, absent, agent, installer

from hostkeeper_coordinator_groups.assign import assign, set_min_version, unassign
from hostkeeper_coordinator_groups.operator_calls import exclude
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, hold, unhold
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import NONE, World, hear_installers

comptime WEB = "web"
"""The service most tests assign (`marks_support::WEB`)."""
comptime DB = "db"
"""The second service (`marks_support::DB`)."""
comptime MIN_UP = '"min_up":{"storage":0,"frontend":0}'


def serviced(extra: String = "") raises -> World:
    """A coordinator at 2000 s that runs `web` (with the lines `extra` of its definition) and `db` on the roles `daemon` and
    `storage` (`marks_support::rig`)."""
    var world = World()
    world.rig.c.core.services = web_db_services(extra)
    return world^


def set_service(mut world: World, service: String, version_text: String, n: Int, slots: Int = 0) raises:
    """CI sets `service` to `version_text` with the release whose one platform lists the entry `apt` pinned by `digest(n)`;
    with `slots` above 0, the daemons update `slots` at a time (`marks_support::set`, `install_tests::set_one_slot`)."""
    var limit = String()
    if slots > 0:
        limit = String('"max_updating":{"daemon":', slots, "},")
    world.set_json(service, String('{"version":"', version_text, '",', limit, MIN_UP, "}"), n)


def hear_apt(world: World, identity: Identity, beat: Heartbeat) raises:
    """Notes that the daemon of `identity` that announces `target-v1` in `beat` lists `apt` and runs each service the
    coordinator manages with it, as its heartbeat over gRPC says it (`marks_support::hear_apt`); a beat that does not announce
    the feature says nothing."""
    var announced = False
    for i in range(len(beat.agent_features)):
        if beat.agent_features[i] == String(TARGET_FEATURE):
            announced = True
    if not announced:
        return
    var features = List[String]()
    features.append(String(TARGET_FEATURE))
    hear_installers(world.rig.c.core, identity, world.rig.c.core.services.names(), features^)


def ask_typed(mut world: World, host: String, role_name: String, var beat: Heartbeat) raises -> Told:
    """The reply and the operator's order for a heartbeat of `host` (role `role_name`) over a transport that carries typed
    orders (`marks_support::ask_typed`)."""
    var identity = who(host, role_name)
    hear_apt(world, identity, beat)
    var seams = NoSeams()
    var made = heartbeat_with_orders(world.rig.c.core, seams, identity^, beat^, TrustedRootSaid())
    return Told(made.answer.reply.copy(), made.order.copy(), made.answer.order_try, made.answer.halts.copy())


def told(mut world: World, host: String, var services: List[ServiceBeat]) raises -> Told:
    """What `host`, a daemon of the role `daemon` that takes installs, is told when it lists `services`
    (`assign_support::told`)."""
    return ask_typed(world, host, String("daemon"), beat_of(installer(), services^))


def order_to(mut world: World, host: String, var services: List[ServiceBeat]) raises -> Optional[Order]:
    """The order `told` gives `host`, which must answer nothing on the JSON reply (`assign_support::order_to`)."""
    var out = told(world, host, services^)
    if out.reply != ServiceReply.nothing():
        raise Error(host, " was told something on the JSON reply")
    return out.order.copy()


def beats(*items: ServiceBeat) -> List[ServiceBeat]:
    """The service beats `items`, as a list."""
    var out = List[ServiceBeat]()
    for item in items:
        out.append(item.copy())
    return out^


def update_reply(service: String, to: String) raises -> ServiceReply:
    """The reply that orders `service` to `to` (`marks_support::update`)."""
    return ServiceReply.update(Optional[String](service.copy()), version(to))


def why_of(world: World, service: String, host: String) raises -> Optional[Why]:
    """Why the gate holds `service` on `host` now, or none when it would order it (`assign_support::why_of`)."""
    ref core = world.rig.c.core
    var state = core.fleet_state()
    return decide(
        core.ops, core.services, core.desired_for(core.services), service, state.fleet, id(host), core.now()
    ).why()


def intents_of(world: World, service: String) -> List[String]:
    """The hosts ordered to uninstall `service`, by node id, as the operations state holds them (`assign_support::intents`)."""
    var out = List[String]()
    var all = world.rig.c.core.ops.state().assignments.copy()
    var held = all.get(service)
    if held:
        var hosts = held.value().uninstall.copy()
        for i in range(len(hosts)):
            out.append(hosts.key_at(i))
    return out^


def order_text(order: Optional[Order]) -> String:
    """An order as text: its kind, service, version, package digest, order id and try; `none` for no order."""
    if not order:
        return String("none")
    ref one = order.value()
    var kind = String("other")
    if one.kind == Order.UPDATE:
        kind = "update"
    elif one.kind == Order.INSTALL:
        kind = "install"
    elif one.kind == Order.UNINSTALL:
        kind = "uninstall"
    elif one.kind == Order.FORCE:
        kind = "force"
    elif one.kind == Order.FORCE_ROLLBACK:
        kind = "force_rollback"
    elif one.kind == Order.ABORT:
        kind = "abort"
    var at = String("-")
    if one.version:
        at = one.version.value().as_str()
    return String(kind, " ", one.service, " ", at, " ", one.digest, " ", one.order_id, " try ", one.order_try)


def install_text(to: String, n: Int) raises -> String:
    """The first try of the install of `web` at `to` from the package of `digest(n)` (`assign_support::install`)."""
    var package = Digest.parse(digest(n))
    return String("install web ", to, " ", package.as_str(), " ", install_order_id(package), " try 1")


def update_text(service: String, to: String, n: Int, order_try: UInt64) raises -> String:
    """The try `order_try` of the update of `service` to `to` from the package of `digest(n)` (`marks_support::update_order`)."""
    return String(
        "update ", service, " ", to, " ", digest(n), " ", order_id_text(service, version(to)), " try ", order_try
    )


def uninstall_text(service: String, order_id: String, order_try: UInt64) -> String:
    """The try `order_try` of the uninstall of `service` by the order `order_id` (`assign_support::uninstall_order`)."""
    return String("uninstall ", service, " - ", "", " ", order_id, " try ", order_try)


def scope_host(host: String) -> Optional[ProtoScope]:
    """A hold scope of one host."""
    return Optional[ProtoScope](ProtoScope(1, Optional[String](host.copy()), Optional[String](), Optional[WholeFleet]()))


def scope_role(name: String) -> Optional[ProtoScope]:
    """A hold scope of one role."""
    return Optional[ProtoScope](ProtoScope(2, Optional[String](), Optional[String](name.copy()), Optional[WholeFleet]()))


def scope_fleet() -> Optional[ProtoScope]:
    """A hold scope of the whole fleet."""
    return Optional[ProtoScope](ProtoScope(3, Optional[String](), Optional[String](), Optional[WholeFleet](WholeFleet())))


def hold_on(mut world: World, service: String, scope: Optional[ProtoScope]) raises OperatorRefused:
    """`Services.Hold` of `service` on `scope`, as the operator."""
    _ = hold(world.rig.c, world.seams, caller(), HoldRequest(scope.copy(), service.copy(), String("investigating")))


def unhold_on(mut world: World, service: String, scope: Optional[ProtoScope]) raises OperatorRefused:
    """`Services.Unhold` of `service` on `scope`, as the operator."""
    _ = unhold(world.rig.c, world.seams, caller(), UnholdRequest(scope.copy(), service.copy(), String("done")))


def exclude_host(mut world: World, service: String, node: String, reason: String) raises OperatorRefused:
    """`Hosts.Exclude` of `node` from `service`, as the operator."""
    _ = exclude(
        world.rig.c, world.seams, world.enrolled, caller(), ExcludeRequest(service.copy(), node.copy(), reason.copy(), False)
    )


def assign_to(mut world: World, service: String, node: String, role: String) raises OperatorRefused -> AssignResponse:
    """`Services.Assign` of `service` to the host `node` or the role `role` (one of them empty), as the operator."""
    return assign(world.rig.c, world.seams, caller(), AssignRequest(node.copy(), service.copy(), role.copy()))


def unassign_from(
    mut world: World, service: String, node: String, role: String, uninstall: Bool
) raises OperatorRefused -> UnassignResponse:
    """`Services.Unassign` of `service` from the host `node` or the role `role`, as the operator."""
    return unassign(world.rig.c, world.seams, caller(), UnassignRequest(node.copy(), service.copy(), uninstall, role.copy()))


def min_of_role(version_text: String, role: String) -> Optional[ProtoMinVersion]:
    """A minimum version `version_text` for the role `role`."""
    return Optional[ProtoMinVersion](ProtoMinVersion(version_text.copy(), 1, Optional[String](role.copy()), Optional[String]()))


def min_of_host(version_text: String, host: String) -> Optional[ProtoMinVersion]:
    """A minimum version `version_text` for the host `host`."""
    return Optional[ProtoMinVersion](ProtoMinVersion(version_text.copy(), 2, Optional[String](), Optional[String](host.copy())))


def set_min(
    mut world: World, service: String, min_version: Optional[ProtoMinVersion]
) raises OperatorRefused -> SetMinVersionResponse:
    """`Services.SetMinVersion` of `service` to `min_version`, as the operator."""
    return set_min_version(world.rig.c, world.seams, caller(), SetMinVersionRequest(service.copy(), min_version.copy()))


def refusal_of_assign(mut world: World, service: String, node: String, role: String) -> Int:
    """The number of the refusal of an assign, or `NONE`."""
    try:
        _ = assign_to(world, service, node, role)
    except refused:
        return refused.number
    return NONE


def refusal_of_unassign(mut world: World, service: String, node: String, role: String, uninstall: Bool) -> Int:
    """The number of the refusal of an unassign, or `NONE`."""
    try:
        _ = unassign_from(world, service, node, role, uninstall)
    except refused:
        return refused.number
    return NONE


def refusal_of_min(mut world: World, service: String, min_version: Optional[ProtoMinVersion]) -> Int:
    """The number of the refusal of a set of a minimum version, or `NONE`."""
    try:
        _ = set_min(world, service, min_version)
    except refused:
        return refused.number
    return NONE


def why_text(why: Optional[Why]) -> String:
    """Why a gate holds a pair, as the snake case word the status says, or `none` when it would order it."""
    if not why:
        return String("none")
    return String(why.value().as_str())


def set_targets(mut world: World, service: String, version_text: String, targets: String) raises:
    """CI sets `service` to `version_text` with the release whose platforms are `targets` (a JSON object of the platforms'
    entries) (`marks_support::set_targets`)."""
    var wanted = StoreDesired.parse(String('{"version":"', version_text, '",', MIN_UP, "}"))
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = world.rig.c.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))
    world.rig.c.core.waits.changed()


def set_unreleased(mut world: World, service: String, version_text: String) raises:
    """CI sets `service` to `version_text` with no release: a version no host is picked an entry for."""
    var wanted = StoreDesired.parse(String('{"version":"', version_text, '",', MIN_UP, "}"))
    _ = world.rig.c.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept]())
    world.rig.c.core.waits.changed()


def entry_of(n: Int) -> String:
    """The JSON of a platform's one entry, the package `digest(n)` installed by `apt`."""
    return String('{"entries":[{"installer":"apt","digest":"', digest(n), '"}]}')


def beat_on(platform: Platform, var services: List[ServiceBeat]) raises -> Heartbeat:
    """A heartbeat of a daemon of `platform` that runs `services`, with the features of an agent and `target-v1`
    (`marks_support::beat_on`)."""
    var out = beat_of(agent(), services^)
    out.agent_features.append(String(TARGET_FEATURE))
    out.platform = platform
    return out^


def convergence_of_service(mut world: World, service: String) raises -> Convergence:
    """Where the hosts of `service` stand against its desired state, now."""
    var def_ = world.rig.c.core.services.get(service)
    if not def_:
        raise Error(service, " is not a service")
    return convergence_of_def(world.rig.c.core, world.seams, def_.value())


def counts_text(conv: Convergence) -> String:
    """The role counts of a convergence as `role:at_desired/updating/failed/down;` each."""
    var out = String()
    for i in range(len(conv.roles)):
        ref one = conv.roles[i]
        out += String(one.role, ":", one.at_desired, "/", one.updating, "/", one.failed, "/", one.down, ";")
    return out^
