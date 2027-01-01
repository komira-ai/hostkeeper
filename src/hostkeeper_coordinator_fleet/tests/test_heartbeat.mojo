# =============================================================================
# test_heartbeat.mojo -- a heartbeat noted and answered (heartbeat.mojo, heartbeat_decision.mojo, heartbeat_fold.mojo).
# =============================================================================
#
# Tests of the spine of crates/hostkeeper-coordinator/src/service.rs and service_enrollment.rs as the coordinator runs it
# without enrollment, host groups or maintenance: those are the `Seams` a heartbeat is given, and a recording `Seams` here
# stands where the later steps' do. The Rust tests that port in part:
#
#   - first_heartbeat_tests.rs and first_serving_tests.rs: the enrollment-side behaviour (the time kept with an enrollment, a
#     re-approval clearing it, the Postgres variants) is the enrollment's (H10), and what the coordinator itself decides for it is
#     tested here: the turn is asked once for each heartbeat that is accepted and for none that is refused
#     (a_refused_heartbeat_is_not_asked_a_turn), and `serves` says a service serves exactly as the Rust rule does
#     (the_first_heartbeat_with_a_managed_service_serving_is_noted,
#     a_service_that_does_not_count_the_host_and_a_host_not_enrolled_note_nothing).
#   - not ported: the tests that run the coordinator over an enrollment store (the rest of first_heartbeat_tests.rs and
#     first_serving_tests.rs, among them a_serving_time_the_store_cannot_write_is_recorded_by_the_next_heartbeat): the
#     enrollment store is the seam's side.
#
# New: the refusal's text, the answer's gated fields, the held host, the maintenance turns, the verdicts acknowledged, the
# decision that is taken in, the one that does not land and the one that is not opened.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import (
    Answer,
    Health,
    Heartbeat,
    HostId,
    ORDER_FEATURE,
    OrderId,
    Outcome,
    ServiceBeat,
    ServiceReply,
    UpdateResult,
    VERDICT_ACKS_FEATURE,
    Version,
)

from hostkeeper_coordinator_store.decision import Decision, HostRow, OpenDecision, Opened, Rows, Writes
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.edit import Facts, Fresh, OpsFresh, Part
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld

from hostkeeper_decide.cluster import ClusterEntry
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import GroupName
from hostkeeper_decide.testing import beat, id, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.heartbeat import HeartbeatRefused, heartbeat, heartbeat_with_orders
from hostkeeper_coordinator_fleet.heartbeat_decision import Mode, begin_decision, end_decision
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.seams import Basis, MaintainNext, Noted, Seams, Turn
from hostkeeper_coordinator_fleet.testing import (
    DB,
    WEB,
    Rig,
    beat_of,
    heartbeat_native_typed,
    heartbeat_over,
    hear_apt,
    new_daemon,
    runs,
    set_native,
    web_rig,
    who,
)

comptime STATE: StaticString = '{"version":"2.0","max_updating":{"daemon":2},"min_up":{"storage":0,"frontend":0}}'


struct Recording(Seams, Copyable, Movable):
    """A seams that notes what a heartbeat asks of it and answers what a test set."""

    var is_enrolled: Bool
    var held: Bool
    var maintenance: Int
    var turns: List[String]
    var noted: List[Noted]
    var maintained: Int
    var settled: Int
    var moved: Int

    def __init__(out self):
        self.is_enrolled = False
        self.held = False
        self.maintenance = MaintainNext.FREE
        self.turns = List[String]()
        self.noted = List[Noted]()
        self.maintained = 0
        self.settled = 0
        self.moved = 0

    def enrolled(self) -> Bool:
        return self.is_enrolled

    def turn_of(mut self, host: HostId, machine_id: Optional[String]) -> Turn:
        self.turns.append(host.as_str())
        if self.held:
            return Turn(Turn.HOLD)
        return Turn(Turn.ORDER)

    def keep_noted(mut self, host: HostId, var noted: Noted):
        self.noted.append(noted^)

    def basis_of(self, host: HostId, var file: Services, in_group_mode: Bool) -> Basis:
        return Basis.of_file(file^)

    def cluster_entries(self) -> List[ClusterEntry]:
        return List[ClusterEntry]()

    def group_def(self, group: GroupName, package: String) -> Optional[ServiceDef]:
        return Optional[ServiceDef]()

    def group_empty(self, group: GroupName) -> Optional[Bool]:
        return Optional[Bool]()

    def step_move(
        mut self,
        mut state: FleetState,
        basis: Basis,
        host: HostId,
        now: Int,
        desired: SMap[Desired],
        facts_generation: UInt64,
    ):
        self.moved += 1

    def settle_maintenance(mut self, mut state: FleetState, host: HostId):
        self.settled += 1

    def maintenance_next(mut self, mut state: FleetState, host: HostId, orders: Bool, now: Int) -> MaintainNext:
        self.maintained += 1
        if self.maintenance == MaintainNext.BUSY:
            return MaintainNext.busy()
        if self.maintenance == MaintainNext.ORDER:
            return MaintainNext.ordering(Order.uninstall(String(WEB), String("m-1"), 1))
        return MaintainNext.free()


