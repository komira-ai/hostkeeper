# =============================================================================
# verb.mojo -- the verbs compiled into the daemon, each with typed arguments,
# decoded from the coordinator's `Order` by one function.
# =============================================================================
#
# The port of the `Verb` enum and of `TryFrom<&Order> for Verb` of
# crates/hostkeeper-daemon/src/verb.rs (lines 109-125 and 183-297); the types
# it holds are `order_types`.
#
# Decoding is where an order's fields are checked against their grammars: an
# order with no verb (or a verb this daemon does not know, which decodes as
# none), no try, or a field that breaks its grammar is refused naming the
# field, before any lock is taken and before anything is read or written. The
# order of the checks is the Rust's: verb, try, then per verb its service, its
# version, its digest.
#
# Deviations from the Rust:
#   * The enum with data is one struct with a `kind` and one optional field per
#     arm; a constructor per verb fills the one the kind uses. A constructor
#     takes its arguments by value.
#   * `Result<Verb, BadOrder>` is `raises BadOrder`; the oneof of the order is
#     read from its `_oneof0_case` (1 update, 2 install, 3 force_rollback,
#     4 force, 5 uninstall, 6 abort, 7 clear_halt, 8 clear_record, 9 maintain).
#   * `MaintainParams::new` (maintenance_hook, H22) is not ported: its two
#     checks (a run id of 1 to 64 bytes, 1 to 4 known kinds each given once)
#     are made here, and the `Maintain` is kept raw in `Maintained`.
#   * The checks of `checks.service_name` and `checks.version` are the
#     `ServiceName.parse` and `Version.parse` they call (`checks` is above this
#     module).
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_proto.agent import Order
from hostkeeper_proto.agent_maintenance import Maintain, MaintainAction, MaintenanceKind
from hostkeeper_proto.release import Target

from hostkeeper_daemon.order_types import (
    ACTION_RULE,
    DIGEST_RULE,
    KINDS_RULE,
    MAX_RUN_ID,
    NO_TRY,
    NO_VERB,
    ORDER_ID_RULE,
    RUN_ID_RULE,
    SERVICE_RULE,
    VERSION_RULE,
    BadOrder,
    Forced,
    Hooked,
    Maintained,
    PackageDigest,
    TurnAction,
    Unhooked,
)

comptime _MAX_APPLIED: Int = 4
"""The most kinds a `maintain` names (`MAX_APPLIED` of the maintenance hook)."""
comptime _LAST_KIND: Int = 6
"""The number of the last kind `MaintenanceKind` knows (`REPAIR`)."""


