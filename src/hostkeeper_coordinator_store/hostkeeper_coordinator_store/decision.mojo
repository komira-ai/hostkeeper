# =============================================================================
# decision.mojo -- a heartbeat's deciding transaction: what it read under the rollout gate, and what it writes back.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/decision.rs (docs/design/coordinator-multi-instance.md, sections
# 5.2 and 5.3): the rows of the fleet (`HostRow`, `BakeRow`, `OrderRow`, `TryRow`, `Rows`), what a decision writes of
# the orders at its end (`Writes`), the stage it enters (`StageClaim`), how it opened (`Opened`) and the decision under
# way (`Decision`). The transaction it holds (`postgres::decide::Open`) is the Postgres store's: `Decision` and `Opened` are
# generic over a type that implements `OpenDecision`, as `Edit` is over `OpenEdit` (edit.mojo); a backend with no
# transaction (the fake) answers `Opened.alone()`, and `NoTxn` is the type there. The `Box<Decision>` of the Rust is the
# decision itself held in a list of one.
# =============================================================================

from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.edit import OpsFresh, Fresh, Part
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld


@fieldwise_init
struct HostRow(Copyable, Equatable, Movable, Writable):
    """A row of `fleet_hosts`: a host's last beat, as the coordinator that heard it kept it."""

    var host_id: String
    var role: String
    var beat: List[UInt8]
    """The heartbeat as that coordinator read it (`HostBeat.beat`)."""
    var seen_unix: Int64
    """When it came, by the database's clock."""
    var sent_unix: Int64
    """The host's own clock in it."""
    var instance: String
    """The instance that heard it."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.role == other.role
            and self.beat == other.beat
            and self.seen_unix == other.seen_unix
            and self.sent_unix == other.sent_unix
            and self.instance == other.instance
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("HostRow { host_id: ", self.host_id, ", role: ", self.role, ", instance: ", self.instance, " }")


@fieldwise_init
struct BakeRow(Copyable, Equatable, Movable, Writable):
    """A row of `fleet_bakes`: a host's healthy beats in a row at one version of a service."""

    var host_id: String
    var service: String
    var target: String
    var beats: Int64
    var at_unix: Int64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.service == other.service
            and self.target == other.target
            and self.beats == other.beats
            and self.at_unix == other.at_unix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("BakeRow { ", self.host_id, ", ", self.service, ", ", self.target, ", ", self.beats, " }")


@fieldwise_init
struct OrderRow(Copyable, Equatable, Movable, Writable):
    """A row of `fleet_orders`: an order a host has not yet reported done, which holds its slot. A host holds one at most."""

    var host_id: String
    var service: String
    var target: String
    """The version ordered; for an uninstall, the version the host ran when it was ordered."""
    var uninstall_id: Optional[String]
    """The order id of an uninstall."""
    var at_unix: Int64
    """When it was given, by the database's clock."""
    var order_try: Int64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.service == other.service
            and self.target == other.target
            and self.uninstall_id == other.uninstall_id
            and self.at_unix == other.at_unix
            and self.order_try == other.order_try
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("OrderRow { ", self.host_id, ", ", self.service, ", ", self.target, ", try ", self.order_try, " }")


@fieldwise_init
struct TryRow(Copyable, Equatable, Movable, Writable):
    """A row of `fleet_tries`: the highest try of an order of a host and service that no coordinator counts as outstanding
    any more, which the next order numbers past."""

    var host_id: String
    var service: String
    var order_try: Int64

    def __eq__(self, other: Self) -> Bool:
        return self.host_id == other.host_id and self.service == other.service and self.order_try == other.order_try

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("TryRow { ", self.host_id, ", ", self.service, ", ", self.order_try, " }")