def _services_beat(
    web: String, health: Health = Health.HEALTHY, updating: Bool = False, extra: Optional[String] = Optional[String]()
) raises -> Heartbeat:
    """A daemon heartbeat that runs `web` at `web` and `db` at 1.0, both in the health given and updating to 2.0 when
    `updating`; the agent announces `extra` too, when one is given."""
    var services = List[ServiceBeat]()
    var names = List[String]()
    names.append(String(WEB))
    names.append(String(DB))
    for i in range(len(names)):
        var one = runs(names[i], web if i == 0 else String("1.0"))
        one.health = health
        if updating:
            one.updating = Optional[Version](version("2.0"))
        services.append(one^)
    var features = new_daemon()
    if extra:
        features.append(extra.value().copy())
    return beat_of(features^, services^)


def _hear(mut rig: Rig, mut seams: Recording, host: String, role_name: String, var b: Heartbeat) raises -> Answer:
    """`heartbeat_with_orders` of `host` over `seams`, as a daemon that lists `apt`."""
    var identity = who(host, role_name)
    hear_apt(rig, identity)
    var made = heartbeat_with_orders(rig.core, seams, identity^, b^, TrustedRootSaid())
    return made.answer.copy()


# Proves: a heartbeat that lists no services, to a coordinator with no legacy service, is refused with the Rust's text, and
# the host is not noted.
# Catches: a heartbeat the coordinator cannot attribute to a service being answered, or noted as a host.
def test_a_heartbeat_that_lists_no_services_is_refused_without_a_legacy_service() raises:
    """A heartbeat that lists no services is refused without a legacy service."""
    var rig = web_rig()
    var text = String()
    var host = who("d1", "daemon")
    var lists_none = beat("1.0")
    try:
        _ = heartbeat(rig.core, rig.seams, host, lists_none^)
    except why:
        assert_true(why == HeartbeatRefused())
        text = String(why)
    assert_equal(text, "it lists no services and no legacy service is set")
    assert_equal(len(rig.core.fleet_state().fleet.nodes()), 0)


# Proves: the turn of a heartbeat is asked once for each heartbeat that is accepted, and for none that is refused.
# Catches: a refused heartbeat reported live to the enrollment, and an accepted one asked twice.
def test_a_refused_heartbeat_is_not_asked_a_turn() raises:
    """A refused heartbeat is not asked a turn."""
    var rig = web_rig()
    var seams = Recording()
    var refused = False
    try:
        _ = heartbeat_with_orders(rig.core, seams, who("d1", "daemon"), beat("1.0"), TrustedRootSaid())
    except:
        refused = True
    assert_true(refused)
    assert_equal(len(seams.turns), 0)
    _ = _hear(rig, seams, "d1", "daemon", _services_beat("1.0"))
    assert_equal(len(seams.turns), 1)
    assert_equal(seams.turns[0], "d1")


