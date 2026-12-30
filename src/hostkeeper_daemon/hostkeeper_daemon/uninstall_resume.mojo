# =============================================================================
# uninstall_resume.mojo -- steps 3 to 6 of an uninstall, from where the tombstone says the uninstall is.
# =============================================================================
#
# The port of the lower half of crates/hostkeeper-daemon/src/uninstall.rs (lines 53 to 460): the tombstone's write, `resume`, the
# release `current` names checked against its seal, the stop of the `run` units and the hook's `uninstall` step, the installer's
# `remove` and the removal of the service's files. `uninstall` (the entry, the refusals and the start's `resume_all`) is above
# it. The position is read from disk only: no tombstone is step 1; a tombstone is step 3, or step 5 once it says `hook_done`.
# Every step is idempotent, so a crash anywhere resumes, at the next order or at the daemon's start, by doing again what is not
# known to be done.
#
# Deviations from the Rust:
#   * `Result<X, Reply>` is `raises Reply -> X`, `Result<X, String>` is `raises String -> X`; a `Display` is `String(error)`.
#   * `write_tombstone`'s `change` closure is two flags, `hook_done` and `halted`, each OR-ed into the tombstone.
#   * The Rust `interrupted(refusal, detail)` is `uninstall_interrupted` (`verbs_update.interrupted` takes a `RunError`), and
#     `repository::finished` is imported as `failure_reply` (this module has its own `finished`).
#   * The hook's `uninstall` bound is `Bound(False, bound)`: the manifest's number is not zero, so the `NonZeroU64` check of
#     `Bound.seconds` is not asked again.
#   * `REASON_UNIT_STUCK` is here, with the step that uses it; `HOSTKEEPER` is in `uninstall`.
# =============================================================================

from hostkeeper_config import Expected, Manifest, Platform, ServiceName, Version
from hostkeeper_hook import Class, Outcome, Params, Phase, Step, StepReport, Verdict
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.fs import RealFs
from hostkeeper_placed.store import PlacedRecord, Tombstone
from hostkeeper_proto.release import Blob, Location, Target
from hostkeeper_proto.release import Manifest as ProtoManifest
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.launcher import AdditiveCall, Bound, StepExit
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.record import Loaded
from hostkeeper_steps.seal import Seal, read_seal

from hostkeeper_daemon.boot_params import boot_params
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.installed import CURRENT, linked_version
from hostkeeper_daemon.installers import Steps, steps_for
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_verdict import finished as failure_reply
from hostkeeper_daemon.target import read as target_read
from hostkeeper_daemon.target_manifest import manifest as target_manifest
from hostkeeper_daemon.uninstall_files import remove_package, remove_records

comptime REASON_UNIT_STUCK = "unit_stuck"
"""The reason of an uninstall that a unit of `[units] run` would not stop."""


def uninstall_interrupted(refusal: Refusal, detail: String) -> Reply:
    """An interruption of the uninstall that a later order or start resumes."""
    return Reply.interrupted(refusal, detail)


def finished(var verdict: Verdict, var reason: Optional[String]) -> Reply:
    """The uninstall's verdict."""
    return Reply.finished(verdict^, reason^, False)


def link_failed(error: String) -> Reply:
    """A failure of `placed.json` or of the host's files after the tombstone: the uninstall stops where it is, and the next order
    or start resumes it."""
    return uninstall_interrupted(Refusal.LINK_FAILED, error)


def write_tombstone[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, hook_done: Bool, halted: Bool) raises PlacedError -> Tombstone:
    """Writes the tombstone of `service`, made when it has none, with `hook_done` and `halted` set when asked, under the lock of
    `placed.json`; the tombstone as written."""
    var placer = ctx.placer()
    var lock = placer.lock()
    var record = placer.store().load()
    var tombstone = Tombstone()
    var there = record.tombstone(service.as_str())
    if there:
        tombstone = there.take()
    if hook_done:
        tombstone.hook_done = True
    if halted:
        tombstone.halted = True
    var written = tombstone.copy()
    record.put_tombstone(service.as_str(), tombstone^)
    placer.store().save(record, lock)
    return written^


def resume[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, tombstone: Tombstone) -> Reply:
    """Steps 3 to 6, from where the tombstone says the uninstall is."""
    if tombstone.halted:
        return Reply.refused(
            Refusal.HALTED,
            "the uninstall of " + service.as_str() + " halted; nothing more of it runs until `clear_halt`",
        )
    if tombstone.hook_done:
        return remove(ctx, service)
    try:
        stop_and_run_hook(ctx, service)
    except ended:
        return ended^
    try:
        _ = write_tombstone(ctx, service, True, False)
    except error:
        return link_failed(String(error))
    return remove(ctx, service)


