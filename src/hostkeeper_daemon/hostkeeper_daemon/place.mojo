# =============================================================================
# place.mojo -- the switch of a hooked order (design section 5.2, steps 5 and 6): the step runner calls it immediately before
# every run of `cutover` and of `rollback`, and after a `cleanup` that succeeded.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/place.rs. It acts for every hooked order: an `install`, which has no release to
# replace, and an `update`, a `force_rollback` and a `force` that has a hook, which have one. Every version it switches was
# staged by a repository installer: its version directory holds `target.json` (`target`), and the switch is the installer's
# (`repository_switch`).
#
#   * `Toward`'s `TARGET`, before `cutover`: the `activate` of the target (`Repository.activate`): the package installed, its `run`
#     units enabled and `current` switched to the target (`previous` becomes the release it replaces).
#   * `Toward.BACK`, before the `rollback` of an update: the release it replaced is activated again from its sealed directory
#     (`Repository.back`); for a first install, after the hook's `rollback` has succeeded or declined (or could not start), the
#     package is removed and `current` with it, when it names the target; the version directory stays, as a staged version a
#     retry uses.
#   * `Toward.CONFIRMED`, after `cleanup` and before the verdict is written: nothing, as nothing was placed.
#
# Each is idempotent, so a resumed step switches again, and so a switch that failed is tried again (`RetriedWith`): up to
# `SWITCH_ATTEMPTS` times, `SWITCH_RETRY_SECS` apart on the daemon's clock, each failure but the last logged as `switch_retried`
# with what failed. A service manager can refuse a call for a moment (launchd, asked to boot out or print a job it is spawning
# that instant), and the placed lock is taken without waiting; one such refusal must not end the update without its step. Every
# failure is tried again, one that cannot pass on a second try (an unreadable `target.json`) too: the tries cost seconds, and
# telling the two apart would need every error typed. The last failure is the switch's error, which the runner stops on.
#
# `current` and `previous` are written by `Placer.switch_current`, not by the package layout's own switch, which reads a seal and
# writes through the host's filesystem: this path goes through the `Fs` port the daemon's links do.
#
# Deviations from the Rust:
#   * `hooked_switch` and `retried` return structs that implement `SwitchPort` (`HookedSwitch[P]`, `RetriedWith[S, C]`) where
#     Rust returns an `Arc<dyn Fn>`; the generic `P` is the daemon's one ports bundle (it stays below `ctx`: it takes the ports
#     and the repository as arguments).
#   * `RetriedWith` is the retry over ANY switch and any clock (`retried_with`): the tests drive it over a scripted switch and a
#     fake clock; the daemon's `RetriedSwitch[P]` is `RetriedWith[HookedSwitch[P], P.Clock]` (HARNESS_REQUESTS).
#   * The Rust `log: Arc<dyn Fn(&str)>` is the daemon's `AlertSink`; the line is the same `warn_line`.
#   * `names` raises `String` (the Rust `Err(String)`).
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.roots import Roots
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_proto.release import Target
from hostkeeper_steps.clock import StepClock
from hostkeeper_steps.order import UpdateOrder
from hostkeeper_steps.switch import SwitchError, SwitchPort, Toward

from hostkeeper_daemon.alerts import WARN_SWITCH_RETRIED, AlertSink, warn_line
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.own_package_rules import deferred as own_deferred
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository import BackTo, Repository
from hostkeeper_daemon.target import TARGET_FILE, read

comptime SWITCH_ATTEMPTS: Int = 5
"""How many times a switch is tried before its error stops the update."""

comptime SWITCH_RETRY_SECS: UInt64 = 2
"""The wait between two tries of a switch, in seconds of the daemon's clock."""


struct HookedSwitch[P: DaemonPorts](SwitchPort, Copyable, Movable):
    """The switch of a hooked order on the host of `roots`, through `fs` and `units`: ONE try; the daemon runs it retried
    (`RetriedWith`). The target's version directory holds `target.json`, which `repository` switches by
    (`repository_switch`); one that holds none is no version this daemon can switch."""

    var roots: Roots
    var fs: Self.P.Files
    var units: Self.P.Units
    var repository: Repository[Self.P]

    def __init__(
        out self, var roots: Roots, var fs: Self.P.Files, var units: Self.P.Units, var repository: Repository[Self.P]
    ):
        self.roots = roots^
        self.fs = fs^
        self.units = units^
        self.repository = repository^

    def call(self, toward: Toward, order: UpdateOrder) raises SwitchError:
        var staged: Optional[Target]
        try:
            staged = read(order.staged.dir())
        except e:
            raise SwitchError.failed(String(e))
        if order.service == SELF_SERVICE:
            var placer = Placer[Self.P.Files, Self.P.Units](self.roots.copy(), self.fs.copy(), self.units.copy())
            var record: PlacedRecord
            try:
                record = placer.store().load()
            except e:
                raise SwitchError.failed(String(e))
            if own_deferred(Bool(staged), record):
                # Its new binary switches, once it has started (`own_package`).
                return
        if not staged:
            raise SwitchError.failed(
                order.staged.dir() + " holds no " + TARGET_FILE + ": it was not staged by an installer of this daemon"
            )
        repository_switch(self.repository, toward, order, staged.value())