struct Verb(Copyable, Movable):
    """One verb with its typed arguments. The executor matches it exhaustively; a verb a later change builds fills its arm."""

    comptime UPDATE: Int = 0
    """`update`: refused below the running version."""
    comptime FORCE_ROLLBACK: Int = 1
    """`force_rollback`: a hooked update to any version."""
    comptime INSTALL: Int = 2
    """`install`: a first install."""
    comptime UNINSTALL: Int = 3
    """`uninstall`."""
    comptime FORCE: Int = 4
    """`force`: the hookless switch."""
    comptime ABORT: Int = 5
    """`abort`."""
    comptime CLEAR_HALT: Int = 6
    """`clear_halt`."""
    comptime CLEAR_RECORD: Int = 7
    """`clear_record`."""
    comptime MAINTAIN: Int = 8
    """`maintain`: a host's turn of a maintenance run."""

    var kind: Int
    """Which verb: `UPDATE`, ..., `MAINTAIN`."""
    var hooked: Optional[Hooked]
    """The arguments of `UPDATE`, `FORCE_ROLLBACK` and `INSTALL`."""
    var unhooked: Optional[Unhooked]
    """The arguments of `UNINSTALL`."""
    var forced: Optional[Forced]
    """The arguments of `FORCE`."""
    var service: Optional[ServiceName]
    """The service of `ABORT`, `CLEAR_HALT` and `CLEAR_RECORD`."""
    var halt_generation: UInt64
    """The generation of `CLEAR_HALT`."""
    var maintained: Optional[Maintained]
    """The arguments of `MAINTAIN`."""

    def __init__(out self, kind: Int):
        """A verb of `kind` with no arguments yet; the constructors below fill them."""
        self.kind = kind
        self.hooked = Optional[Hooked]()
        self.unhooked = Optional[Unhooked]()
        self.forced = Optional[Forced]()
        self.service = Optional[ServiceName]()
        self.halt_generation = 0
        self.maintained = Optional[Maintained]()

    @staticmethod
    def update(var order: Hooked) -> Self:
        """`Verb::Update(order)`."""
        var verb = Self(Self.UPDATE)
        verb.hooked = Optional[Hooked](order^)
        return verb^

    @staticmethod
    def force_rollback(var order: Hooked) -> Self:
        """`Verb::ForceRollback(order)`."""
        var verb = Self(Self.FORCE_ROLLBACK)
        verb.hooked = Optional[Hooked](order^)
        return verb^

    @staticmethod
    def install(var order: Hooked) -> Self:
        """`Verb::Install(order)`."""
        var verb = Self(Self.INSTALL)
        verb.hooked = Optional[Hooked](order^)
        return verb^

    @staticmethod
    def uninstall(var order: Unhooked) -> Self:
        """`Verb::Uninstall(order)`."""
        var verb = Self(Self.UNINSTALL)
        verb.unhooked = Optional[Unhooked](order^)
        return verb^

    @staticmethod
    def force(var order: Forced) -> Self:
        """`Verb::Force(order)`."""
        var verb = Self(Self.FORCE)
        verb.forced = Optional[Forced](order^)
        return verb^

    @staticmethod
    def abort(var service: ServiceName) -> Self:
        """`Verb::Abort(service)`."""
        var verb = Self(Self.ABORT)
        verb.service = Optional[ServiceName](service^)
        return verb^

    @staticmethod
    def clear_halt(var service: ServiceName, halt_generation: UInt64) -> Self:
        """`Verb::ClearHalt { service, halt_generation }`."""
        var verb = Self(Self.CLEAR_HALT)
        verb.service = Optional[ServiceName](service^)
        verb.halt_generation = halt_generation
        return verb^

    @staticmethod
    def clear_record(var service: ServiceName) -> Self:
        """`Verb::ClearRecord(service)`."""
        var verb = Self(Self.CLEAR_RECORD)
        verb.service = Optional[ServiceName](service^)
        return verb^

    @staticmethod
    def maintain(var order: Maintained) -> Self:
        """`Verb::Maintain(order)`."""
        var verb = Self(Self.MAINTAIN)
        verb.maintained = Optional[Maintained](order^)
        return verb^

    def hooked_service(self) -> Optional[ServiceName]:
        """The service the executor takes the lock of (`execute`'s `hooked`): that of `UPDATE`, `FORCE_ROLLBACK`, `INSTALL` and
        `UNINSTALL`; `None` for every other verb (a `force` takes its own locks)."""
        if self.kind == Self.UPDATE or self.kind == Self.FORCE_ROLLBACK or self.kind == Self.INSTALL:
            return Optional[ServiceName](self.hooked.value().service.copy())
        if self.kind == Self.UNINSTALL:
            return Optional[ServiceName](self.unhooked.value().service.copy())
        return None

    @staticmethod
    def decode(order: Order) raises BadOrder -> Verb:
        """The verb `order` carries, its fields checked against their grammars (`TryFrom<&Order>`); the `BadOrder` names the first
        field that fails, dotted (`update.version`)."""
        var which = order._oneof0_case
        if which < 1 or which > 9:
            raise BadOrder("verb", NO_VERB)
        if order.try_ == 0:
            raise BadOrder("try", NO_TRY)
        var order_try = order.try_
        var order_id = order.order_id.copy()
        if which == 1:
            ref a = order.update.value()
            return Self.update(
                _hooked("update", a.service, a.version, a.package_digest, order_try, order_id, a.target)
            )
        if which == 2:
            ref a = order.install.value()
            return Self.install(
                _hooked("install", a.service, a.version, a.package_digest, order_try, order_id, a.target)
            )
        if which == 3:
            ref a = order.force_rollback.value()
            return Self.force_rollback(
                _hooked("force_rollback", a.service, a.version, a.package_digest, order_try, order_id, a.target)
            )
        if which == 4:
            ref a = order.force.value()
            var package = _hooked("force", a.service, a.version, a.package_digest, order_try, order_id, a.target)
            return Self.force(Forced(package^, a.halt_generation))
        if which == 5:
            return Self.uninstall(Unhooked(_service("uninstall", order.uninstall.value().service), order_try))
        if which == 6:
            return Self.abort(_service("abort", order.abort_.value().service))
        if which == 7:
            ref a = order.clear_halt.value()
            return Self.clear_halt(_service("clear_halt", a.service), a.halt_generation)
        if which == 8:
            return Self.clear_record(_service("clear_record", order.clear_record.value().service))
        return Self.maintain(_maintained(order.maintain.value(), order_try, order_id))


