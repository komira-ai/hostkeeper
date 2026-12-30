# =============================================================================
# boot_step.mojo -- the run of a service's `[hook] boot` step from `current` (design section 6.5).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/boot_step.rs. The step is run at the daemon's start (`boot`), and after a force has
# switched `current`, before it starts the target's `run` units (`verbs_force_switch`). It is the hook's reconcile: run with no
# `prepare` before it, at every start and after every force, so it must be safe to run again and safe on a host no step of an
# update has touched. Run by a force, its params file also holds `updater.after_force = true`. The bound is the manifest's
# `cutover` bound at a start; after a force it is the `prepare` bound (the updater's ceiling when that is 0) plus the `cutover`
# bound.
#
# Deviations from the Rust:
#   * `Result<Option<StepExit>, NotRun>` is `raises NotRun -> Optional[StepExit]`; `NotRun` is one struct with a `kind`.
#   * The paths are `String`s joined with `/`; `Staged.check(&hook)` gets the program of the hook's command as text (an empty
#     text when the command is empty, as Rust's `PathBuf::default()`).
#   * `Bound` is made with its fields (`Bound(False, secs)`), the Rust `NonZeroU64` being a manifest invariant here too.
#   * `crate::target::manifest` is `target_manifest.manifest`.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.manifest import Expected, Hook, Manifest
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_config.platform import Platform
from hostkeeper_hook import AFTER_FORCE_KEY, Params, Scalar
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.ceiling import PREPARE_CEILING_SECS
from hostkeeper_steps.launcher import AdditiveCall, Bound, LaunchError, StepExit
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.order import REASON_ARTIFACT_CHANGED
from hostkeeper_steps.record import Loaded
from hostkeeper_steps.seal import Seal, read_seal

from hostkeeper_daemon.boot_params import boot_params, current_version
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.locks import Package
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.target_manifest import manifest as manifest_of


@fieldwise_init
struct Caller(Equatable, ImplicitlyCopyable, Movable):
    """Who runs the boot step."""

    comptime START = Caller(0)
    """The daemon's start, after its start pass."""
    comptime FORCE = Caller(1)
    """A force, once `current` names its target."""

    var kind: Int

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


