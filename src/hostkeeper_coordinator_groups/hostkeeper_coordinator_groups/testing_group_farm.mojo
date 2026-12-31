# =============================================================================
# testing_group_farm.mojo -- what the tests of the operator's calls over host groups share: the farm of groups and its hosts.
# =============================================================================
#
# The `Farm` of group_decision_support.rs over a `World`: groups that list packages, the hosts placed in them, the operator's set
# of a package in a group (with the release kept for it, as CI's targets give it) and the reply or typed order a host's heartbeat
# is answered with by a coordinator that holds groups. A public module, since a test file cannot import a sibling test file.
# =============================================================================

from std.testing import assert_equal

from hostkeeper_proto.hostgroups import PolicyStage, RolloutPolicy
from hostkeeper_proto.release import Target, TargetList
from hostkeeper_proto.rollouts import StageAdvance
from hostkeeper_wire import Version, Class, Health, Heartbeat, OrderId, Outcome, Phase, ServiceBeat, ServiceReply, Token, UpdateResult

from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.registry import Digest, IndexRecord
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.testing import digest, id, version
from hostkeeper_coordinator_fleet.halt import decide

from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, runs, web_db_services, who
from hostkeeper_coordinator_fleet.testing_calls import Told, installer
from hostkeeper_coordinator_fleet.testing_releases import apt_entry, list_of
from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_groups.service_ci import Setter, set_desired_in
from hostkeeper_coordinator_groups.service_set import SetOutcome
from hostkeeper_coordinator_groups.service_errors import SetError
from hostkeeper_coordinator_groups.testing import FakeEnrolled, operator
from hostkeeper_coordinator_groups.group_seams import GroupSeams
from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_coordinator_groups.testing_assign import why_text
from hostkeeper_coordinator_groups.testing_services import farm
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, empty_policy, hear_installers, packages_of
from hostkeeper_coordinator_store.write_record import WriteAsk

from hostkeeper_coordinator_groups.testing_farm import joined


def new_farm() raises -> World:
    """A coordinator at 2000 s over a registry that holds `komira`, running `web` and `db`, holding no group and no host
    (`Farm::new`)."""
    var world = farm()
    world.rig.c.core.services = web_db_services()
    return world^


def group_of(mut world: World, name: String, *packages: String) raises:
    """The group `name` listing `hostkeeper` and `packages` (`Farm::group`)."""
    var listed = packages_of(SELF)
    for package in packages:
        listed.append(String(package))
    _ = world.put(name, listed^)


def name_of(text: String) raises -> GroupName:
    """The group name `text`."""
    return GroupName.parse(text)


def native_targets(package: String, n: Int) -> Dict[String, TargetList]:
    """The release of `package` that lists the entry `apt` pinned by `digest(n)` for each of the three platforms
    (`releases_tests::native_targets`)."""
    var out = Dict[String, TargetList]()
    var names = List[String]()
    names.append(String("linux-x86_64"))
    names.append(String("linux-arm64"))
    names.append(String("macos-arm64"))
    for i in range(len(names)):
        var entries = List[Target]()
        entries.append(apt_entry(package, digest(n), String("1:", n, ".0-1")))
        out[names[i]] = list_of(entries^)
    return out^


def set_in(
    mut world: World, named: String, body: String, targets: Optional[Dict[String, TargetList]]
) raises SetError -> SetOutcome:
    """The operator's set of `body` in the group `named` (empty: each group that lists the package), with the release `targets`
    when given (`Farm::set`)."""
    var seams: GroupSeams[FakeEnrolled]
    try:
        seams = world.group_seams()
    except:
        raise SetError(SetError.STORE)
    return set_desired_in(world.rig.c, seams, Setter.of_operator(operator()), body, WriteAsk(), targets, named)


def deploy_in(mut world: World, named: String, package: String, at: String, n: Int) raises:
    """The operator's set of `package` at `at` with the release `native_targets` `n`, in the group `named` (`Farm::deploy`)."""
    try:
        _ = set_in(world, named, String('{"service":"', package, '","version":"', at, '"}'), Optional[Dict[String, TargetList]](native_targets(package, n)))
    except why:
        raise Error("the set of ", package, " ", at, " was refused: ", why.kind)