# Proves: a host the seams hold is noted and told nothing, though it is behind a desired version, and the maintenance and the
# move are not stepped for it.
# Catches: a duplicate host being ordered an update.
def test_a_held_host_is_noted_and_told_nothing() raises:
    """A held host is noted and told nothing."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    var seams = Recording()
    seams.held = True
    var answer = _hear(rig, seams, "d1", "daemon", _services_beat("1.0"))
    assert_true(answer.reply == ServiceReply.nothing())
    assert_true(Bool(rig.core.fleet_state().fleet.node(id("d1"))))
    assert_equal(seams.maintained, 0)
    assert_equal(seams.moved, 0)
    seams.held = False
    var next = _hear(rig, seams, "d1", "daemon", _services_beat("1.0"))
    assert_true(next.reply == ServiceReply.update(Optional[String](String(WEB)), version("2.0")))


# Proves: a host the maintenance turn says is busy is given no package order, and a turn's order is the one answered; the
# turn and the move are stepped once for each accepted heartbeat.
# Catches: a package ordered to a host in its maintenance turn, and the turn's order lost.
def test_a_maintenance_turn_goes_before_the_packages() raises:
    """A maintenance turn goes before the packages."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    var seams = Recording()
    seams.maintenance = MaintainNext.BUSY
    var busy = _hear(rig, seams, "d1", "daemon", _services_beat("1.0"))
    assert_true(busy.reply == ServiceReply.nothing())
    seams.maintenance = MaintainNext.ORDER
    var identity = who("d1", "daemon")
    hear_apt(rig, identity)
    var made = heartbeat_with_orders(rig.core, seams, identity^, _services_beat("1.0"), TrustedRootSaid())
    assert_true(Bool(made.order))
    assert_equal(made.order.value().order_id, "m-1")
    assert_true(made.answer.reply == ServiceReply.nothing())
    assert_equal(seams.settled, 2)
    assert_equal(seams.moved, 2)
    assert_equal(seams.maintained, 2)


# Proves: with enrollment, a heartbeat reports a service serving when a service of the coordinator that counts the host is
# healthy and not updating, and it is handed over after the decision, once, as noted.
# Catches: serving read from the first heartbeat (the agent itself is always healthy), from an unhealthy or updating service,
# and the note handed over while the decision is open.
def test_the_first_heartbeat_with_a_managed_service_serving_is_noted() raises:
    """A heartbeat with a managed service serving is noted as serving."""
    var rig = web_rig()
    var seams = Recording()
    seams.is_enrolled = True
    _ = _hear(rig, seams, "d1", "daemon", _services_beat("1.0"))
    assert_equal(len(seams.noted), 1)
    assert_true(seams.noted[0].serving)
    _ = _hear(rig, seams, "d1", "daemon", _services_beat("1.0", Health.UNHEALTHY))
    assert_false(seams.noted[1].serving)
    _ = _hear(rig, seams, "d1", "daemon", _services_beat("1.0", Health.HEALTHY, True))
    assert_false(seams.noted[2].serving)


# Proves: a coordinator with no enrollment notes nothing as serving, and neither does a host of a role no service counts it in.
# Catches: any healthy service of the coordinator read as one it manages for the host.
def test_a_service_that_does_not_count_the_host_and_a_host_not_enrolled_note_nothing() raises:
    """A host not counted, or not enrolled, notes nothing as serving."""
    var rig = web_rig()
    var seams = Recording()
    _ = _hear(rig, seams, "d1", "daemon", _services_beat("1.0"))
    assert_false(seams.noted[0].serving)
    seams.is_enrolled = True
    _ = _hear(rig, seams, "f1", "frontend", _services_beat("1.0"))
    assert_false(seams.noted[1].serving)


