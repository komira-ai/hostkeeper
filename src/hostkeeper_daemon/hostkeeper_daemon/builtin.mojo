# =============================================================================
# builtin.mojo -- the daemon's built-in steps (packages-lifecycle.md section 6.3): the steps of a service whose version has no
# hook command, shipped code like an installer, which the step runner runs in place of a hook.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/builtin.rs from line 40 (the waits of lines 40 to 197 are `builtin_wait`):
#
#   | Step                              | Does                                                                              |
#   |-----------------------------------|-----------------------------------------------------------------------------------|
#   | `prepare`, `cleanup`, `uninstall` | Nothing                                                                           |
#   | `cutover`                         | Restarts every `run` unit and waits, within the step's bound, for the run set to  |
#   |                                   | be live (one of its units active); a set none of whose units is active in time is |
#   |                                   | `Failed`, `release`, `REASON_UNIT_INACTIVE`                                       |
#   | `verify`                          | Passes when the run set is live (one of its units active) and the health URL, if  |
#   |                                   | any, answers 2xx; otherwise defers (`VERIFY_RETRY_SECS`), until the runner's      |
#   |                                   | verify window is over                                                             |
#   | `rollback`                        | Restarts the `run` units of the release `current` was switched back to; for a     |
#   |                                   | first install, whose package the switch removed, nothing                          |
#
# A force also watches the units it saw active for `force_settle_secs` (`builtin_wait.start_and_settle`); the built-in steps do
# not.
#
# They apply to a repository version (one with `target.json`, `target`) whose manifest names no hook command. The daemon's own
# service runs `builtin_exit`, every step exiting 0, whatever its version: its unit runs the daemon, and its new binary switches
# once it has started (`own_package`); so does a version of another service without `target.json`.
#
# Deviations from the Rust:
#   * `BuiltinPorts[P]` and `BuiltinSteps[P]` are generic over the one ports bundle `P` (API_core D1); `BuiltinSteps[P]` is the
#     runner's `BuiltinPort`, where Rust has `Arc<dyn Fn>`.
#   * `exit_line` writes the compact JSON object by hand, keys in byte order (serde_json's `BTreeMap` order): `class`, `detail`,
#     `reason` and, when there is one, `retry_after_secs`; strings are escaped by komira's `write_json_string`.
#   * `repository_manifest` returns `Optional[ManifestOrWhy]` for the Rust `Option<Result<Manifest, String>>`: none = no
#     `target.json`; `manifest` none = it did not read, and `why` says why.
#   * `POLL_SECS` and the waits are in `builtin_wait` (it stays below `verbs_force`); they are not re-exported here.
# =============================================================================

from json import write_json_string

from hostkeeper_config import Expected, HostkeeperVersion, Manifest, Platform, ServiceName, Version
from hostkeeper_hook import Step
from hostkeeper_observe.observe import HealthView
from hostkeeper_observe.observer import Observer
from hostkeeper_placed.unit_control import UnitControl
from hostkeeper_steps._sys import join, lstat
from hostkeeper_steps.launcher import Bound, StepExit, builtin_exit
from hostkeeper_steps.order import UpdateOrder
from hostkeeper_steps.switch import BuiltinPort

from hostkeeper_daemon.builtin_wait import is_live, start_and_wait
from hostkeeper_daemon.observer import observe
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.target import TARGET_FILE
from hostkeeper_daemon.target_manifest import manifest as target_manifest

comptime REASON_UNIT_INACTIVE = "unit_inactive"
"""The reason of a `cutover` whose `run` unit did not become active within the step's bound."""

comptime REASON_NOT_SERVING = "not_serving"
"""The reason of a `verify` that defers: no `run` unit is active, or the health URL did not answer 2xx."""

comptime VERIFY_RETRY_SECS: UInt64 = 5
"""The seconds a deferring `verify` asks to be run again after."""


struct BuiltinPorts[P: DaemonPorts](Copyable, Movable):
    """What the built-in steps look at the host through: handles, so copies share state."""

    var units: Self.P.Units
    var clock: Self.P.Clock
    var observer: Observer[Self.P.Manager, Self.P.Process, Self.P.Health, Self.P.Expected]
    var packages: String
    """The packages directory, as the observer reads it."""
    var binaries: String
    """The daemon's binary directory, as the observer reads it."""
    var own: HostkeeperVersion

    def __init__(
        out self,
        var units: Self.P.Units,
        var clock: Self.P.Clock,
        var observer: Observer[Self.P.Manager, Self.P.Process, Self.P.Health, Self.P.Expected],
        var packages: String,
        var binaries: String,
        var own: HostkeeperVersion,
    ):
        self.units = units^
        self.clock = clock^
        self.observer = observer^
        self.packages = packages^
        self.binaries = binaries^
        self.own = own^


struct ManifestOrWhy(Copyable, Movable):
    """The manifest of a repository version, or why it did not read: the Rust `Result<Manifest, String>`."""

    var manifest: Optional[Manifest]
    """The manifest; none when it did not read."""
    var why: String
    """Why it did not read, when `manifest` is none."""

    def __init__(out self, var manifest: Optional[Manifest], var why: String):
        self.manifest = manifest^
        self.why = why^


