# =============================================================================
# testing_farm.mojo -- what the tests of the operator's calls that steer a rollout share: the hosts, the heartbeats and the calls.
# =============================================================================
#
# The builders of the Rust tests of force_tests.rs, force_targets_tests.rs and halt_race_tests.rs over a `World` that runs `web`
# and `db` on the roles `daemon` and `storage` and trusts CI's token (testing_ci.mojo): the daemons of a test and their
# heartbeats (running, updating, failed, deferring), the force the operator makes and the order a host is then sent, and what the
# operations state holds after. It is a public module, since a test file cannot import a sibling test file.
# =============================================================================

from std.testing import assert_true

from hostkeeper_proto.operator import ForceRequest, ForceResponse, HaltRequest, MarkBadRequest
from hostkeeper_wire import Class, DeferredReport, Health, Heartbeat, OrderId, Outcome, Phase, ServiceBeat, ServiceReply, Token, UpdateResult, Version

from hostkeeper_coordinator_store.audit import AuditEntry, Named
from hostkeeper_coordinator_store.ops_state import ServiceOps

from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.force_targets import ForceRefused
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, runs, web_db_services
from hostkeeper_coordinator_fleet.testing_calls import Told
from hostkeeper_coordinator_fleet.testing_forces import fleet_request

from hostkeeper_coordinator_groups.operate import OperateError, operate_as
from hostkeeper_coordinator_groups.operator_calls import halt
from hostkeeper_coordinator_groups.operator_force import force
from hostkeeper_coordinator_groups.operator_holds import mark_bad
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_assign import ask_typed, set_service
from hostkeeper_coordinator_groups.testing_ci import ci_world
from hostkeeper_coordinator_groups.testing_host_groups import World

comptime WEB: StaticString = "web"
comptime DB: StaticString = "db"
comptime DAEMON: StaticString = "daemon"
"""The role of most hosts of these tests."""
comptime STORAGE: StaticString = "storage"
"""The second role, which both services run on."""


def both(web: String, db: String) raises -> Heartbeat:
    """A new daemon running `web` at `web` and `db` at `db`."""
    var out = List[ServiceBeat]()
    out.append(runs(String(WEB), web))
    out.append(runs(String(DB), db))
    return beat_of(new_daemon(), out^)


def web_only(web: String) raises -> Heartbeat:
    """A new daemon that runs `web` alone, at `web`."""
    var out = List[ServiceBeat]()
    out.append(runs(String(WEB), web))
    return beat_of(new_daemon(), out^)


def web_failed(
    target: String, phase: Optional[Phase], class_: Optional[Class], order_id: Optional[String]
) raises -> Heartbeat:
    """A new daemon running `web` at 1.0 whose last update, to `target`, failed as `phase`, `class_` and `order_id` say."""
    var one = runs(String(WEB), "1.0")
    var last = UpdateResult(version(target), Outcome.FAILED)
    last.phase = phase
    last.class_ = class_
    if order_id:
        last.order_id = OrderId.parse(order_id.value())
    one.last_update = Optional[UpdateResult](last^)
    var out = List[ServiceBeat]()
    out.append(one^)
    return beat_of(new_daemon(), out^)


def release_failure(target: String, order_id: Optional[String] = Optional[String]()) raises -> Heartbeat:
    """A new daemon running `web` at 1.0 that failed the release of `target` after the commit, as the order `order_id` (if any)
    told it to."""
    return web_failed(target, Optional[Phase](Phase.AFTER_COMMIT), Optional[Class](Class.RELEASE), order_id)


def failed_here_beat() raises -> Heartbeat:
    """The heartbeat of a host that failed the update of `web` to 2.0 (and runs `db`)."""
    var one = runs(String(WEB), "1.0")
    one.last_update = Optional[UpdateResult](UpdateResult(version("2.0"), Outcome.FAILED))
    var out = List[ServiceBeat]()
    out.append(one^)
    out.append(runs(String(DB), "1.0"))
    return beat_of(new_daemon(), out^)