struct Release(Copyable, Movable):
    """The release `current` names, checked against its seal, with its manifest and its hook."""

    var version: Version
    var dir: String
    var manifest: Manifest
    var executable: String

    def __init__(out self, var version: Version, var dir: String, var manifest: Manifest, var executable: String):
        self.version = version^
        self.dir = dir^
        self.manifest = manifest^
        self.executable = executable^

    def bound(self) -> Optional[UInt64]:
        """The manifest's bound of the `uninstall` step: `None` when it has no way to run it."""
        return self.manifest.hook.timeout_secs.uninstall

    def builtin(self) -> Bool:
        """Whether the release runs the built-in steps (no hook program), whose `uninstall` runs nothing: it can always be
        uninstalled, whatever its bounds say (packages-lifecycle.md section 6.3)."""
        return len(self.manifest.hook.command) == 0


def current_release[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, version: Version) raises String -> Release:
    """The release of `service` at `version`: its manifest read for the service and version, its tree the one its seal names, its
    hook a file of it. A release that is not what was verified never runs."""
    var layout = Layout.package(ctx.dirs.packages + "/" + service.as_str())
    var dir = layout.version_path(version.as_str())
    var expected = Expected(service.copy(), version.copy(), Platform.current())
    var manifest: Manifest
    try:
        manifest = target_manifest(dir, expected, ctx.own_version)
    except error:
        raise String(error)
    var bytes: List[UInt8]
    try:
        bytes = read_seal(layout.seal_path(version.as_str()))
    except error:
        raise String(error)
    var seal: Seal
    try:
        seal = Seal.parse(Span(bytes))
    except error:
        raise String(error)
    var staged: Staged
    try:
        staged = Staged.seal(dir)
    except error:
        raise String(error)
    if staged.digest() != seal.tree_digest():
        raise dir + " is not the tree its seal names"
    var executable = String()
    if len(manifest.hook.command) > 0:
        try:
            executable = staged.check(manifest.hook.command[0])
        except error:
            raise String(error)
    else:
        # The built-in steps run no program: the tree is checked all the same.
        try:
            staged.check_tree()
        except error:
            raise String(error)
    return Release(version.copy(), dir^, manifest^, executable^)


def stop_and_run_hook[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Reply:
    """Steps 3 and 4: the `run` units stopped, then the hook's `uninstall` step. Returns when it exited 0; otherwise raises the
    reply the uninstall ends with."""
    var found = linked_version(ctx.dirs.packages, service, CURRENT)
    if not found:
        raise uninstall_interrupted(
            Refusal.RELEASE_UNREADABLE,
            service.as_str() + " has no `current` to run its uninstall step from",
        )
    var version = found.value().copy()
    var release: Release
    try:
        release = current_release(ctx, service, version)
    except why:
        raise uninstall_interrupted(Refusal.RELEASE_UNREADABLE, why)
    var bound = Optional[UInt64]()
    if not release.builtin():
        bound = release.bound()
        if not bound:
            raise uninstall_interrupted(
                Refusal.UNINSTALL_UNSUPPORTED,
                "the manifest of "
                + service.as_str()
                + " "
                + version.as_str()
                + " has no [hook.timeout_secs] uninstall",
            )
    for unit in release.manifest.run:
        try:
            ctx.ports.units_port().stop_unit(unit)
        except error:
            ctx.alert(String(REASON_UNIT_STUCK), "service=" + service.as_str() + ": " + String(error))
            raise finished(
                Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT),
                Optional[String](String(REASON_UNIT_STUCK)),
            )
    # The built-in `uninstall` runs nothing.
    if not bound:
        return
    var ended = run_hook(ctx, service, release, bound.value())
    var line = String()
    if ended.last_line:
        line = ended.last_line.value().copy()
    var report = StepReport.read(line)
    # How each end of the step is read: the `uninstall` row of `hostkeeper_hook.next`.
    var outcome = Outcome.from_exit(ended.code)
    if outcome == Outcome.SUCCESS:
        return
    if outcome == Outcome.FAILURE:
        raise finished(Verdict.failed(Phase.BEFORE_COMMIT, report.class_), report.reason.copy())
    if outcome == Outcome.DEFERRED:
        raise finished(Verdict.deferred(report.retry_after_secs), report.reason.copy())
    # The halt is recorded in the tombstone; a tombstone that cannot be written leaves the uninstall interrupted, to run the step
    # again.
    try:
        _ = write_tombstone(ctx, service, False, True)
    except error:
        raise link_failed(String(error))
    raise finished(Verdict.halt(), report.reason.copy())


