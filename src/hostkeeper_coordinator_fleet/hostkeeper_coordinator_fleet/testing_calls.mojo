# =============================================================================
# testing_calls.mojo -- the builders the coordinator-level tests (a rig answering heartbeats) share.
# =============================================================================
#
# Test support, as testing.mojo is: the helpers of crates/hostkeeper-coordinator/src/assign_support.rs (`told`, `order_to`,
# `absent`, `why_of`, `install`, `uninstall_order`), of marks_support.rs (`INSTALLER`, `AGENT`, `OLD_DAEMON`, `operator`,
# `update_order`, `update`), the halt tests' reads of the ops store (`halted_by`, `entries`, `generation`) and the
# builders of a legacy-service rig over a definition (`rollback_tests.rs` `rig`, `restart`, `round`, `seed`). The rig itself is
# testing.mojo's. It is a public module, since a test file cannot import a sibling test file.
# =============================================================================

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import ForceRequest, ForceResponse, SkippedHost
from hostkeeper_proto.release import Target
from hostkeeper_wire.answer import HaltGenerations
from hostkeeper_wire import (
    Class,
    Health,
    Heartbeat,
    HostId,
    LocalHalt,
    ORDER_FEATURE,
    OrderId,
    Outcome,
    PackageDigest,
    Phase,
    ServiceBeat,
    ServiceReply,
    Token,
    UpdateResult,
    Version,
)

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept

from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE, TARGET_FEATURE
from hostkeeper_decide.decide_types import Why
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import LEGACY, beat, digest, id, version

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.ops_state import HostOps
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.desired import Desired as StoreDesired

from hostkeeper_decide.testing import with_kbf

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_fleet.clear_record_call import ClearRefused, clear_record
from hostkeeper_coordinator_fleet.heartbeat import HeartbeatRefused, heartbeat, heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.force_call import force
from hostkeeper_coordinator_fleet.force_targets import ForceRefused
from hostkeeper_coordinator_fleet.halt import decide
from hostkeeper_coordinator_fleet.halt_clear import lifted_entry, past_held
from hostkeeper_coordinator_fleet.order_terms import order_id_text
from hostkeeper_coordinator_fleet.orders import Order, install_order_id, target_of
from hostkeeper_coordinator_fleet.testing import (
    Rig,
    beat_of,
    heartbeat_native_typed,
    rig_of,
    runs,
    set_native,
    who,
)
from hostkeeper_coordinator_fleet.testing_rollback import definition, failure
from hostkeeper_coordinator_fleet.testing_rollback import release as release_kinds


def installer() -> List[String]:
    """The features of a daemon that also takes the `install` and `uninstall` verbs (`marks_support::INSTALLER`)."""
    var out = List[String]()
    out.append(String("heartbeat-v2"))
    out.append(String("halt-v1"))
    out.append(String("deferred-v1"))
    out.append(String("forced-v1"))
    out.append(String("abort-v1"))
    out.append(String("install-v1"))
    out.append(String(TARGET_FEATURE))
    return out^


def agent() -> List[String]:
    """The features of a daemon that reads order terms and takes installs and forces (`marks_support::AGENT`)."""
    var out = List[String]()
    out.append(String("heartbeat-v2"))
    out.append(String("halt-v1"))
    out.append(String("deferred-v1"))
    out.append(String("forced-v1"))
    out.append(String("abort-v1"))
    out.append(String("install-v1"))
    out.append(String(ORDER_FEATURE))
    return out^


def old_daemon() -> List[String]:
    """The features of a daemon that predates the force and the abort, and announces `target-v1` as every daemon of a release
    that picks entries does (`marks_support::OLD_DAEMON`)."""
    var out = List[String]()
    out.append(String("heartbeat-v2"))
    out.append(String("halt-v1"))
    out.append(String("deferred-v1"))
    out.append(String(TARGET_FEATURE))
    return out^


def operator() -> Operator:
    """The operator, with the token named `operator` (`marks_support::operator`): a name `TokenName.parse` accepts, built
    without it so that the callers need not raise."""
    return Operator.named(TokenName(_checked=String("operator")))


def caller() -> Caller:
    """The operator as a caller."""
    return Caller.of_operator(operator())


def one(var item: ServiceBeat) -> List[ServiceBeat]:
    """A list of the one service beat `item`."""
    var out = List[ServiceBeat]()
    out.append(item^)
    return out^


def absent(service: String, running: String) raises -> ServiceBeat:
    """`service` as a host reports it staged and never run: `absent`, at `running` (`assign_support::absent`)."""
    var out = runs(service, running)
    out.health = Health.ABSENT
    return out^