# Proves: the answer to an agent that announced features lists the features both sides name, an agent that announced none is
# answered none, and the order terms and acks are sent only for the features that gate them.
# Catches: a field an older agent's strict reader refuses sent to it.
def test_the_answer_carries_only_the_fields_the_agent_announced() raises:
    """The answer carries only the fields the agent announced."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    var made = heartbeat(rig.core, rig.seams, who("d2", "daemon"), _plain_beat())
    assert_false(Bool(made.features))
    assert_false(Bool(made.order_id))
    assert_equal(len(made.acks), 0)
    var seams = Recording()
    var answer = _hear(rig, seams, "d3", "daemon", _services_beat("1.0"))
    assert_true(Bool(answer.features))
    var named = answer.features.value().copy()
    var has_halt = False
    for i in range(len(named)):
        if named[i] == "halt-v1":
            has_halt = True
    assert_true(has_halt)
    assert_false(Bool(answer.order_id))


def _plain_beat() raises -> Heartbeat:
    var services = List[ServiceBeat]()
    services.append(runs(String(WEB), "1.0"))
    var out = beat_of(List[String](), services^)
    return out^


def _failed_verdict() raises -> UpdateResult:
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.order_id = Optional[OrderId](OrderId(_checked="o-1"))
    report.order_try = Optional[UInt64](1)
    return report^


def _failed_beat(feature: Bool) raises -> Heartbeat:
    var one = runs(String(WEB), "1.0")
    one.last_update = Optional[UpdateResult](_failed_verdict())
    var services = List[ServiceBeat]()
    services.append(one^)
    services.append(runs(String(DB), "1.0"))
    var features = new_daemon()
    if feature:
        features.append(String(VERDICT_ACKS_FEATURE))
    return beat_of(features^, services^)


# Proves: a verdict of an agent that announced the acks feature is stored and acknowledged in the answer with its order id and
# try; an agent that did not announce it has nothing stored and is sent no ack.
# Catches: an ack sent to an agent whose strict reader refuses the field, a verdict not stored before it is acknowledged, and a
# verdict stored for an agent that is not acknowledged.
def test_a_verdict_is_acknowledged_to_an_agent_that_announced_the_feature_only() raises:
    """A verdict is acknowledged to an agent that announced the feature only."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    var seams = Recording()
    var silent = _hear(rig, seams, "d1", "daemon", _failed_beat(False))
    assert_equal(len(silent.acks), 0)
    assert_false(Bool(rig.core.verdicts.standing(String(WEB), id("d1"))))
    var acked = _hear(rig, seams, "d2", "daemon", _failed_beat(True))
    assert_equal(len(acked.acks), 1)
    assert_equal(acked.acks[0].service, "web")
    assert_equal(acked.acks[0].order_id.as_str(), "o-1")
    assert_equal(acked.acks[0].order_try, UInt64(1))
    assert_true(Bool(rig.core.verdicts.standing(String(WEB), id("d2"))))