def host_in(mut world: World, host: String, group: String) raises:
    """The enrolled host `host`, placed in the group `group` (`Farm::host`)."""
    world.host(host, group)


def lone(mut world: World, host: String):
    """The enrolled host `host`, in no group (`Farm::lone`)."""
    world.enroll(host)


def running_beat(services: List[Tuple[String, String]]) raises -> List[ServiceBeat]:
    """The beats of hostkeeper and `services`, each healthy at the version given."""
    var out = List[ServiceBeat]()
    out.append(runs(String(SELF), "1.0"))
    for i in range(len(services)):
        out.append(runs(services[i][0], services[i][1]))
    return out^


def ask_group(mut world: World, host: String, var beat: Heartbeat) raises -> Told:
    """The reply and the typed order for the heartbeat `beat` of `host` (role `storage`), over a coordinator that holds groups."""
    var identity = who(host, String("storage"))
    var announced = False
    for i in range(len(beat.agent_features)):
        if beat.agent_features[i] == String(TARGET_FEATURE):
            announced = True
    if announced:
        var names = List[String]()
        if beat.services:
            for i in range(len(beat.services.value())):
                names.append(beat.services.value()[i].name.copy())
        var features = List[String]()
        features.append(String(TARGET_FEATURE))
        hear_installers(world.rig.c.core, identity, names^, features^)
    var seams = world.group_seams()
    var made = heartbeat_with_orders(world.rig.c.core, seams, identity^, beat^, TrustedRootSaid())
    return Told(made.answer.reply.copy(), made.order.copy(), made.answer.order_try, made.answer.halts.copy())


def tell_with(mut world: World, host: String, var services: List[ServiceBeat]) raises -> ServiceReply:
    """The reply to a heartbeat of `host` that lists `services`, each as it is given (`Farm::tell_with`)."""
    return ask_group(world, host, beat_of(new_daemon(), services^)).reply.copy()


def tell(mut world: World, host: String, services: List[Tuple[String, String]]) raises -> ServiceReply:
    """The reply to a heartbeat of `host` that lists hostkeeper and `services`, each healthy at the version given (`Farm::tell`)."""
    return tell_with(world, host, running_beat(services))


def order_on(mut world: World, host: String, var beat: Heartbeat) raises -> Optional[Order]:
    """The typed order for the heartbeat `beat` of `host` (`Farm::order_on`)."""
    return ask_group(world, host, beat^).order.copy()


def order_of(mut world: World, host: String, services: List[Tuple[String, String]]) raises -> Optional[Order]:
    """The typed order for a heartbeat of `host`, a daemon that takes installs, that lists hostkeeper and `services`
    (`Farm::order`)."""
    return order_on(world, host, beat_of(installer(), running_beat(services)))


def pairs(*items: Tuple[String, String]) -> List[Tuple[String, String]]:
    """`items`, as a list."""
    var out = List[Tuple[String, String]]()
    for item in items:
        out.append((item[0].copy(), item[1].copy()))
    return out^


def marks_in(world: World, group: String, package: String) raises -> GroupMarks:
    """The marks of `package` in the group `group` (`OpsState::group_marks`)."""
    return world.ops().group_marks(name_of(group), package)


def forced_hosts(world: World, group: String) raises -> Optional[List[String]]:
    """The hosts the force of `web` in the group `group` orders, if one stands."""
    var marks = marks_in(world, group, String("web"))
    if not marks.force:
        return Optional[List[String]]()
    return Optional[List[String]](marks.force.value().hosts.copy())


def forced_text(world: World, group: String) raises -> String:
    """The hosts the force of `web` in `group` orders, as `a, b`, or `none` when no force stands there."""
    var hosts = forced_hosts(world, group)
    if not hosts:
        return String("none")
    return joined(hosts.value())


def force_id(order: Optional[Order]) -> String:
    """The version and order id of a force order, as `2.0 force-2`; empty for no order or another."""
    if order and order.value().kind == Order.FORCE:
        return String(order.value().version.value().as_str(), " ", order.value().order_id)
    return String()