struct NotRun(Copyable, Movable, Writable):
    """Why the boot step did not run to an exit; the error `run` raises."""

    comptime FAILED: Int = 0
    """It could not be run, or its launcher failed and its unit was stopped."""
    comptime UNSTOPPABLE: Int = 1
    """Its launcher failed and its unit could not be stopped: it may still run."""

    var kind: Int
    var why: String
    """What went wrong."""
    var package: Optional[Package]
    """`UNSTOPPABLE`: the version of `current`, as its seal names it, which the caller holds the service's lock for."""

    def __init__(out self, kind: Int, var why: String, var package: Optional[Package]):
        self.kind = kind
        self.why = why^
        self.package = package^

    @staticmethod
    def failed(why: String) -> Self:
        """`NotRun::Failed(why)`."""
        return Self(Self.FAILED, why.copy(), Optional[Package]())

    @staticmethod
    def unstoppable(why: String, var package: Optional[Package]) -> Self:
        """`NotRun::Unstoppable { why, package }`."""
        return Self(Self.UNSTOPPABLE, why.copy(), package^)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it (the package, which has no text of its own here, as its version)."""
        if self.kind == Self.FAILED:
            writer.write("Failed(", debug_str(self.why), ")")
        else:
            writer.write("Unstoppable { why: ", debug_str(self.why), ", package: ")
            if self.package:
                writer.write("Some(", self.package.value().version.as_str(), ")")
            else:
                writer.write("None")
            writer.write(" }")


def _text(error: Some[Writable]) -> NotRun:
    """`NotRun::Failed(error.to_string())`."""
    return NotRun.failed(String(error))


def bound(hook: Hook, caller: Caller) -> UInt64:
    """The bound of the boot step of `hook` run by `caller`, in seconds: the `cutover` bound at a start; after a force the
    `prepare` bound (the updater's ceiling when that is 0 or none) plus it, saturating."""
    var cutover = hook.timeout_secs.cutover
    if caller == Caller.START:
        return cutover
    var prepare = PREPARE_CEILING_SECS
    if hook.timeout_secs.prepare and hook.timeout_secs.prepare.value() != 0:
        prepare = hook.timeout_secs.prepare.value()
    var sum = cutover + prepare
    if sum < cutover:
        return UInt64.MAX
    return sum


def run[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, caller: Caller) raises NotRun -> Optional[StepExit]:
    """Runs the `boot` step of `service` from `current`: a tree that still has the digest of its seal, the manifest's hook, the
    params file of the update mechanism, the unit `updater-<service>-boot-<generation>` (a unit of that name left by an earlier
    run is stopped first), bounded as `caller` says (`bound`). `None` when there is nothing to run: no `current`, or a manifest
    that names no `boot` step.

    A launcher that fails after it may have started the unit (anything but `NO_START`) leaves the unit possibly alive: it is
    stopped before its params file goes, and when it cannot be stopped the params file stays and the error is
    `NotRun.UNSTOPPABLE`, for the caller to keep the service locked, so that no order of it runs beside the step."""
    var package_dir = ctx.dirs.packages + "/" + service.as_str()
    var found = Optional[Version]()
    try:
        found = current_version(package_dir)
    except bad:
        raise NotRun.failed(String(bad))
    if not found:
        return Optional[StepExit]()
    var version = found.take()
    var layout = Layout.package(package_dir)
    var dir = layout.version_path(version.as_str())
    var expected = Expected(service.copy(), version.copy(), Platform.current())
    var read = Optional[Manifest]()
    try:
        read = Optional[Manifest](manifest_of(dir, expected, ctx.own_version))
    except refused:
        raise _text(refused)
    var manifest = read.take()
    if not manifest.hook.boot:
        return Optional[StepExit]()
    var step = manifest.hook.boot.value().copy()
    var sealed = List[UInt8]()
    try:
        sealed = read_seal(layout.seal_path(version.as_str()))
    except io:
        raise _text(io)
    var seal: Seal
    try:
        seal = Seal.parse(Span(sealed))
    except bad_seal:
        raise _text(bad_seal)
    var staged: Staged
    try:
        staged = Staged.seal(dir)
    except bad_tree:
        raise _text(bad_tree)
    if staged.digest() != seal.tree_digest():
        raise NotRun.failed(String(REASON_ARTIFACT_CHANGED) + ": " + dir + " is not the tree its seal names")
    var command = manifest.hook.command.copy()
    var hook = String()
    var hook_args = List[String]()
    if len(command) > 0:
        hook = command[0].copy()
        for i in range(1, len(command)):
            hook_args.append(command[i].copy())
    var executable: String
    try:
        executable = staged.check(hook)
    except unsafe:
        raise _text(unsafe)
    var params = Params()
    try:
        params = boot_params(manifest, dir, version)
    except bad_params:
        raise NotRun.failed(String(bad_params))
    if caller == Caller.FORCE:
        params.insert(AFTER_FORCE_KEY, Scalar.boolean(True))
    try:
        make_private(ctx.service_dir(service))
    except private:
        raise _text(private)
    var store = ctx.store(service)
    var generation = UInt64(0)
    try:
        var loaded = store.load()
        if loaded.kind == Loaded.CURRENT:
            generation = loaded.record.value().generation
    except:
        pass
    var unit = "updater-" + service.as_str() + "-boot-" + String(generation)
    var launcher = ctx.ports.launcher_port()
    try:
        launcher.stop(unit)
    except lost:
        raise _text(lost)
    try:
        store.save_params(params.to_toml())
    except unsaved:
        raise _text(unsaved)
    var ended = Optional[StepExit]()
    var failure = Optional[NotRun]()
    try:
        ended = Optional[StepExit](
            launcher.run_additive(
                AdditiveCall(
                    service.as_str(),
                    step,
                    hook_args,
                    store.params_path(),
                    executable,
                    unit,
                    Bound(False, bound(manifest.hook, caller)),
                )
            )
        )
    except error:
        if error.kind == LaunchError.NO_START:
            failure = Optional[NotRun](_text(error))
        else:
            # The unit may have started and run on: it is stopped before its params file goes.
            var stopped = True
            var not_stopped = String()
            try:
                launcher.stop(unit)
            except stop:
                stopped = False
                not_stopped = String(stop)
            if stopped:
                failure = Optional[NotRun](NotRun.failed(String(error) + "; its unit " + unit + " was stopped"))
            else:
                # The seal's package digest was checked when the seal was read.
                var package = Optional[Package]()
                var digest = PackageDigest.new(seal.package_digest())
                if digest:
                    package = Optional[Package](Package(HookedVerb.UPDATE, version, digest.value()))
                raise NotRun.unstoppable(
                    String(error)
                    + "; its unit "
                    + unit
                    + " could not be stopped ("
                    + not_stopped
                    + "), so "
                    + service.as_str()
                    + " stays locked",
                    package^,
                )
    try:
        store.remove_params()
    except unremoved:
        raise _text(unremoved)
    if failure:
        raise failure.take()
    return ended^


def _debug_code(code: Optional[Int]) -> String:
    """`Some(1)` or `None`: the `Debug` text of an exit code."""
    if code:
        return "Some(" + String(code.value()) + ")"
    return "None"


def failed_exit(exit: StepExit) -> String:
    """The words of a boot step that ran to `exit` and did not exit 0."""
    var last = String()
    if exit.last_line:
        last = exit.last_line.value().copy()
    return "the boot step ended with code " + _debug_code(exit.code) + ": " + last
