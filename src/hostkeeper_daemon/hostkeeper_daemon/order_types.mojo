# =============================================================================
# order_types.mojo -- the types of the verbs an order decodes to, and the texts
# of the rules a field of an order breaks.
# =============================================================================
#
# The port of the types of crates/hostkeeper-daemon/src/verb.rs (lines 20-181):
# `PackageDigest`, `HookedVerb`, `Hooked`, `Unhooked`, `Forced`, `Maintained`,
# `TurnAction`, `BadOrder` and the rule constants. A leaf module: the decoding
# of an `Order` into a `Verb` is `verb`, the checks that name these types are
# `checks`, and `SELF_SERVICE` has its one definition here.
#
# Deviations from the Rust:
#   * `NonZeroU64` is `UInt64`: the decode refuses 0 before it builds one.
#   * `Maintained.maintain` is the raw `Maintain` of the order, checked by
#     `verb.decode` as `MaintainParams::new` checks it (H22 swaps it for
#     `MaintainParams`).
#   * `BadOrder.rule` is a `String` (a Mojo `comptime` text copied into it),
#     not a `&'static str`.
#   * `HookedVerb` and `TurnAction` print Rust's `Debug` text, as every enum of
#     this package does.
#   * `MAX_RUN_ID` is declared here (64, `hostkeeper_proto::maintenance`).
# =============================================================================

from hostkeeper_config.names import SERVICE_NAME_RULE, VERSION_RULE as _VERSION_RULE, ServiceName, Version
from hostkeeper_proto.agent_maintenance import Maintain
from hostkeeper_proto.release import Target

comptime SELF_SERVICE = "hostkeeper"
"""The service that is the daemon itself (verbs/force/mod.rs `SELF_SERVICE`): the one definition."""
comptime NO_VERB = "is not set, or is a verb this daemon does not know"
"""What a verb that is not set breaks."""
comptime NO_TRY = "is 0 or missing: a try counts from 1"
"""What a try of 0 breaks."""
comptime SERVICE_RULE = SERVICE_NAME_RULE
"""What a service name that breaks its rule breaks: the config crate's words."""
comptime VERSION_RULE = _VERSION_RULE
"""What a version that breaks its rule breaks: the config crate's words."""
comptime DIGEST_RULE = "is not a SHA-256 of 64 lower-case hex digits"
"""What a malformed package digest breaks."""
comptime ORDER_ID_RULE = "is not 1 to 64 bytes"
"""What the order id of a `maintain` breaks."""
comptime ACTION_RULE = "is not RUN, RETRY or PUT_BACK"
"""What a `maintain` whose action is none of `RUN`, `RETRY` and `PUT_BACK` breaks."""
comptime RUN_ID_RULE = "is not 1 to 64 bytes"
"""What the run id of a `maintain` breaks."""
comptime KINDS_RULE = "are not 1 to 4 known kinds, each given once"
"""What the kinds of a `maintain` break."""
comptime MAX_RUN_ID: Int = 64
"""The most bytes of a run id or of the order id of a `maintain` (`hostkeeper_proto::maintenance::MAX_RUN_ID`)."""