struct Told(Movable):
    """What a host is told: the reply of the JSON answer and the typed order of the transport that carries them, and the try the
    answer names for an update."""

    var reply: ServiceReply
    var order: Optional[Order]
    var answer_try: Optional[UInt64]
    var halts: HaltGenerations

    def __init__(
        out self,
        var reply: ServiceReply,
        var order: Optional[Order],
        var answer_try: Optional[UInt64],
        var halts: HaltGenerations = HaltGenerations(),
    ):
        self.reply = reply^
        self.order = order^
        self.answer_try = answer_try^
        self.halts = halts^


def told(mut rig: Rig, host: String, var services: List[ServiceBeat]) raises -> Told:
    """What `host`, a daemon of the role `daemon` that takes installs, is told when it lists `services`
    (`assign_support::told`)."""
    return ask_typed(rig, host, String("daemon"), beat_of(installer(), services^))


def ask_typed(mut rig: Rig, host: String, role_name: String, var b: Heartbeat) raises -> Told:
    """The reply and the operator's order for a heartbeat of `host` (role `role_name`) over a transport that carries typed
    orders (`marks_support::ask_typed`)."""
    var made = heartbeat_native_typed(rig, who(host, role_name), b^)
    return Told(made.answer.reply.copy(), made.order.copy(), made.answer.order_try, made.answer.halts.copy())


def ask_json(mut rig: Rig, host: String, role_name: String, var b: Heartbeat) raises -> ServiceReply:
    """The reply to a heartbeat of `host` (role `role_name`) on the JSON route, which carries no order
    (`marks_support::ask_json`)."""
    var identity = who(host, role_name)
    var seams = rig.seams.copy()
    try:
        return heartbeat(rig.core, seams, identity, b^).reply.copy()
    except _:
        raise Error(host, "'s heartbeat was refused")


def json_answer(mut rig: Rig, host: String, role_name: String, var b: Heartbeat) raises -> String:
    """The answer to a heartbeat on the JSON route as the bytes it sends."""
    var identity = who(host, role_name)
    var seams = rig.seams.copy()
    try:
        return write_text(heartbeat(rig.core, seams, identity, b^).to_json())
    except _:
        raise Error(host, "'s heartbeat was refused")


def order_to(mut rig: Rig, host: String, var services: List[ServiceBeat]) raises -> Optional[Order]:
    """The order `told` gives `host`, which must answer nothing on the JSON reply (`assign_support::order_to`)."""
    var out = told(rig, host, services^)
    if out.reply != ServiceReply.nothing():
        raise Error(host, " was told something on the JSON reply")
    return out.order.copy()


def is_install_of(order: Optional[Order], service: String) -> Bool:
    """Whether `order` is the install of `service`."""
    return Bool(order) and order.value().kind == Order.INSTALL and order.value().service == service


def is_update_of(order: Optional[Order], service: String) -> Bool:
    """Whether `order` is an update of `service`."""
    return Bool(order) and order.value().kind == Order.UPDATE and order.value().service == service


def is_force_of(order: Optional[Order], service: String) -> Bool:
    """Whether `order` is a force of `service`."""
    return Bool(order) and order.value().kind == Order.FORCE and order.value().service == service


def why_of(rig: Rig, service: String, host: String) raises -> Optional[Why]:
    """Why the gate holds `service` on `host` now, or none when it would order it (`assign_support::why_of`)."""
    var state = rig.core.fleet_state()
    return decide(
        rig.core.ops,
        rig.core.services,
        rig.core.desired_for(rig.core.services),
        service,
        state.fleet,
        id(host),
        rig.core.now(),
    ).why()


def halted_by(rig: Rig, service: String) -> Optional[String]:
    """The host whose report halted `service`: empty for an operator's halt; none when no halt stands."""
    var halt = rig.core.ops.state().halt_in(Optional[GroupName](), service)
    if halt:
        return Optional[String](halt.value().node_id.copy())
    return Optional[String]()


def entries(rig: Rig, action: String) raises -> List[AuditEntry]:
    """The audit entries of `action`."""
    var out = List[AuditEntry]()
    var all = rig.core.ops.audit_after(0)
    for i in range(len(all)):
        if all[i].action == action:
            out.append(all[i].copy())
    return out^


