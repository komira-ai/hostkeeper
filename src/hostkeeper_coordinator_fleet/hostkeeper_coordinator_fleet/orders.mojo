# =============================================================================
# orders.mojo -- the typed orders a heartbeat answer carries, and which one a host is sent next.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/orders.rs (docs/design/hostkeeper-design.md, sections 3.9 and 4.1) and of the
# two functions that make an `Order` from other modules' state: `Queued::into_order` of auto_force.rs and `hooked` of
# force_rollback.rs. The typed orders go only over a transport that carries them (the `Order` of `hostkeeper.agent.v1`), and
# only to a daemon that announced the order's feature: `abort-v1` for an abort, `clear-record-v1` for a clear-record,
# `forced-v1` for a force (the coordinator's own among them), `install-v1` for an install or an uninstall,
# `maintenance-v1` for a `maintain`. The gate's update to a version below the one the host runs goes as a `force_rollback`
# to a daemon that announced `force-rollback-v1`, and as an `update` to any other. An abort and a clear-record are each
# sent once: taken from the queue when answered. A force's order goes to each host the force orders at every heartbeat
# until the host runs the version and is settled there, is running the force, or reported a verdict of the force's order
# id; a pair an operator held after the force was ordered is not sent it, unless the force included held pairs.
#
# Differences from the Rust:
# - `Order` is one struct whose `kind` says which of the eight orders it is, with the fields of them all (those a kind does
#   not use are empty); `to_proto` makes the `Order` message of the generated package. The `Maintain` order holds the
#   generated `Maintain` message itself, where the Rust has its own struct of it (the maintenance orders are a later step's);
# - `PickedTarget` is the generated `Target`, read from the JSON text the pick's entry kept (`target_of`), where the Rust
#   shares an `Arc` of it;
# - the services and the ops state are arguments: `next` takes the fleet state, the ops state, the services and the names of
#   the services the coordinator manages; `force_orders` is the free function the `OperatorForces` seam of halt_heal.mojo
#   is implemented with.
# =============================================================================

from proto_codec import decode_json_lenient

from hostkeeper_proto.agent import Abort, ClearHalt, ClearRecord, Force, ForceRollback, Install, Uninstall, Update
from hostkeeper_proto.agent import Order as ProtoOrder
from hostkeeper_proto.agent_maintenance import Maintain
from hostkeeper_proto.release import Target
from hostkeeper_wire import HostId, Version

from hostkeeper_coordinator_store.force import ForceRecord
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.registry import Digest

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.picks import order_of
from hostkeeper_decide.picks_state import PickEntry
from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.auto_queue import Queued
from hostkeeper_coordinator_fleet.bridge import group_of
from hostkeeper_coordinator_fleet.clear_record import FEATURE as CLEAR_RECORD_FEATURE
from hostkeeper_coordinator_fleet.consts import FORCED_FEATURE
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.force_plan import settled_at
from hostkeeper_coordinator_fleet.force_rollback import rolls_back

comptime ABORT_FEATURE: StaticString = "abort-v1"
"""The feature of a daemon that takes the `abort` verb."""

comptime INSTALL_ID_DIGITS: Int = 24
"""How many digits of the package digest an install's order id names."""


def install_order_id(digest: Digest) -> String:
    """The order id of the install of the package `digest`: `install-` and the first 24 digits of the digest, so the same
    package is the same order wherever it is asked for and a try of it is told from a try of another."""
    var text = digest.as_str()
    if len(text.as_bytes()) > INSTALL_ID_DIGITS:
        return "install-" + String(text[byte=0:INSTALL_ID_DIGITS])
    return "install-" + text


def target_of(entry: PickEntry) -> Optional[Target]:
    """The entry the pick found as the `Target` an order carries: read from the JSON text the entry kept; none for an entry
    that kept none."""
    if len(entry.target_json.as_bytes()) == 0:
        return Optional[Target]()
    try:
        return Optional[Target](decode_json_lenient[Target](entry.target_json))
    except:
        return Optional[Target]()