def deferring_beat() raises -> Heartbeat:
    """The heartbeat of the host that declined the version for an hour."""
    var one = runs(String(WEB), "1.0")
    one.deferred = Optional[DeferredReport](DeferredReport(version("2.0"), Token.parse("drain_bound").value().copy(), UInt64(3600)))
    var out = List[ServiceBeat]()
    out.append(one^)
    out.append(runs(String(DB), "1.0"))
    return beat_of(new_daemon(), out^)


def updating_beat(service: String, to: String) raises -> Heartbeat:
    """The heartbeat of a host that holds an update slot, updating `service` (at 1.0) to `to`."""
    var one = runs(service, "1.0")
    one.updating = Optional[Version](version(to))
    var out = List[ServiceBeat]()
    out.append(one^)
    return beat_of(new_daemon(), out^)


def db_updating_beat() raises -> Heartbeat:
    """The heartbeat of the host that holds the one live update slot, updating `db`."""
    return updating_beat(String(DB), "2.0")


struct Intro(Copyable, Movable):
    """A host of a test: its id, its role and the heartbeat it first says."""

    var host: String
    var role: String
    var beat: Heartbeat

    def __init__(out self, host: String, role: String, var beat: Heartbeat):
        self.host = host.copy()
        self.role = role.copy()
        self.beat = beat^


def introduce(mut world: World, var hosts: List[Intro]) raises:
    """The hosts `hosts` are heard, before any desired state exists: each is told nothing."""
    for i in range(len(hosts)):
        var told = ask_typed(world, hosts[i].host, hosts[i].role, hosts[i].beat.copy())
        assert_true(told.reply == ServiceReply.nothing(), String(hosts[i].host, " is told nothing while no desired state is set"))


def registered(mut world: World, versions: List[Tuple[String, Int]]) raises:
    """CI sets each of `versions` of `web` in turn, with the digest `n` registered for it: the last stays desired."""
    for i in range(len(versions)):
        set_service(world, String(WEB), versions[i][0], versions[i][1])


def versions_of(*pairs: Tuple[String, Int]) -> List[Tuple[String, Int]]:
    """The `(version, n)` pairs, as a list."""
    var out = List[Tuple[String, Int]]()
    for pair in pairs:
        out.append((pair[0].copy(), pair[1]))
    return out^


def hosts_of(*names: String) -> List[String]:
    """The host names, as a list."""
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def ci_farm(extra: String = "") raises -> World:
    """A world at 2000 s that runs `web` (with the lines `extra` of its definition) and `db` on `daemon` and `storage`, no legacy
    service, and trusts CI's token for both."""
    var world = ci_world()
    world.rig.c.core.services = web_db_services(extra)
    return world^


def two_hosts() raises -> World:
    """A world of the daemons `d1` and `d2`, both running `web` and `db` at 1.0, with 1.0 and 2.0 of `web` registered and 2.0
    desired."""
    var world = ci_farm()
    var hosts = List[Intro]()
    hosts.append(Intro("d1", String(DAEMON), both("1.0", "1.0")))
    hosts.append(Intro("d2", String(DAEMON), both("1.0", "1.0")))
    introduce(world, hosts^)
    registered(world, versions_of(("1.0", 1), ("2.0", 2)))
    return world^


def force_request(service: String, to: String, include_held: Bool = False) -> ForceRequest:
    """A fleet-wide force of `service` to `to`, confirmed by its name."""
    return fleet_request(service, to, service, include_held)


def force_as(mut world: World, who: Caller, request: ForceRequest) raises ForceRefused -> ForceResponse:
    """`Releases.Force` as `who`."""
    return force(world.rig.c, world.seams, who, request)


def force_made(mut world: World, request: ForceRequest) raises ForceRefused -> ForceResponse:
    """`Releases.Force` as the operator."""
    return force_as(world, caller(), request)