def failed_to_start(order_id: String) raises -> Heartbeat:
    """The beat of a daemon whose force `order_id` of `web` to 2.0 failed as it started the service: it stays on 2.0, with the
    service absent and the failure as its last update."""
    var one = runs(String("web"), "2.0")
    one.health = Health.ABSENT
    var last = UpdateResult(version("2.0"), Outcome.FAILED)
    last.phase = Optional[Phase](Phase.AFTER_COMMIT)
    last.reason = Token.parse(String("start_failed"))
    last.order_id = OrderId.parse(order_id)
    one.last_update = Optional[UpdateResult](last^)
    var listed = List[ServiceBeat]()
    listed.append(runs(String(SELF), "1.0"))
    listed.append(one^)
    return beat_of(installer(), listed^)


def standing_farm() raises -> World:
    """Alpha (a1) and beta (b1, b2) list `web`; gamma (c1) lists `db` alone. 1.0 and 2.0 of `web` are registered in alpha and
    beta, 2.0 desired, and every host of them runs 2.0 (`group_force_tests::farm`)."""
    var world = new_farm()
    group_of(world, "alpha", "web")
    group_of(world, "beta", "web")
    group_of(world, "gamma", "db")
    host_in(world, "a1", "alpha")
    host_in(world, "b1", "beta")
    host_in(world, "b2", "beta")
    host_in(world, "c1", "gamma")
    deploy_in(world, "", "web", "1.0", 1)
    deploy_in(world, "", "web", "2.0", 2)
    var names = List[String]()
    names.append(String("a1"))
    names.append(String("b1"))
    names.append(String("b2"))
    for i in range(len(names)):
        assert_equal(reply_text(tell(world, names[i], pairs(("web", "2.0")))), "nothing", String(names[i], " is told nothing while the farm stands"))
    assert_equal(reply_text(tell(world, "c1", pairs(("db", "1.0")))), "nothing", "c1 is told nothing while the farm stands")
    return world^