struct Rows(Copyable, Equatable, Movable):
    """The fleet's rows, read under the gate."""

    var now_unix: Int64
    """The database's clock when they were read, in unix seconds."""
    var quiet_until: Int64
    """Until when the fleet is quiet after a gap in the beats (`cluster_quiet`)."""
    var hosts: List[HostRow]
    """The rows of hosts another coordinator heard last; those this one heard last it noted itself."""
    var bakes: List[BakeRow]
    var orders: List[OrderRow]
    var tries: List[TryRow]

    def __init__(out self):
        """No rows (`Rows::default()`)."""
        self.now_unix = 0
        self.quiet_until = 0
        self.hosts = List[HostRow]()
        self.bakes = List[BakeRow]()
        self.orders = List[OrderRow]()
        self.tries = List[TryRow]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.now_unix == other.now_unix
            and self.quiet_until == other.quiet_until
            and self.hosts == other.hosts
            and self.bakes == other.bakes
            and self.orders == other.orders
            and self.tries == other.tries
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Replaced(Copyable, Equatable, Movable):
    """A host's order replaced by another: the row as read, then the new one."""

    var read: OrderRow
    var now: OrderRow

    def __eq__(self, other: Self) -> Bool:
        return self.read == other.read and self.now == other.now

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Writes(Copyable, Equatable, Movable):
    """What a decision writes of the fleet's orders at its end: the difference between the orders it read and those it
    holds now."""

    var ended: List[OrderRow]
    """Orders that ended or aged out, as they were read: each deleted if it is still so."""
    var replaced: List[Replaced]
    """A host's order replaced by another (a new try, a new target): the row as read, then the new one; written only if the
    row is still as read."""
    var given: List[OrderRow]
    """Orders of hosts that held none: each inserted only if the host still holds none."""
    var tries: List[TryRow]
    """Tries no longer outstanding, each kept as the highest of its host and service."""

    def __init__(out self):
        """Nothing written (`Writes::default()`)."""
        self.ended = List[OrderRow]()
        self.replaced = List[Replaced]()
        self.given = List[OrderRow]()
        self.tries = List[TryRow]()

    def is_empty(self) -> Bool:
        """Whether it writes nothing."""
        return len(self.ended) == 0 and len(self.replaced) == 0 and len(self.given) == 0 and len(self.tries) == 0

    def __eq__(self, other: Self) -> Bool:
        return (
            self.ended == other.ended
            and self.replaced == other.replaced
            and self.given == other.given
            and self.tries == other.tries
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct StageClaim(Copyable, Equatable, Movable):
    """A stage a decision enters: the compare-and-set of section 5.3 on the plan's row."""

    var group: Optional[String]
    """The host group whose plan it is; none for a service of the rollout file."""
    var service: String
    var version: String
    var from_stage: Optional[UInt64]
    """The stage the decision read the plan at, for this version; none when it read no plan at this version (the plan's
    first entry)."""
    var to: UInt64
    """The stage it enters."""

    def __init__(
        out self,
        var group: Optional[String],
        var service: String,
        var version: String,
        from_stage: Optional[UInt64],
        to: UInt64,
    ):
        self.group = group^
        self.service = service^
        self.version = version^
        self.from_stage = from_stage
        self.to = to

    def __eq__(self, other: Self) -> Bool:
        return (
            self.group == other.group
            and self.service == other.service
            and self.version == other.version
            and self.from_stage == other.from_stage
            and self.to == other.to
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait OpenDecision(Movable, Deinitable):
    """The transaction a decision holds, which the Postgres store implements (`postgres::decide::Open`)."""

    def taken(mut self, part: Part):
        """Notes that the store took `part` into memory, as read afresh in this transaction."""
        ...

    def finish(var self, writes: Writes) raises BackendError:
        """Writes `writes` and commits the decision, with every change the stores made in it."""
        ...


struct NoDecision(OpenDecision):
    """The transaction of a backend that has none: it is the type `Opened` is generic over there."""

    def __init__(out self):
        pass

    def taken(mut self, part: Part):
        pass

    def finish(var self, writes: Writes) raises BackendError:
        pass


struct Decision[O: OpenDecision](Movable):
    """A decision under way: its transaction, what it read afresh, and the fleet's rows."""

    var _fresh: Fresh
    var _rows: Rows
    var _open: Optional[Self.O]
    """The transaction, held until `finish` moves it out."""

    def __init__(out self, var open: Self.O, var fresh: Fresh, var rows: Rows):
        self._fresh = fresh^
        self._rows = rows^
        self._open = Optional[Self.O](open^)

    def rows(self) -> Rows:
        """The fleet's rows it read."""
        return self._rows.copy()

    def take_desired(mut self) -> Optional[DesiredHeld]:
        """The desired state read afresh, for the store's memory."""
        if not self._fresh.desired:
            return Optional[DesiredHeld]()
        var taken = self._fresh.desired.take()
        self._open.value().taken(Part.DESIRED)
        return Optional[DesiredHeld](taken^)

    def take_ops(mut self) -> Optional[OpsFresh]:
        """The operations state and facts generations read afresh, for the store's memory."""
        if not self._fresh.ops:
            return Optional[OpsFresh]()
        var taken = self._fresh.ops.take()
        self._open.value().taken(Part.OPS)
        return Optional[OpsFresh](taken^)

    def take_verdicts(mut self) -> Optional[VerdictsHeld]:
        """The verdicts read afresh, for the store's memory."""
        if not self._fresh.verdicts:
            return Optional[VerdictsHeld]()
        var taken = self._fresh.verdicts.take()
        self._open.value().taken(Part.VERDICTS)
        return Optional[VerdictsHeld](taken^)

    def finish(var self, writes: Writes) raises BackendError:
        """Writes `writes` and commits the decision, with every change the stores made in it. Raises when a change or an
        order was refused (a host that holds an order already, a row no longer as read), or the commit did not land, or its
        outcome is not known: nothing of the decision is to be answered."""
        var open = self._open.take()
        open^.finish(writes)


struct Opened[O: OpenDecision](Movable):
    """How a heartbeat's decision opened."""

    comptime ALONE: UInt8 = 0
    """The backend is one process's own: decide over memory, as always."""
    comptime BUSY: UInt8 = 1
    """The gate is held, or asked for by an operator's edit: nothing new is decided at this beat."""
    comptime DECIDING: UInt8 = 2
    """The decision's transaction, holding its locks."""

    var kind: UInt8
    var _decision: Optional[Decision[Self.O]]
    """The decision, when `kind` is `DECIDING`, until it is taken."""

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self._decision = Optional[Decision[Self.O]]()

    @staticmethod
    def alone() -> Self:
        return Self(Self.ALONE)

    @staticmethod
    def busy() -> Self:
        return Self(Self.BUSY)

    @staticmethod
    def deciding(var decision: Decision[Self.O]) -> Self:
        var opened = Self(Self.DECIDING)
        opened._decision = Optional[Decision[Self.O]](decision^)
        return opened^

    def take_decision(mut self) -> Optional[Decision[Self.O]]:
        """The decision, once, when it opened as `DECIDING`: none otherwise, and after the first call."""
        if not self._decision:
            return Optional[Decision[Self.O]]()
        return Optional[Decision[Self.O]](self._decision.take())