def seed_marks(rig: Rig, service: String, var marks: ServiceOps) raises:
    """Puts `marks` in the ops store as the marks of `service`, as a crash would leave the file."""
    var open = rig.core.ops.open_change(Write.BEFORE_MEMORY)
    _ = open.state.services.insert(service, marks^)
    _ = rig.core.ops.land(open^, AuditEntry.new(String("operator"), String("seed")))


def tainted_halt(node: String, target: String) raises -> Halt:
    """A hook halt of `node` for the check `tainted`, at `target` (the halt the rollback tests seed)."""
    return Halt(node.copy(), String("tainted"), version(target), Optional[UpdateResult](), HaltOrigin.HOOK)


def definition_rig(extra: String, body: String, then: Int = 2000) raises -> Rig:
    """A rig whose coordinator runs the legacy service of `definition(extra)`, with `body` desired, set at the
    clock of 1000 the rig starts at, and the clock moved on to `then`, past the quiet start (`rollback_tests::rig`)."""
    var rig = Rig(Services.parse(definition(extra)), Optional[String](String(LEGACY)), Fake())
    set_native(rig, String(LEGACY), body)
    rig.at(then)
    return rig^


def restart_with(mut rig: Rig, extra: String) raises:
    """The same stores, a coordinator that starts now over the legacy service of `definition(extra)`
    (`rollback_tests::restart`)."""
    rig.services = Services.parse(definition(extra))
    rig.restart()


def set_plain(rig: Rig, service: String, version_text: String, n: Int = 1) raises:
    """CI's set of `service` to `version_text` with the release of the entry `n` pins and no limit (`marks_support::set`)."""
    set_native(rig, service, String('{"version":"', version_text, '","min_up":{"storage":0,"frontend":0}}'), n)


def call_clear_record(mut rig: Rig, node: String, service: String) raises ClearRefused -> String:
    """`Hosts.ClearRecord` of `service` on `node` as the operator, over the coordinator's ops store, services and fleet state:
    the order id, or the refusal."""
    var by = caller()
    rig.core.lock_fleet(rig.seams)
    var state = rig.core.take_state()
    var made = String()
    var refused = Optional[ClearRefused]()
    try:
        made = clear_record(by, rig.core.ops, rig.core.services, state, node, service)
    except why:
        refused = Optional[ClearRefused](why^)
    rig.core.put_state(state^)
    rig.core.unlock_fleet()
    if refused:
        raise refused.take()
    return made^


def queue_abort(mut rig: Rig, host: String, service: String, order_id: String) raises:
    """Queues an `abort` of `service` for `host`, as the operator's call does."""
    rig.core.lock_fleet(rig.seams)
    var state = rig.core.take_state()
    state.queue_abort(id(host), service, order_id)
    rig.core.put_state(state^)
    rig.core.unlock_fleet()


def set_without_release(rig: Rig, service: String, version_text: String) raises:
    """CI's set of `service` to `version_text` with no release (`order_terms_tests::set_without_release`)."""
    var wanted = StoreDesired.parse(String('{"version":"', version_text, '","min_up":{"storage":0,"frontend":0}}'))
    _ = rig.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept]())
    rig.core.waits.changed()


# ---- the legacy service over six hosts (rollback_tests.rs `round`, `marks`, `wanted`) ----------------------------


def hosts() -> List[String]:
    """The six hosts of the rollback tests, in node order."""
    var out = List[String]()
    for i in range(6):
        out.append(String("d", i + 1))
    return out^


@fieldwise_init
struct Say(Copyable, Movable):
    """What a host says in a round instead of a healthy 1.0."""

    var host: String
    var beat: Heartbeat


def round(mut rig: Rig, at: Int, said: List[Say]) raises -> List[ServiceReply]:
    """One heartbeat of every host at `at`, each as `said` says or healthy at 1.0, in node order; the replies of each
    (`rollback_tests::round`)."""
    rig.at(at)
    var out = List[ServiceReply]()
    var names = hosts()
    for i in range(len(names)):
        var b = beat("1.0")
        for j in range(len(said)):
            if said[j].host == names[i]:
                b = said[j].beat.copy()
        var made = heartbeat_native_typed(rig, who(names[i], String("daemon")), b^)
        out.append(made.answer.reply.copy())
    return out^


def two_failed() raises -> List[Say]:
    """Two hosts of six fail a release after the commit, one at the gate (`rollback_tests::two_failed`)."""
    var kinds = release_kinds()
    var out = List[Say]()
    out.append(Say(String("d1"), failure(kinds[0], kinds[1], "2.0")))
    out.append(Say(String("d2"), failure(Optional[Phase](Phase.GATE_RELEASE), Optional[Class](), "2.0")))
    return out^