def run_hook[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, release: Release, bound: UInt64) raises Reply -> StepExit:
    """Runs the hook's `uninstall` step from `release`: the params of `current` in the service's params file, the unit
    `updater-<service>-uninstall-<generation>` (one of that name left by a crash is stopped first), bounded by the manifest's
    `uninstall` bound. A launcher that fails after it may have started the unit has it stopped; one that cannot be stopped is
    `unstopped`, and the caller keeps the service locked."""
    var params: Params
    try:
        params = boot_params(release.manifest, release.dir, release.version)
    except why:
        raise Reply.refused(Refusal.MANIFEST_MISMATCH, String(why))
    try:
        make_private(ctx.service_dir(service))
    except error:
        raise uninstall_interrupted(Refusal.STORE_FAILED, String(error))
    var store = ctx.store(service)
    var generation = UInt64(0)
    try:
        var loaded = store.load()
        if loaded.kind == Loaded.CURRENT:
            generation = loaded.record.value().generation
    except:
        pass
    var unit = "updater-" + service.as_str() + "-" + String(Step.UNINSTALL.name()) + "-" + String(generation)
    var launcher = ctx.ports.launcher_port()
    try:
        launcher.stop(unit)
    except error:
        raise uninstall_interrupted(Refusal.LAUNCHER_FAILED, String(error))
    try:
        store.save_params(params.to_toml())
    except error:
        raise uninstall_interrupted(Refusal.STORE_FAILED, String(error))
    var command = release.manifest.hook.command.copy()
    var hook_args = List[String]()
    for i in range(1, len(command)):
        hook_args.append(command[i].copy())
    var call = AdditiveCall(
        service.as_str(),
        String(Step.UNINSTALL.name()),
        hook_args,
        store.params_path(),
        release.executable,
        unit,
        Bound(False, bound),
    )
    var ended: StepExit
    try:
        ended = launcher.run_additive(call)
    except error:
        try:
            launcher.stop(unit)
        except stop:
            raise uninstall_interrupted(
                Refusal.UNSTOPPED,
                String(error) + "; its unit " + unit + " could not be stopped (" + String(stop) + ")",
            )
        raise uninstall_interrupted(Refusal.LAUNCHER_FAILED, String(error) + "; its unit " + unit + " was stopped")
    try:
        store.remove_params()
    except error:
        raise uninstall_interrupted(Refusal.STORE_FAILED, String(error))
    return ended^


def remove[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) -> Reply:
    """Steps 5 and 6, then the tombstone goes: the service is gone."""
    var record: PlacedRecord
    try:
        record = ctx.placer().store().load()
    except error:
        return link_failed(String(error))
    var steps: Optional[Steps]
    try:
        steps = steps_for(record, service)
    except text:
        return link_failed(text)
    if steps:
        try:
            remove_repository(ctx, service)
        except reply:
            return reply^
    # No installer recorded: no package manager owns a file of the service.
    #
    # The package directory as the placement's filesystem reaches it; the daemon's own state directory, which is no placed path,
    # as this process sees it.
    var placement = ctx.ports.placement_port()
    try:
        remove_package(placement.fs, placement.roots.packages().dir(), service)
        remove_records(RealFs(String("/")), ctx.dirs.state, service)
    except error:
        return link_failed("the files of " + service.as_str() + " could not be removed: " + String(error))
    try:
        var placer = ctx.placer()
        var lock = placer.lock()
        var latest = placer.store().load()
        _ = latest.remove_tombstone(service.as_str())
        placer.store().save(latest, lock)
    except error:
        return link_failed(String(error))
    return finished(Verdict.succeeded(False), Optional[String]())


def remove_repository[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Reply:
    """Step 5 for a repository package: the installer's `remove` (unhold, purge, the enablement links, `daemon-reload`, the
    record dropped), within the `remove_secs` of the version `current` names. A failure is the uninstall's verdict, with its
    class and reason, and the tombstone stays, so the next uninstall order runs the step again."""
    var entry = Optional[Target]()
    var found = linked_version(ctx.dirs.packages, service, CURRENT)
    if found:
        var dir = ctx.dirs.packages + "/" + service.as_str() + "/" + found.value().as_str()
        try:
            entry = target_read(dir)
        except error:
            raise link_failed(String(error))
    var recorded = String()
    try:
        var record = ctx.placer().store().load()
        var installer = record.installer_of(service.as_str())
        if installer:
            recorded = installer.value().copy()
    except:
        pass
    # A `current` gone (a resume after step 6 began) leaves the record's installer, and the bound the installer falls back to.
    var target: Target
    if entry:
        target = entry.take()
    else:
        target = Target(recorded^, List[Location](), String(), UInt64(0), Optional[Blob](), Optional[ProtoManifest](), Optional[String](), Optional[String]())
    try:
        ctx.repository().remove(service, target)
    except failure:
        raise failure_reply(failure)