def seed_halt_by(
    mut world: World, group: String, package: String, node: String, check: String, target: String, origin: HaltOrigin
) raises:
    """A halt of `package` at `target` in the group `group` that `node` raised by `check` with `origin`, as an audited change of
    the operations state."""
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var packages = open.state.host_groups.groups.get(group).or_else(OrderedMap[GroupMarks]())
    var marks = packages.get(package).or_else(GroupMarks())
    marks.halt = Optional[Halt](Halt(node.copy(), check.copy(), version(target), Optional[UpdateResult](), origin))
    _ = packages.insert(package, marks^)
    _ = open.state.host_groups.groups.insert(group, packages^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


def seed_operator_halt(mut world: World, group: String, package: String, target: String) raises:
    """An operator's halt of `package` at `target` in the group `group` (the halt `group_force_tests` seeds)."""
    seed_halt_by(world, group, package, String(), String("operator"), target, HaltOrigin.OPERATOR)


def seed_updater_halt(mut world: World, group: String, package: String, node: String, target: String) raises:
    """A halt of `package` at `target` in the group `group` that the updater raised for `node` by `artifact_changed`."""
    seed_halt_by(world, group, package, node, String("artifact_changed"), target, HaltOrigin.UPDATER)


def sorted_text(var items: List[String]) -> String:
    """`items` in order, as `a, b`."""
    for i in range(len(items)):
        for j in range(i + 1, len(items)):
            if items[j] < items[i]:
                var swap = items[i].copy()
                items[i] = items[j].copy()
                items[j] = swap^
    return joined(items)


def stages_of(*percents: Int) -> List[PolicyStage]:
    """The stages of the update plan that the plan enters by itself (`group_decision_support::stages`)."""
    var out = List[PolicyStage]()
    for p in percents:
        out.append(PolicyStage(UInt32(p), StageAdvance(StageAdvance.STAGE_ADVANCE_AUTO)))
    return out^


def one_stage(max_updating: Optional[UInt32] = Optional[UInt32](), self_heal_paused: Bool = False) -> RolloutPolicy:
    """A policy of one stage of every host, with at most `max_updating` hosts updating and its self-healing paused when asked."""
    var policy = empty_policy()
    policy.stages = stages_of(100)
    policy.max_updating = max_updating
    policy.self_heal_paused = self_heal_paused
    return policy^


def group_with(mut world: World, name: String, package: String, var policy: RolloutPolicy) raises:
    """The group `name` listing `hostkeeper` and `package` under `policy` (`Farm::group` with a policy)."""
    _ = world.put_with(name, packages_of(SELF, package), Optional[RolloutPolicy](policy^))


def want(mut world: World, group: String, package: String, at: String) raises:
    """The group `group` wants `package` at `at`, with a release kept for it whose digest is `digest(n)` for the `n` the version
    names (`Farm::want`: `seed_ordered`, which sets no halt and ends no force)."""
    var n = 1
    if at == "3.0":
        n = 2
    elif at != "2.0":
        n = 3
    world.deploy(group, package, at, n)


def why_in_groups(mut world: World, service: String, host: String) raises -> String:
    """Why the gate does not order the package `service` to `host` now, as the snake case word the status says, or `none`
    (`Farm::why`)."""
    ref core = world.rig.c.core
    var seams = world.group_seams()
    var basis = seams.basis_of(id(host), core.services.copy(), core.in_group_mode())
    var desired = core.desired_for(basis.services)
    var state = core.fleet_state()
    var found = decide(core.ops, basis.services, desired, service, state.fleet, id(host), core.now()).why()
    return why_text(found)


def failed_beat(package: String, running: String, target: String, phase: Phase) raises -> ServiceBeat:
    """What a host that failed its update of `package` to `target` reports: it runs `running` again and its last update failed as
    `phase` says (`group_decision_support::failed`)."""
    var one = runs(package, running)
    var last = UpdateResult(version(target), Outcome.FAILED)
    last.phase = Optional[Phase](phase)
    if phase == Phase.AFTER_COMMIT:
        last.class_ = Optional[Class](Class.RELEASE)
    one.last_update = Optional[UpdateResult](last^)
    return one^


def reply_text(reply: ServiceReply) -> String:
    """A reply as a test reads it: `nothing`, or `update service version`."""
    if not reply.is_update():
        return String("nothing")
    return String("update ", reply.service().value(), " ", reply.version().value().as_str())


def assert_why(mut world: World, service: String, host: String, want: String) raises:
    """Raises unless the gate holds `service` on `host` for the reason `want` (`none`: it would order it); the error says what the
    gate said."""
    assert_equal(why_in_groups(world, service, host), want, String(host, " is held for another reason"))


def seed_rollout_entered(
    mut world: World, group: String, package: String, version_text: String, entered: Int
) raises:
    """The rollout of `package` in the group `group` has entered `entered` stages of the version `version_text`, as an audited
    change of the operations state."""
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var packages = open.state.host_groups.groups.get(group).or_else(OrderedMap[GroupMarks]())
    var marks = packages.get(package).or_else(GroupMarks())
    marks.rollout.version = Optional[Version](version(version_text))
    marks.rollout.entered = UInt32(entered)
    _ = packages.insert(package, marks^)
    _ = open.state.host_groups.groups.insert(group, packages^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


def seed_force_of(
    mut world: World, group: String, package: String, version_text: String, n: Int, var hosts: List[String]
) raises:
    """A force of `package` to `version_text` (the release `n`) stands in the group `group`, ordering `hosts`, as an audited
    change of the operations state."""
    var open = world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var packages = open.state.host_groups.groups.get(group).or_else(OrderedMap[GroupMarks]())
    var marks = packages.get(package).or_else(GroupMarks())
    marks.force = Optional[ForceRecord](
        ForceRecord(
            version(version_text),
            UInt64(1),
            String("for the tests"),
            String("operator"),
            Digest.parse(digest(n)),
            Optional[IndexRecord](),
            UInt64(0),
            ForceTargets.of_hosts(hosts.copy()),
            False,
            hosts^,
        )
    )
    _ = packages.insert(package, marks^)
    _ = open.state.host_groups.groups.insert(group, packages^)
    _ = world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