def wanted(rig: Rig) raises -> Version:
    """The desired version of the legacy service."""
    return rig.core.desired.get(String(LEGACY)).value().version.copy()


def marks_of(rig: Rig) -> ServiceOps:
    """The marks of the legacy service as the coordinator holds them."""
    return rig.core.ops.marks(String(LEGACY))


def persisted(rig: Rig) -> ServiceOps:
    """The marks of the legacy service as the backend holds them committed."""
    var held = rig.fake.ops().services.get(String(LEGACY))
    if held:
        return held.take()
    return ServiceOps()


def persisted_wanted(rig: Rig) raises -> Version:
    """The desired version of the legacy service as the backend holds it committed."""
    return rig.fake.desired().desired.get(String(LEGACY)).value().version.copy()


def membership_rig(text: String, services: List[String]) raises -> Rig:
    """A rig past the quiet start over the services of `text` and the legacy service, each of `services` but the legacy one
    desired at 3.0 (`membership_tests::rig`)."""
    var rig = rig_of(with_kbf(text), Optional[String](String(LEGACY)))
    for i in range(len(services)):
        set_native(rig, services[i], String('{"version":"3.0","min_up":{"storage":0,"frontend":0}}'))
    return rig^


def label_host(rig: Rig, node: String, key: String, value: String) raises:
    """The operator gives the host `node` the label `key` with `value`."""
    var open = rig.core.ops.open_change(Write.BEFORE_MEMORY)
    var labels = OrderedMap[String]()
    _ = labels.insert(key, value)
    _ = open.state.hosts.insert(node, HostOps(labels^))
    _ = rig.core.ops.land(open^, AuditEntry.new(String("operator"), String("set_labels")))


def clear_halt_as_operator(rig: Rig, service: String, reason: String) raises -> AuditEntry:
    """The change the operator's `clear_halt` makes of `service` (the call is a later step's): the halt standing is lifted
    and acknowledged by `clear_standing`'s rule, the generation counts, and the `clear_halt` entry is audited, committed
    before memory. Raises the Rust's refusal `the service is not halted` when no halt stands."""
    var open = rig.core.ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.marks_in(Optional[GroupName](), service)
    var lifted = past_held(marks, Optional[UInt64]())
    if not lifted:
        rig.core.ops.abandon(open^)
        raise Error("the service is not halted")
    open.state.put_marks_in(Optional[GroupName](), service, marks^)
    return rig.core.ops.land(open^, lifted_entry(operator(), service, Optional[GroupName](), lifted.value(), reason))


def hold_host(rig: Rig, service: String, node: String) raises:
    """The operator holds `service` on the host `node` (the call's change: a hold mark in the ops state, audited)."""
    var open = rig.core.ops.open_change(Write.BEFORE_MEMORY)
    open.state.holds.append(HoldMark(service.copy(), HoldScope.host(node), String("held"), String("operator"), 0))
    _ = rig.core.ops.land(open^, AuditEntry.new(String("operator"), String("hold")))


def unhold_host(rig: Rig, service: String, node: String) raises:
    """The operator releases the hold of `service` on the host `node`."""
    var open = rig.core.ops.open_change(Write.BEFORE_MEMORY)
    var kept = List[HoldMark]()
    for i in range(len(open.state.holds)):
        var mark = open.state.holds[i].copy()
        if not (mark.service == service and mark.scope == HoldScope.host(node)):
            kept.append(mark^)
    open.state.holds = kept^
    _ = rig.core.ops.land(open^, AuditEntry.new(String("operator"), String("unhold")))


def force_rollback_daemon() -> List[String]:
    """The features of a daemon that announced `force-rollback-v1` too (`force_rollback_tests::DAEMON`)."""
    var out = agent()
    out.append(String(TARGET_FEATURE))
    out.append(String(FORCE_ROLLBACK_FEATURE))
    return out^


def call_force(mut rig: Rig, request: ForceRequest) raises ForceRefused -> ForceResponse:
    """`Releases.Force` as the operator, over the coordinator's stores, services and fleet state (`force_tests::force`)."""
    var by = caller()
    rig.core.lock_fleet(rig.seams)
    var state = rig.core.take_state()
    var made = ForceResponse(List[ProtoEntry](), List[String](), 0, List[SkippedHost]())
    var refused = Optional[ForceRefused]()
    try:
        made = force(by, rig.core.ops, rig.core.desired, rig.core.services, state, request, rig.core.now())
    except why:
        refused = Optional[ForceRefused](why^)
    rig.core.put_state(state^)
    rig.core.unlock_fleet()
    if refused:
        raise refused.take()
    return made^