def _bad(verb: String, field: String, rule: String) -> BadOrder:
    """The `BadOrder` of the field `field` of the verb `verb`."""
    return BadOrder(verb + "." + field, rule)


def _service(verb: String, text: String) raises BadOrder -> ServiceName:
    """The service `text`, or the `BadOrder` of `<verb>.service`."""
    try:
        return ServiceName.parse(text)
    except:
        raise _bad(verb, "service", SERVICE_RULE)


def _hooked(
    verb: String,
    service_text: String,
    version_text: String,
    digest_text: String,
    order_try: UInt64,
    order_id: String,
    entry: Optional[Target],
) raises BadOrder -> Hooked:
    """The arguments of a verb that names a package, the service, the version and the digest checked in that order."""
    var service = _service(verb, service_text)
    var version: Version
    try:
        version = Version.parse(version_text)
    except:
        raise _bad(verb, "version", VERSION_RULE)
    var digest = PackageDigest.new(digest_text)
    if not digest:
        raise _bad(verb, "package_digest", DIGEST_RULE)
    var id = Optional[String]()
    if order_id.byte_length() > 0:
        id = Optional[String](order_id.copy())
    return Hooked(service^, version^, digest.take(), order_try, id^, entry.copy())


def _maintained(maintain: Maintain, order_try: UInt64, order_id: String) raises BadOrder -> Maintained:
    """The arguments of `maintain`, from the order `order_id` try `order_try`: the order id, the action, then the run id and the
    kinds as `MaintainParams::new` checks them."""
    var id_length = order_id.byte_length()
    if id_length < 1 or id_length > MAX_RUN_ID:
        raise BadOrder("order_id", ORDER_ID_RULE)
    var action: TurnAction
    var wire = maintain.action.value
    if wire == MaintainAction.MAINTAIN_ACTION_RUN:
        action = TurnAction.RUN
    elif wire == MaintainAction.MAINTAIN_ACTION_RETRY:
        action = TurnAction.RETRY
    elif wire == MaintainAction.MAINTAIN_ACTION_PUT_BACK:
        action = TurnAction.PUT_BACK
    else:
        raise _bad("maintain", "action", ACTION_RULE)
    var run_length = maintain.run_id.byte_length()
    if run_length < 1 or run_length > MAX_RUN_ID:
        raise _bad("maintain", "run_id", RUN_ID_RULE)
    var count = len(maintain.kinds)
    if count < 1 or count > _MAX_APPLIED:
        raise _bad("maintain", "kinds", KINDS_RULE)
    var seen = List[Int]()
    for i in range(count):
        var value = maintain.kinds[i].value
        if value < MaintenanceKind.MAINTENANCE_KIND_MACOS or value > _LAST_KIND:
            raise _bad("maintain", "kinds", KINDS_RULE)
        for j in range(len(seen)):
            if seen[j] == value:
                raise _bad("maintain", "kinds", KINDS_RULE)
        seen.append(value)
    return Maintained(order_id.copy(), order_try, action, maintain.copy())