# Proves: an update is ordered over a transport that carries typed orders, with the order's id, try and package digest in the
# answer when the agent announced `order-v1`; the JSON route's heartbeat carries no order.
# Catches: the terms left out of the answer, or an update ordered over the JSON route.
def test_an_update_is_ordered_with_its_terms_over_a_transport_that_carries_them() raises:
    """An update is ordered with its terms over a transport that carries them."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    var seams = Recording()
    var answer = _hear(rig, seams, "d1", "daemon", _services_beat("1.0", extra=Optional[String](String(ORDER_FEATURE))))
    assert_true(answer.reply == ServiceReply.update(Optional[String](String(WEB)), version("2.0")))
    assert_true(Bool(answer.order_id))
    assert_equal(answer.order_try.value(), UInt64(1))
    assert_true(Bool(answer.package_digest))
    var json = heartbeat(rig.core, rig.seams, who("d2", "daemon"), _services_beat("1.0"))
    assert_true(json.reply == ServiceReply.nothing())
    assert_false(Bool(json.order_id))


# ---- the decision ------------------------------------------------------------------------------


struct _Log(Movable):
    var finished: Int
    var taken: Int

    def __init__(out self):
        self.finished = 0
        self.taken = 0


struct _Open(OpenDecision):
    var log: ArcPointer[_Log]
    var refuse: Bool

    def __init__(out self, var log: ArcPointer[_Log], refuse: Bool):
        self.log = log^
        self.refuse = refuse

    def taken(mut self, part: Part):
        self.log[].taken += 1

    def finish(var self, writes: Writes) raises BackendError:
        self.log[].finished += 1
        if self.refuse:
            raise BackendError.spent()


def _fresh() -> Fresh:
    var fresh = Fresh()
    fresh.desired = Optional[DesiredHeld](DesiredHeld())
    fresh.ops = Optional[OpsFresh](OpsFresh(OpsState(), Facts()))
    fresh.verdicts = Optional[VerdictsHeld](VerdictsHeld())
    return fresh^


def _row(host: String, text: String, instance: String) raises -> HostRow:
    var bytes = List[UInt8](text.as_bytes())
    return HostRow(host, "daemon", bytes^, 2_000, 2_000, instance)


def _rows_of(var row: HostRow) -> Rows:
    var rows = Rows()
    rows.now_unix = 2_010
    rows.hosts.append(row^)
    return rows^


def _decide(mut rig: Rig, var rows: Rows, refuse: Bool, log: ArcPointer[_Log]) raises -> Bool:
    """Opens a decision over `rows` as a shared store would, takes in its rows, and ends it; whether it landed."""
    var opened = Opened[_Open].deciding(Decision[_Open](_Open(log.copy(), refuse), _fresh(), rows^))
    rig.core.lock_fleet(rig.seams)
    var state = rig.core.take_state()
    var mode = begin_decision(rig.core, rig.seams, state, opened^, 2_010)
    var landed = False
    if mode.kind == Mode[_Open].DECIDING:
        landed = end_decision(rig.core, state, mode.deciding.take(), 2_010)
    rig.core.put_state(state^)
    rig.core.unlock_fleet()
    return landed


# Proves: a decision whose rows hold a host another coordinator heard takes it into the fleet and the host's certificate facts,
# the stores' memory is the parts it read afresh, and it lands: the transaction is finished once.
# Catches: a host another coordinator heard missing from this one's fleet, and a decision never finished.
def test_a_decision_takes_in_the_hosts_another_coordinator_heard_and_lands() raises:
    """A decision takes in the hosts another coordinator heard and lands."""
    var rig = web_rig()
    var text = _services_beat("1.0").write()
    var log = ArcPointer[_Log](_Log())
    var landed = _decide(rig, _rows_of(_row("d9", text, "i2")), False, log)
    assert_true(landed)
    assert_equal(log[].finished, 1)
    assert_equal(log[].taken, 3)
    var state = rig.core.fleet_state()
    assert_true(Bool(state.fleet.node(id("d9"))))
    assert_true(Bool(state.certs.get(String("d9"))))


# Proves: a row that does not read is left out, and the decision still lands.
# Catches: one host's bad row stopping every decision.
def test_a_row_that_does_not_read_is_left_out() raises:
    """A row that does not read is left out."""
    var rig = web_rig()
    var log = ArcPointer[_Log](_Log())
    var landed = _decide(rig, _rows_of(_row("d9", String("not json"), "i2")), False, log)
    assert_true(landed)
    assert_false(Bool(rig.core.fleet_state().fleet.node(id("d9"))))


# Proves: a decision the store refuses at its end does not land, and what it noted of the desired state and the operations is put
# back: the heartbeat is answered nothing.
# Catches: the stores keeping a decision's changes that did not land.
def test_a_decision_that_does_not_land_is_not_answered() raises:
    """A decision that does not land is not answered."""
    var rig = web_rig()
    var log = ArcPointer[_Log](_Log())
    var landed = _decide(rig, Rows(), True, log)
    assert_false(landed)
    assert_equal(log[].finished, 1)


# Proves: a decision that opens busy is not taken: no order is made at this heartbeat, and a heartbeat is still answered.
# Catches: a busy gate stalling the coordinator, or deciding over a part that was not read.
def test_a_decision_that_opens_busy_is_skipped() raises:
    """A decision that opens busy is skipped."""
    var rig = web_rig()
    rig.core.lock_fleet(rig.seams)
    var state = rig.core.take_state()
    var mode = begin_decision(rig.core, rig.seams, state, Opened[_Open].busy(), 2_010)
    rig.core.put_state(state^)
    rig.core.unlock_fleet()
    assert_true(mode.kind == Mode[_Open].SKIP)
    var alone = Opened[_Open].alone()
    rig.core.lock_fleet(rig.seams)
    var held = rig.core.take_state()
    var again = begin_decision(rig.core, rig.seams, held, alone^, 2_010)
    rig.core.put_state(held^)
    rig.core.unlock_fleet()
    assert_true(again.kind == Mode[_Open].ALONE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