struct PackageDigest(Copyable, Equatable, Movable, Writable):
    """A package digest as an order carries it: the SHA-256 of the package as 64 lower-case hex digits."""

    var _text: String

    def __init__(out self, *, _checked: String):
        """For `new` alone, with a text that keeps the grammar."""
        self._text = _checked.copy()

    @staticmethod
    def new(text: String) -> Optional[PackageDigest]:
        """`text`, when it is 64 lower-case hex digits."""
        var bytes = text.as_bytes()
        if len(bytes) != 64:
            return None
        for i in range(64):
            var b = Int(bytes[i])
            var is_digit = b >= ord("0") and b <= ord("9")
            var is_hex = b >= ord("a") and b <= ord("f")
            if not (is_digit or is_hex):
                return None
        return Optional[PackageDigest](PackageDigest(_checked=text))

    def as_str(self) -> String:
        """The digest as text."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


@fieldwise_init
struct HookedVerb(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The verbs that switch a service to a package under the service's lock: those that run its hook to a verdict through the step
    runner, and `force`, which runs no step of an update (only the target's `boot` step)."""

    var kind: Int
    """Which verb: `UPDATE`, `FORCE_ROLLBACK`, `FORCE` or `INSTALL`."""

    comptime UPDATE = HookedVerb(0)
    """Refused below the running version."""
    comptime FORCE_ROLLBACK = HookedVerb(1)
    """A hooked update to any version, lower ones included (automatic rollback sends it)."""
    comptime FORCE = HookedVerb(2)
    """The hookless switch of design section 5.6, to any version, lower ones included."""
    comptime INSTALL = HookedVerb(3)
    """The update path with no previous release, for a service with none installed."""

    def name(self) -> String:
        """The verb's name in the order."""
        if self.kind == 0:
            return "update"
        if self.kind == 1:
            return "force_rollback"
        if self.kind == 2:
            return "force"
        return "install"

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Update`, `ForceRollback`, `Force` or `Install`."""
        if self.kind == 0:
            writer.write("Update")
        elif self.kind == 1:
            writer.write("ForceRollback")
        elif self.kind == 2:
            writer.write("Force")
        else:
            writer.write("Install")


struct Hooked(Copyable, Movable):
    """The arguments of an order that names a package: `update`, `force_rollback`, `install`. (Not `Equatable`: the entry holds a
    float of its manifest.)"""

    var service: ServiceName
    """The service."""
    var version: Version
    """The version."""
    var digest: PackageDigest
    """The package's digest."""
    var order_try: UInt64
    """The coordinator's try of the order, from 1."""
    var order_id: Optional[String]
    """The coordinator's id of the order; `None` when it carries none. A force keeps it in its record and reports it with its
    verdict; the update of the daemon itself keeps it in its wait for the restart, for the next binary to report its verdict."""
    var entry: Optional[Target]
    """The entry the coordinator picked, as the order's wire `target` carries it, undecoded: its checks are the executor's
    (`entry.check`), not the grammar of decoding. `None` for an order without one, which the executor refuses (`order_invalid`).
    The order's `index_digest` is not read."""

    def __init__(
        out self,
        var service: ServiceName,
        var version: Version,
        var digest: PackageDigest,
        order_try: UInt64,
        var order_id: Optional[String],
        var entry: Optional[Target],
    ):
        self.service = service^
        self.version = version^
        self.digest = digest^
        self.order_try = order_try
        self.order_id = order_id^
        self.entry = entry^


struct Unhooked(Copyable, Movable):
    """The arguments of an `uninstall`."""

    var service: ServiceName
    """The service."""
    var order_try: UInt64
    """The coordinator's try of the order, from 1: reported with the uninstall's verdict."""

    def __init__(out self, var service: ServiceName, order_try: UInt64):
        self.service = service^
        self.order_try = order_try


struct Forced(Copyable, Movable):
    """The arguments of a `force`."""

    var package: Hooked
    """The package to switch to."""
    var halt_generation: UInt64
    """Greater than the generation the service is held under: a force lifts a standing halt."""

    def __init__(out self, var package: Hooked, halt_generation: UInt64):
        self.package = package^
        self.halt_generation = halt_generation


@fieldwise_init
struct TurnAction(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a `maintain` does with the host's turn (`Maintain.action`, section 4.2)."""

    var kind: Int
    """Which: `RUN`, `RETRY` or `PUT_BACK`."""

    comptime RUN = TurnAction(0)
    """`RUN`: start the turn (stage, drain, apply, check, put back)."""
    comptime RETRY = TurnAction(1)
    """`RETRY`: launch the halted turn's failed step again, and go on from there."""
    comptime PUT_BACK = TurnAction(2)
    """`PUT_BACK`: resume the halted turn's drained services and end the turn, the update left as far as it got."""

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Run`, `Retry` or `PutBack`."""
        if self.kind == 0:
            writer.write("Run")
        elif self.kind == 1:
            writer.write("Retry")
        else:
            writer.write("PutBack")


struct Maintained(Copyable, Movable):
    """The arguments of a `maintain` (docs/design/maintenance-updates.md, sections 4.2 and 5.1): the order's id and try, what it does
    with the host's turn, and its terms, checked as the maintenance hook reads them."""

    var order_id: String
    """The coordinator's id of the order: 1 to `MAX_RUN_ID` bytes."""
    var order_try: UInt64
    """The coordinator's try of the order, from 1."""
    var action: TurnAction
    """What the order does with the host's turn."""
    var maintain: Maintain
    """The run: its id and kinds checked (what `MaintainParams::new` checks), whatever the action."""

    def __init__(out self, var order_id: String, order_try: UInt64, action: TurnAction, var maintain: Maintain):
        self.order_id = order_id^
        self.order_try = order_try
        self.action = action
        self.maintain = maintain^


struct BadOrder(Copyable, Equatable, Movable, Writable):
    """Why an order could not be decoded: the field, dotted (`update.version`), and its rule."""

    var field: String
    """The field, dotted."""
    var rule: String
    """The rule it breaks: one of the `*_RULE` and `NO_*` texts."""

    def __init__(out self, field: String, rule: String):
        self.field = field.copy()
        self.rule = rule.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.field == other.field and self.rule == other.rule

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """`the order's {field} {rule}`: the text the refusal carries."""
        writer.write("the order's ", self.field, " ", self.rule)