def set_web(rig: Rig, version_text: String, n: Int) raises:
    """CI sets `web` to `version_text` with the package digest `digest(n)` registered (`marks_support::set`)."""
    set_native(rig, String("web"), String('{"version":"', version_text, '","min_up":{"storage":0,"frontend":0}}'), n)


def marks_of_service(rig: Rig, service: String) -> ServiceOps:
    """The marks of `service` as the coordinator holds them."""
    return rig.core.ops.marks(service)


# ---- a host that heartbeats every 15 seconds (readiness_restart_tests.rs `tell`, `settle`, `beat_at`) --------------


comptime PERIOD: Int = 15
"""Seconds between the heartbeats of a live host."""


struct Said(Movable):
    """What a host said in its last heartbeat of `beat_at`: its features and its services, and when."""

    var features: List[String]
    var services: List[ServiceBeat]
    var at: Int
    var heard: Bool

    def __init__(out self):
        self.features = List[String]()
        self.services = List[ServiceBeat]()
        self.at = 0
        self.heard = False


def beat_at(
    mut rig: Rig, mut said: Said, at: Int, host: String, features: List[String], services: List[ServiceBeat]
) raises -> Told:
    """The answer and the order for one heartbeat of `host` at `at` that announces `features`, after a silence if the host
    was silent."""
    rig.at(at)
    said.features = features.copy()
    said.services = services.copy()
    said.at = at
    said.heard = True
    return ask_typed(rig, host, String("daemon"), beat_of(features, services.copy()))


def json_at(
    mut rig: Rig, mut said: Said, at: Int, host: String, features: List[String], services: List[ServiceBeat]
) raises -> ServiceReply:
    """The reply to a heartbeat of `host` at `at` over the JSON route, which carries no order. The host is heard then, so the
    next `tell` repeats what it said last from `at` on; what it said last is not changed."""
    rig.at(at)
    said.at = at
    return ask_json(rig, host, String("daemon"), beat_of(features, services.copy()))


def tell(
    mut rig: Rig, mut said: Said, at: Int, host: String, features: List[String], services: List[ServiceBeat]
) raises -> Told:
    """The answer and the order for a heartbeat of `host` at `at`, the host having repeated its last heartbeat every
    `PERIOD` seconds since it said it, so that no silence of the host ends a window the test means to keep open. A host
    the coordinator has not heard sends none."""
    if said.heard:
        var next = said.at + PERIOD
        var last_features = said.features.copy()
        var last_services = said.services.copy()
        while next < at:
            _ = beat_at(rig, said, next, host, last_features, last_services)
            next += PERIOD
    return beat_at(rig, said, at, host, features, services)


def set_with_readiness(rig: Rig, service: String, version_text: String, n: Int, readiness: String) raises:
    """CI sets `service` to `version_text` with a release whose entry for the platform pins `digest(n)` and whose manifest has
    a health URL and `readiness` (the text of its JSON object; none when empty)."""
    var wanted = StoreDesired.parse(String('{"version":"', version_text, '","min_up":{"storage":0,"frontend":0}}'))
    var manifest = String('{"health_url":"http://127.0.0.1:9300/readyz"')
    if len(readiness.as_bytes()) > 0:
        manifest += String(',"readiness":', readiness)
    manifest += String("}")
    var targets = String(
        '{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(n), '","manifest":', manifest, "}]}}"
    )
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = rig.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))
    rig.core.waits.changed()


def set_targets(rig: Rig, service: String, version_text: String, targets: String) raises:
    """CI sets `service` to `version_text` with a release of the targets JSON `targets` (`marks_support::set_targets`)."""
    var wanted = StoreDesired.parse(String('{"version":"', version_text, '","min_up":{"storage":0,"frontend":0}}'))
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = rig.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))
    rig.core.waits.changed()


def ask_heard(mut rig: Rig, host: String, role_name: String, var b: Heartbeat) raises -> Told:
    """The reply and the typed order for a heartbeat of `host` over a transport that carries typed orders, without noting
    what its daemon lists: what an earlier `hear_installers` kept stands (`marks_support::ask_heard`)."""
    var seams = rig.seams.copy()
    var made = heartbeat_with_orders(rig.core, seams, who(host, role_name), b^, TrustedRootSaid())
    return Told(made.answer.reply.copy(), made.order.copy(), made.answer.order_try, made.answer.halts.copy())