struct Order(Copyable, Movable):
    """What a heartbeat answer orders on a transport that carries typed orders."""

    comptime UPDATE: Int = 0
    """The rollout gate's update, with its terms."""
    comptime FORCE_ROLLBACK: Int = 1
    """The gate's update to a version below the one the host runs, a hooked update that is not refused for it."""
    comptime ABORT: Int = 2
    """An abort an operator queued."""
    comptime CLEAR_RECORD: Int = 3
    """A clear-record an operator queued."""
    comptime FORCE: Int = 4
    """A force: an operator's standing one or one the coordinator orders by itself."""
    comptime INSTALL: Int = 5
    """The gate's install of an unlisted service."""
    comptime UNINSTALL: Int = 6
    """The gate's uninstall of an assigned-off service."""
    comptime MAINTAIN: Int = 7
    """A maintenance run's step."""

    var kind: Int
    var service: String
    var version: Optional[Version]
    """The version of an update, a rollback, a force or an install."""
    var digest: String
    """The package digest of an update, a rollback, a force or an install."""
    var index_digest: Optional[String]
    """The digest of the release index kept with the release, if any."""
    var halt_generation: UInt64
    """The halt generation a force carries."""
    var order_id: String
    var order_try: UInt64
    var target: Optional[Target]
    """The entry picked for the host."""
    var maintain: Optional[Maintain]

    def __init__(out self, kind: Int, var service: String, var order_id: String, order_try: UInt64):
        self.kind = kind
        self.service = service^
        self.version = Optional[Version]()
        self.digest = String()
        self.index_digest = Optional[String]()
        self.halt_generation = 0
        self.order_id = order_id^
        self.order_try = order_try
        self.target = Optional[Target]()
        self.maintain = Optional[Maintain]()

    @staticmethod
    def _with_package(
        kind: Int,
        var service: String,
        var version: Version,
        var digest: String,
        var index_digest: Optional[String],
        var order_id: String,
        order_try: UInt64,
        var target: Optional[Target],
    ) -> Self:
        var out = Self(kind, service^, order_id^, order_try)
        out.version = Optional[Version](version^)
        out.digest = digest^
        out.index_digest = index_digest^
        out.target = target^
        return out^

    @staticmethod
    def update(
        var service: String,
        var version: Version,
        var digest: String,
        var index_digest: Optional[String],
        var order_id: String,
        order_try: UInt64,
        var target: Optional[Target],
    ) -> Self:
        """The rollout gate's update, with the terms the JSON answer carries."""
        return Self._with_package(
            Self.UPDATE, service^, version^, digest^, index_digest^, order_id^, order_try, target^
        )

    @staticmethod
    def force_rollback(
        var service: String,
        var version: Version,
        var digest: String,
        var index_digest: Optional[String],
        var order_id: String,
        order_try: UInt64,
        var target: Optional[Target],
    ) -> Self:
        """The gate's update to a version below the one the host runs."""
        return Self._with_package(
            Self.FORCE_ROLLBACK, service^, version^, digest^, index_digest^, order_id^, order_try, target^
        )

    @staticmethod
    def install(
        var service: String,
        var version: Version,
        var digest: String,
        var index_digest: Optional[String],
        var order_id: String,
        order_try: UInt64,
        var target: Optional[Target],
    ) -> Self:
        """The gate's install of a service the host does not list."""
        return Self._with_package(
            Self.INSTALL, service^, version^, digest^, index_digest^, order_id^, order_try, target^
        )

    @staticmethod
    def force(
        var service: String,
        var version: Version,
        var digest: String,
        var index_digest: Optional[String],
        halt_generation: UInt64,
        var order_id: String,
        order_try: UInt64,
        var target: Optional[Target],
    ) -> Self:
        """A force of `version`, with the halt generation of the force."""
        var out = Self._with_package(
            Self.FORCE, service^, version^, digest^, index_digest^, order_id^, order_try, target^
        )
        out.halt_generation = halt_generation
        return out^

    @staticmethod
    def abort(var service: String, var order_id: String) -> Self:
        """An abort an operator queued: always try 1."""
        return Self(Self.ABORT, service^, order_id^, 1)

    @staticmethod
    def clear_record(var service: String, var order_id: String) -> Self:
        """A clear-record an operator queued: always try 1."""
        return Self(Self.CLEAR_RECORD, service^, order_id^, 1)

    @staticmethod
    def uninstall(var service: String, var order_id: String, order_try: UInt64) -> Self:
        """The gate's uninstall of a service assigned off."""
        return Self(Self.UNINSTALL, service^, order_id^, order_try)

    @staticmethod
    def maintain_of(var maintain: Maintain, var order_id: String, order_try: UInt64) -> Self:
        """A maintenance run's step."""
        var out = Self(Self.MAINTAIN, String(), order_id^, order_try)
        out.maintain = Optional[Maintain](maintain^)
        return out^

    def to_proto(self) -> ProtoOrder:
        """The `Order` message of `hostkeeper.agent.v1` this order is: its id and try, and the verb. An index digest that
        is none is the empty text."""
        var out = ProtoOrder(
            self.order_id.copy(),
            self.order_try,
            0,
            Optional[Update](),
            Optional[Install](),
            Optional[ForceRollback](),
            Optional[Force](),
            Optional[Uninstall](),
            Optional[Abort](),
            Optional[ClearHalt](),
            Optional[ClearRecord](),
            Optional[Maintain](),
        )
        var index = self.index_digest.copy().or_else(String())
        if self.kind == Self.UPDATE:
            out._oneof0_case = 1
            out.update = Optional[Update](
                Update(self.service.copy(), self.version.value().as_str(), self.digest.copy(), index^, self.target.copy())
            )
        elif self.kind == Self.INSTALL:
            out._oneof0_case = 2
            out.install = Optional[Install](
                Install(self.service.copy(), self.version.value().as_str(), self.digest.copy(), index^, self.target.copy())
            )
        elif self.kind == Self.FORCE_ROLLBACK:
            out._oneof0_case = 3
            out.force_rollback = Optional[ForceRollback](
                ForceRollback(
                    self.service.copy(), self.version.value().as_str(), self.digest.copy(), index^, self.target.copy()
                )
            )
        elif self.kind == Self.FORCE:
            out._oneof0_case = 4
            out.force = Optional[Force](
                Force(
                    self.service.copy(),
                    self.version.value().as_str(),
                    self.digest.copy(),
                    self.halt_generation,
                    index^,
                    self.target.copy(),
                )
            )
        elif self.kind == Self.UNINSTALL:
            out._oneof0_case = 5
            out.uninstall = Optional[Uninstall](Uninstall(self.service.copy()))
        elif self.kind == Self.ABORT:
            out._oneof0_case = 6
            out.abort_ = Optional[Abort](Abort(self.service.copy()))
        elif self.kind == Self.CLEAR_RECORD:
            out._oneof0_case = 8
            out.clear_record = Optional[ClearRecord](ClearRecord(self.service.copy()))
        else:
            out._oneof0_case = 9
            out.maintain = self.maintain.copy()
        return out^