struct BuiltinSteps[P: DaemonPorts](BuiltinPort, Copyable, Movable):
    """The built-in steps over `ports`, for the step runner."""

    var ports: BuiltinPorts[Self.P]

    def __init__(out self, var ports: BuiltinPorts[Self.P]):
        self.ports = ports^

    def run(self, step: Step, order: UpdateOrder, bound: Bound) -> StepExit:
        """One built-in step of `order`."""
        if order.service == SELF_SERVICE:
            # hostkeeper's own steps restart nothing: its unit runs this daemon, and its new binary switches once it has
            # started (`own_package`).
            return builtin_exit()
        var version = order.target_version.copy()
        var dir = order.staged.dir()
        if step == Step.ROLLBACK and Bool(order.previous) and Bool(order.previous_version):
            version = order.previous_version.value().copy()
            dir = order.previous.value().dir()
        var found = repository_manifest(self.ports, order.service, version, dir)
        if not found:
            return builtin_exit()
        var seen = found.take()
        if not seen.manifest:
            return exit_line(1, "release", "manifest_invalid", seen.why, Optional[UInt64]())
        var manifest = seen.manifest.take()
        var bound_secs = UInt64.MAX if bound.is_unbounded else bound.secs
        if (
            step == Step.PREPARE
            or step == Step.CLEANUP
            or step == Step.UNINSTALL
            or step == Step.DRAIN
            or step == Step.RESUME
        ):
            return builtin_exit()
        # A first install has nothing to start again: the switch back removed its package.
        if step == Step.ROLLBACK and not Bool(order.previous):
            return builtin_exit()
        if step == Step.CUTOVER or step == Step.ROLLBACK:
            return restart(self.ports, manifest.run, bound_secs, step)
        return verify(self.ports, manifest.name, manifest.run)


def builtin[P: DaemonPorts](var ports: BuiltinPorts[P]) -> BuiltinSteps[P]:
    """The built-in steps over `ports`, for the step runner."""
    return BuiltinSteps[P](ports^)


def _quoted(text: String) -> String:
    """`text` as a JSON string, quotes included."""
    var out = List[UInt8]()
    write_json_string(out, text)
    return String(unsafe_from_utf8=Span(out))


def exit_line(code: Int, class_: String, reason: String, detail: String, retry: Optional[UInt64]) -> StepExit:
    """The exit of a step that failed or deferred for `reason`, with `detail`: its last line is the compact JSON object
    `{"class":..,"detail":..,"reason":..}`, with `,"retry_after_secs":N` after it when `retry` is given."""
    var line = '{"class":' + _quoted(class_) + ',"detail":' + _quoted(detail) + ',"reason":' + _quoted(reason)
    if retry:
        line += ',"retry_after_secs":' + String(retry.value())
    line += "}"
    return StepExit(Optional[Int](code), Optional[String](line^), List[String]())


def has_target(dir: String) -> Bool:
    """Whether the version directory `dir` holds `target.json`: a repository version."""
    try:
        return Bool(lstat(join(dir, TARGET_FILE)))
    except:
        return False


def repository_manifest[
    P: DaemonPorts
](ports: BuiltinPorts[P], service: String, version: String, dir: String) -> Optional[ManifestOrWhy]:
    """The manifest of the version in `dir` at `version` of `service`: of a repository version; none for a version without
    `target.json`, a `ManifestOrWhy` with no manifest for one whose manifest does not read."""
    if not has_target(dir):
        return Optional[ManifestOrWhy]()
    var name: ServiceName
    var number: Version
    try:
        name = ServiceName.parse(service)
    except e:
        return Optional[ManifestOrWhy](ManifestOrWhy(Optional[Manifest](), String(e)))
    try:
        number = Version.parse(version)
    except e:
        return Optional[ManifestOrWhy](ManifestOrWhy(Optional[Manifest](), String(e)))
    var expected = Expected(name^, number^, Platform.current())
    try:
        var read = target_manifest(dir, expected, ports.own)
        return Optional[ManifestOrWhy](ManifestOrWhy(Optional[Manifest](read^), String()))
    except e:
        return Optional[ManifestOrWhy](ManifestOrWhy(Optional[Manifest](), String(e)))


def _stop_all[U: UnitControl](units: U, run: List[String]) raises String:
    """Stops every unit of `run`, in order; the first error is raised as its text."""
    for unit in run:
        try:
            units.stop_unit(unit)
        except e:
            raise String(e)


def restart[
    P: DaemonPorts
](ports: BuiltinPorts[P], run: List[String], bound_secs: UInt64, step: Step) -> StepExit:
    """Stops and starts every unit of `run`, then waits for the run set to be live."""
    try:
        _stop_all(ports.units, run)
        start_and_wait(ports.units, ports.clock, run, bound_secs, "the " + String(step.name()) + " bound")
    except why:
        return exit_line(1, "release", REASON_UNIT_INACTIVE, why, Optional[UInt64]())
    return builtin_exit()


def verify[P: DaemonPorts](ports: BuiltinPorts[P], service: ServiceName, run: List[String]) -> StepExit:
    """Whether the run set `run` is live (one of its units active) and the health URL of `service` answers 2xx."""
    if not is_live(ports.units, run):
        return exit_line(
            75,
            "environment",
            REASON_NOT_SERVING,
            "not active: " + ", ".join(run),
            Optional[UInt64](VERIFY_RETRY_SECS),
        )
    var seen = observe(ports.observer, ports.packages, ports.binaries, ports.own, service)
    if seen and seen.value().health.kind == HealthView.UNHEALTHY:
        return exit_line(
            75,
            "environment",
            REASON_NOT_SERVING,
            "the health URL is " + seen.value().health.reason.token(),
            Optional[UInt64](VERIFY_RETRY_SECS),
        )
    return builtin_exit()
