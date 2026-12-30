# =============================================================================
# testing_orders.mojo -- the orders and constants the tests of the daemon are written with.
# =============================================================================
#
# The port of the order builders and constants of crates/hostkeeper-daemon/tests/support/mod.rs (`CONFIG`, `OWN`, `digest`, `d`,
# `update`, `install`, `uninstall`, `BASE`, `force_rollback`, `force`) and of the builders the test files of orders.rs, abort.rs,
# clear_halt.rs and pin.rs keep for themselves (`with_verb`, `abort_order`, `abort_order_id`, `clear_order`, `with_id`). Every
# builder takes the package digest it names: no `target` is set unless `with_entry` sets it.
#
# Deviations from the Rust:
#   * `OWN` is the text `0.1.0` (a `comptime` cannot hold a `HostkeeperVersion`); `own_version()` is the value.
#   * The builders are named `<verb>_order`: `update` is `update_order`, `install` is `install_order`, `uninstall` is
#     `uninstall_order`, `force_rollback` is `force_rollback_order`, `force` is `force_order`; `install_order_with` and
#     `force_order_with` are `install_order` at try 1 and `force_order` at halt generation 1.
#   * The Rust `with_verb(order::Verb::X(..))` closure takes the proto oneof; Mojo has no such value, so `with_verb` takes an
#     `Order` that carries only the verb and gives it the order id `o` and try 1, as the Rust closure does. `bare_order` is the
#     order with no verb. `clear_halt_order` names halt generation 1; `clear_halt_order_of` the generation a test gives.
#   * `with_entry` sets the `target` of the verb of an order that names a package (`update`, `install`, `force_rollback`,
#     `force`) and leaves any other order as it is.
#   * `maintain_order_of` (step H22) is the `order_of` of tests/support_maintain/mod.rs: the `maintain` order a test gives its
#     terms (`testing_maintain.order_of` calls it); `maintain_default_order` is the order with every field at its default.
# =============================================================================

from hostkeeper_config import HostkeeperVersion
from hostkeeper_proto.agent import Abort, ClearHalt, ClearRecord, Force, ForceRollback, Install, Order, Uninstall, Update
from hostkeeper_proto.agent_maintenance import LinuxScope, MacosPath, Maintain, MaintainAction, MaintenanceKind, XcodeEntry
from hostkeeper_proto.release import Target

comptime CONFIG = """coordinator = "https://coordinator.example"
ca_sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
release_channel = "https://releases.example"

[trusted_signers]
organisation = "komira-ai"
workflow = ".github/workflows/release.yml"
refs = ["refs/tags/*"]
hosted_runner = true
"""
"""A daemon config every rule accepts."""

comptime OWN = "0.1.0"
"""The version of the daemon under test, as text (`own_version()` is the value)."""

comptime BASE = "0.0.0"
"""The release a service that a test updates is installed at, when the test installed none: an update needs a release installed."""

comptime _UPDATE: Int = 1
comptime _INSTALL: Int = 2
comptime _FORCE_ROLLBACK: Int = 3
comptime _FORCE: Int = 4
comptime _UNINSTALL: Int = 5
comptime _ABORT: Int = 6
comptime _CLEAR_HALT: Int = 7
comptime _CLEAR_RECORD: Int = 8
comptime _MAINTAIN: Int = 9
"""The `_oneof0_case` of each verb of an `Order`."""


def own_version() -> HostkeeperVersion:
    """The version of the daemon under test (`OWN` as the type the start and `Daemon` take)."""
    return HostkeeperVersion(UInt64(0), UInt64(1), UInt64(0))


def digest(pair: String) -> String:
    """A package digest: `pair` 32 times."""
    var out = String()
    for _ in range(32):
        out += pair
    return out^


def d() -> String:
    """The digest most orders name."""
    return digest("ab")


def _blank(order_id: String, order_try: UInt64) -> Order:
    """An order of `order_id` and `order_try` with no verb."""
    return Order(
        order_id.copy(),
        order_try,
        0,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
        None,
    )


def with_order_id(var order: Order, order_id: String) -> Order:
    """`order` with its order id replaced (`with_id` of pin.rs)."""
    order.order_id = order_id.copy()
    return order^


def with_entry(var order: Order, entry: Target) -> Order:
    """`order` with the entry the coordinator picked as the `target` of its verb: the verbs that name a package carry one."""
    var which = order._oneof0_case
    if which == _UPDATE and order.update:
        order.update.value().target = Optional[Target](entry.copy())
    elif which == _INSTALL and order.install:
        order.install.value().target = Optional[Target](entry.copy())
    elif which == _FORCE_ROLLBACK and order.force_rollback:
        order.force_rollback.value().target = Optional[Target](entry.copy())
    elif which == _FORCE and order.force:
        order.force.value().target = Optional[Target](entry.copy())
    return order^