def forced(queued: Queued, var service: String, order_try: UInt64) -> Order:
    """The order of a force the coordinator queued for itself, of `service`, at the try `order_try`
    (`Queued::into_order`)."""
    var index = Optional[String]()
    if queued.ordered.index_digest:
        index = Optional[String](queued.ordered.index_digest.value().as_str())
    return Order.force(
        service^,
        queued.version.copy(),
        queued.ordered.digest.as_str(),
        index^,
        queued.halt_generation,
        queued.order_id.copy(),
        order_try,
        target_of(queued.ordered.entry),
    )


def hooked(order: Order, fleet: Fleet, id: HostId) -> Order:
    """The order, or the `force_rollback` of the same terms when it is an `update` of a version below the one the host runs
    to a daemon that announced `force-rollback-v1` (`hooked`)."""
    if order.kind == Order.UPDATE and rolls_back(fleet, order.service, id, order.version.value().as_str()):
        var out = order.copy()
        out.kind = Order.FORCE_ROLLBACK
        return out^
    return order.copy()


def standing(fleet: Fleet, state: OpsState, services: Services, service: String) -> Optional[ForceRecord]:
    """The force that stands for `service`: in host-group mode the group's of the package, with none in a mode that has
    groups but whose service is no group's; otherwise the service's own."""
    var group = Optional[GroupName]()
    var def_ = services.get(service)
    if def_:
        group = group_of(def_.value())
    if group:
        return state.marks_in(group, service).force.copy()
    if fleet.in_group_mode():
        return Optional[ForceRecord]()
    return state.marks_in(Optional[GroupName](), service).force.copy()