struct RetriedWith[S: SwitchPort, C: StepClock](SwitchPort, Copyable, Movable):
    """`inner` tried up to `SWITCH_ATTEMPTS` times: a failed try but the last is logged through `alerts` (one line,
    `alert=switch_retried`, with what failed) and tried again after `SWITCH_RETRY_SECS` of `clock`; the last try's result is the
    switch's."""

    var inner: Self.S
    var clock: Self.C
    var alerts: AlertSink

    def __init__(out self, var inner: Self.S, var clock: Self.C, var alerts: AlertSink):
        self.inner = inner^
        self.clock = clock^
        self.alerts = alerts^

    def call(self, toward: Toward, order: UpdateOrder) raises SwitchError:
        var attempt = 1
        while True:
            try:
                self.inner.call(toward, order)
                return
            except e:
                # Success, the last failure, or an installer's verdict (`ENDED`): not retried.
                if e.kind != SwitchError.FAILED or attempt >= SWITCH_ATTEMPTS:
                    raise e^
                self.alerts.emit(
                    warn_line(
                        WARN_SWITCH_RETRIED,
                        "service="
                        + order.service
                        + ": the switch "
                        + String(toward)
                        + " failed (try "
                        + String(attempt)
                        + " of "
                        + String(SWITCH_ATTEMPTS)
                        + "), tried again in "
                        + String(SWITCH_RETRY_SECS)
                        + "s: "
                        + e.text,
                    )
                )
                self.clock.sleep_secs(SWITCH_RETRY_SECS)
                attempt += 1


comptime RetriedSwitch[P: DaemonPorts] = RetriedWith[HookedSwitch[P], P.Clock]
"""The switch the daemon's runner is given: the hooked switch, retried on the daemon's clock."""


def hooked_switch[P: DaemonPorts](ports: P, repository: Repository[P]) -> HookedSwitch[P]:
    """The switch of a hooked order on the host of `ports`: its roots, filesystem and service manager, and `repository`."""
    var placement = ports.placement_port()
    return HookedSwitch[P](placement.roots.copy(), placement.fs.copy(), ports.units_port(), repository.copy())


def retried_with[S: SwitchPort, C: StepClock](var switch: S, var clock: C, alerts: AlertSink) -> RetriedWith[S, C]:
    """`switch` tried up to `SWITCH_ATTEMPTS` times, a failed try but the last logged through `alerts` and tried again after
    `SWITCH_RETRY_SECS` of `clock`."""
    return RetriedWith[S, C](switch^, clock^, alerts.copy())


def retried[P: DaemonPorts](var switch: HookedSwitch[P], var clock: P.Clock, alerts: AlertSink) -> RetriedSwitch[P]:
    """The daemon's switch: `switch` retried on `clock`."""
    return retried_with(switch^, clock^, alerts)


def repository_switch[
    P: DaemonPorts
](repository: Repository[P], toward: Toward, order: UpdateOrder, entry: Target) raises SwitchError:
    """The switch of an order whose target the repository installer staged for `entry`: before `cutover` the installer's
    `activate` of the target; before `rollback` the previous version's `activate` from its own sealed `target.json`, or for a
    first install, after its hook's `rollback`, the package's removal; nothing to confirm, as nothing was placed. A previous
    version with no `target.json` is none this daemon can activate again."""
    if toward == Toward.TARGET:
        repository.activate(order, entry)
    elif toward == Toward.BACK:
        if Bool(order.previous) and Bool(order.previous_version):
            var previous = order.previous.value().copy()
            var version: Version
            try:
                version = Version.parse(order.previous_version.value())
            except e:
                raise SwitchError.failed(String(e))
            var found: Optional[Target]
            try:
                found = read(previous.dir())
            except e:
                raise SwitchError.failed(String(e))
            if not found:
                raise SwitchError.failed(
                    previous.dir() + " holds no " + TARGET_FILE + ": it cannot be activated again"
                )
            repository.back(order, entry, Optional[BackTo](BackTo(version^, previous.dir(), found.take())))
        elif not Bool(order.previous) and not Bool(order.previous_version):
            repository.back(order, entry, Optional[BackTo]())
        else:
            raise SwitchError.failed(half(order))


def half(order: UpdateOrder) -> String:
    """Why an order that names only half of the release it replaces cannot be switched back."""
    return "the order for " + order.service + " names only half of the release it replaces"


def names(order: UpdateOrder) raises String -> Tuple[ServiceName, Version]:
    """The service and the target of `order`, in their grammars."""
    var service: ServiceName
    try:
        service = ServiceName.parse(order.service)
    except e:
        raise String(e)
    var version: Version
    try:
        version = Version.parse(order.target_version)
    except e:
        raise String(e)
    return (service^, version^)