def update_order(service: String, version: String, package_digest: String, order_try: UInt64) -> Order:
    """An `update` order."""
    var order = _blank("order-" + service + "-" + version, order_try)
    order._oneof0_case = _UPDATE
    order.update = Optional[Update](Update(service.copy(), version.copy(), package_digest.copy(), String(), None))
    return order^


def install_order(service: String, version: String, package_digest: String, order_try: UInt64) -> Order:
    """An `install` order."""
    var order = _blank("install-" + service + "-" + version, order_try)
    order._oneof0_case = _INSTALL
    order.install = Optional[Install](Install(service.copy(), version.copy(), package_digest.copy(), String(), None))
    return order^


def install_order_with(service: String, version: String, package_digest: String) -> Order:
    """An `install` order, try 1."""
    return install_order(service, version, package_digest, 1)


def uninstall_order(service: String, order_try: UInt64) -> Order:
    """An `uninstall` order."""
    var order = _blank("uninstall-" + service, order_try)
    order._oneof0_case = _UNINSTALL
    order.uninstall = Optional[Uninstall](Uninstall(service.copy()))
    return order^


def force_rollback_order(service: String, version: String, package_digest: String, order_try: UInt64) -> Order:
    """A `force_rollback` order."""
    var order = _blank("rollback-" + service + "-" + version, order_try)
    order._oneof0_case = _FORCE_ROLLBACK
    order.force_rollback = Optional[ForceRollback](
        ForceRollback(service.copy(), version.copy(), package_digest.copy(), String(), None)
    )
    return order^


def force_order(
    service: String, version: String, package_digest: String, order_try: UInt64, halt_generation: UInt64
) -> Order:
    """A `force` order."""
    var order = _blank("force-" + service + "-" + version, order_try)
    order._oneof0_case = _FORCE
    order.force = Optional[Force](
        Force(service.copy(), version.copy(), package_digest.copy(), halt_generation, String(), None)
    )
    return order^


def force_order_with(service: String, version: String, package_digest: String, order_try: UInt64) -> Order:
    """A `force` order of halt generation 1."""
    return force_order(service, version, package_digest, order_try, 1)


def with_verb(var carrying: Order) -> Order:
    """The order `o` of try 1 that carries the verb `carrying` carries (the closure of orders.rs)."""
    carrying.order_id = String("o")
    carrying.try_ = 1
    return carrying^


def bare_order() -> Order:
    """The order `o` of try 1 with no verb."""
    return _blank("o", 1)


def abort_order_id(order_id: String, service: String, order_try: UInt64) -> Order:
    """A coordinator's `abort` of `service` with the order id `order_id`, try `order_try`."""
    var order = _blank(order_id, order_try)
    order._oneof0_case = _ABORT
    order.abort_ = Optional[Abort](Abort(service.copy()))
    return order^


def abort_order(service: String, order_try: UInt64) -> Order:
    """A coordinator's `abort` of `service`, try `order_try`, the order id `abort-<service>`."""
    return abort_order_id("abort-" + service, service, order_try)


def abort_verb_order(service: String) -> Order:
    """The order `o` of try 1 that aborts `service`."""
    return with_verb(abort_order(service, 1))


def clear_halt_order_of(service: String, generation: UInt64, order_try: UInt64) -> Order:
    """A coordinator's `clear_halt` of `service` for `generation`, order id `clear-<service>`."""
    var order = _blank("clear-" + service, order_try)
    order._oneof0_case = _CLEAR_HALT
    order.clear_halt = Optional[ClearHalt](ClearHalt(service.copy(), generation))
    return order^


def clear_halt_order(service: String, order_try: UInt64) -> Order:
    """The order `o` that clears the halt of `service` of generation 1, try `order_try`."""
    var order = clear_halt_order_of(service, 1, order_try)
    order.order_id = String("o")
    return order^


def clear_record_order(service: String) -> Order:
    """The order `o` of try 1 that clears the record of `service`."""
    var order = _blank("o", 1)
    order._oneof0_case = _CLEAR_RECORD
    order.clear_record = Optional[ClearRecord](ClearRecord(service.copy()))
    return order^


def maintain_default_order() -> Order:
    """The order `o` of try 1 whose `maintain` has every field at its default."""
    var order = _blank("o", 1)
    order._oneof0_case = _MAINTAIN
    order.maintain = Optional[Maintain](
        Maintain(
            String(),
            MaintainAction(0),
            List[MaintenanceKind](),
            LinuxScope(0),
            None,
            MacosPath(0),
            List[XcodeEntry](),
            List[String](),
            String(),
            UInt64(0),
            False,
        )
    )
    return order^


def maintain_order_of(order_id: String, order_try: UInt64, var maintain: Maintain) -> Order:
    """The `maintain` order `order_id` of try `order_try` carrying `maintain` (`order_of` of tests/support_maintain/mod.rs)."""
    var order = _blank(order_id, order_try)
    order._oneof0_case = _MAINTAIN
    order.maintain = Optional[Maintain](maintain^)
    return order^