def force_for(fleet: Fleet, service: String, force: ForceRecord, id: HostId) -> Optional[Order]:
    """The order of the standing `force` for the host `id`, when it is to be sent one now: the host is one the force orders,
    is not settled at the version, is not running the force and has not reported a verdict of its order id, is not held (or
    the force included held pairs), and is picked an entry."""
    var host = fleet.get_in(service, id)
    if not host:
        return Optional[Order]()
    var order_id = force.order_id()
    var reported = False
    if host.value().beat.last_update and host.value().beat.last_update.value().order_id:
        reported = host.value().beat.last_update.value().order_id.value().as_str() == order_id
    var updating = False
    if host.value().beat.updating:
        updating = host.value().beat.updating.value() == force.version
    var done = settled_at(host.value().beat, force.version) or updating or reported
    var ordered = False
    for i in range(len(force.hosts)):
        if force.hosts[i] == id.as_str():
            ordered = True
    var held = (not force.include_held) and fleet.is_held(service, id)
    var picked = order_of(fleet, service, force.version, id)
    if not picked:
        return Optional[Order]()
    if not ordered or done or held:
        return Optional[Order]()
    var index = Optional[String]()
    if picked.value().index_digest:
        index = Optional[String](picked.value().index_digest.value().as_str())
    return Optional[Order](
        Order.force(
            service,
            force.version.copy(),
            picked.value().digest.as_str(),
            index^,
            force.halt_generation,
            order_id^,
            fleet.next_try(service, id),
            target_of(picked.value().entry),
        )
    )


def force_orders(fleet: Fleet, state: OpsState, services: Services, service: String, id: HostId) -> Bool:
    """Whether a standing force of an operator orders the host `id` of `service` now."""
    var force = standing(fleet, state, services, service)
    if not force:
        return False
    return Bool(force_for(fleet, service, force.value(), id))


def next(
    mut state: FleetState, ops: OpsState, id: HostId, services: Services, names: List[String]
) -> Optional[Order]:
    """The typed order the host `id` is sent next, if any: an abort an operator queued, a clear-record, then (to a daemon
    that announced `forced-v1`) a force the coordinator queued for itself, and then the standing force of an operator of
    the first service of `names` that orders the host; each of the queued ones is taken, so sent once."""
    if state.fleet.announced(id, String(ABORT_FEATURE)):
        var taken = state.take_abort(id)
        if taken:
            return Optional[Order](Order.abort(taken.value().service.copy(), taken.value().order_id.copy()))
    if state.fleet.announced(id, String(CLEAR_RECORD_FEATURE)):
        var cleared = state.clear_records.take(id)
        if cleared:
            return Optional[Order](Order.clear_record(cleared.value().service.copy(), cleared.value().order_id.copy()))
    if not state.fleet.announced(id, String(FORCED_FEATURE)):
        return Optional[Order]()
    var queued = state.autos.take(id)
    if queued:
        var order_try = state.fleet.next_try(queued.value().service, id)
        return Optional[Order](forced(queued.value().force, queued.value().service.copy(), order_try))
    for i in range(len(names)):
        var force = standing(state.fleet, ops, services, names[i])
        if not force:
            continue
        var order = force_for(state.fleet, names[i], force.value(), id)
        if order:
            return order^
    return Optional[Order]()