def halt_web(mut world: World, reason: String) raises:
    """`Releases.Halt` of `web` as the operator."""
    _ = halt(world.rig.c, world.seams, caller(), HaltRequest(String(WEB), reason.copy()))


def mark_web_bad(mut world: World, to: String, reason: String = "crash loop") raises:
    """`Releases.MarkBad` of `web` at `to` as the operator."""
    _ = mark_bad(world.rig.c, world.seams, caller(), MarkBadRequest(String(WEB), to.copy(), reason.copy()))


def operate_json(mut world: World, body: String) raises OperateError -> AuditEntry:
    """The operator's action of the JSON route `body`."""
    return operate_as(world.rig.c, world.seams, Named(String("operator")), body)


def clear_web_halt(mut world: World, reason: String = "disk replaced") raises OperateError -> AuditEntry:
    """The operator's `clear_halt` of `web` through the JSON route."""
    return operate_json(world, String('{"action":"clear_halt","service":"web","reason":"', reason, '"}'))


def force_at(mut world: World, request: ForceRequest) raises -> ForceResponse:
    """A force the coordinator accepts."""
    try:
        return force_made(world, request.copy())
    except why:
        raise Error("the force was refused: ", why.number)


def force_fleet(mut world: World, to: String, include_held: Bool = False) raises -> ForceResponse:
    """A fleet-wide force of `web` to `to` that the coordinator accepts."""
    return force_at(world, force_request(String(WEB), to, include_held))


def refusal_of_force(mut world: World, request: ForceRequest) -> Int:
    """The number of the refusal of the force, or -1 when it was accepted."""
    try:
        _ = force_made(world, request.copy())
    except why:
        return why.number
    return -1


def order_for(mut world: World, host: String, var beat: Heartbeat) raises -> Optional[Order]:
    """The operator's order the typed heartbeat `beat` of `host` (role `daemon`) is answered with."""
    return ask_typed(world, host, String(DAEMON), beat^).order.copy()


def is_forced(order: Optional[Order], to: String, n: Int, halt_generation: Int, generation: Int) raises -> Bool:
    """Whether `order` is the force number `generation` of `to` of `web`, whose package digest is the one `n` registered and
    whose halt generation is `halt_generation`."""
    if not order:
        return False
    var o = order.value().copy()
    return (
        o.kind == Order.FORCE
        and o.service == String(WEB)
        and o.version.value() == version(to)
        and o.digest == digest(n)
        and not o.index_digest
        and o.halt_generation == UInt64(halt_generation)
        and o.order_id == String("force-", generation)
        and o.order_try == 1
        and Bool(o.target)
    )


def marks_of_web(world: World) -> ServiceOps:
    """The marks of `web` now."""
    return world.rig.c.core.ops.marks(String(WEB))


def actions(world: World) raises -> List[String]:
    """The actions of the audit ring, oldest first."""
    var out = List[String]()
    var all = world.audit()
    for i in range(len(all)):
        out.append(all[i].action.copy())
    return out^


def desired_of_web(world: World) -> Optional[Version]:
    """The version of `web` that is desired now."""
    var found = world.rig.c.core.desired.get(String(WEB))
    if not found:
        return Optional[Version]()
    return Optional[Version](found.value().version.copy())


def skipped(response: ForceResponse) -> List[String]:
    """The hosts a force skipped, each as `host:reason`."""
    var out = List[String]()
    for i in range(len(response.skipped)):
        out.append(String(response.skipped[i].node_id, ":", response.skipped[i].reason))
    return out^


def entry_actions(response: ForceResponse) -> List[String]:
    """The actions of the entries a force answered, in order."""
    var out = List[String]()
    for i in range(len(response.entries)):
        out.append(response.entries[i].action.copy())
    return out^


def joined(items: List[String]) -> String:
    """`items` as one text, separated by `, `."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += items[i]
    return out^
