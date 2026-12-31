# =============================================================================
# maintenance_launch.mojo -- the launch of one step of a maintenance turn, and how its end reads as the run record's `Outcome`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_run/launch.rs lines 1-325 (`ended` and `launch_failed`, lines 326-361, are
# `hostkeeper_daemon_maintenance.run_texts`):
#   * the maintenance hook's steps (stage, apply, check): `<this binary> maintenance-hook <prepare|cutover|verify> --params <file>`
#     through the host's launcher as an additive step of the service `hostkeeper`, unit `updater-hostkeeper-<step>-<try>`, with no
#     bound (an OS update is never cut). The params file is beside the run record: the run's parameters (`PARAMS_FILE`) for
#     `prepare` and `verify`, and for `cutover` the same parameters naming the one kind applied (`CUTOVER_PARAMS_FILE`). Exit 0 is
#     `Outcome.ok()`, 75 `Outcome.deferred(..)`, anything else `Outcome.failed(..)`;
#   * a service's `drain` or `resume`: the step the manifest of the service's `current` release names in `[hook] drain` or
#     `[hook] resume`, from a tree that still has the digest of its seal, through `run_maintenance_step`, unit
#     `updater-<service>-<drain|resume>-<try>`. Its params file (`<service>.params`, beside the record) holds the manifest's
#     `[params]`, the service and the run's id, and for a `drain` with a deadline the deadline in unix seconds; the drain is bounded
#     by exactly the run's `drain_deadline_secs` (a deadline of 0 by one second), unbounded without one; a resume by
#     `RESUME_BOUND_SECS`. A service whose release names no such step is not touched: the step is `Outcome.ok()`;
#   * `planned_services`: the installed services (those with a `current`) whose release names a `drain` and a `resume`, by name; a
#     release that cannot be read is refused, but for an archive version whose manifest names neither (passed over, with a log line).
# A unit of the same name left by an earlier run is stopped before the launch. A launcher that fails is `Outcome.failed(..)`, its
# unit stopped. The reason of an outcome names the step's exit and the hook's reason and detail, never a parameter.
#
# Deviations from the Rust:
#   * `run` takes the path of this binary as `exe` (production: `program.host_exe()`, which is empty when /proc/self/exe cannot be
#     read; an empty `exe` is the Rust `current_exe()` error, worded `EXE_UNREADABLE`), and the run's parameters as `RunParams`
#     (the sequencer reads them once);
#   * `Result<_, String>` is `raises String`; `Release.of` is `release_of` (a static method cannot be generic over the ports here);
#   * the params JSON is komira's `proto_codec.encode_json` (the Rust walks a prost descriptor pool); the bytes are pinned by the
#     fixture the Rust side writes;
#   * the manifest's `[params]` are read by `boot_params.declared` (komira's `Params` has no `parse_declared`), the same refusals;
#   * `Release` reads the release through `target_manifest.installed_release` and `seal_of`, the helpers `boot_step` shares;
#   * the Rust `Unix + secs` saturates at `UInt64.max` first (`sat_add_u64`), then is clamped to `Int.max` for the params file.
# =============================================================================

from hostkeeper_config.manifest import Manifest
from hostkeeper_config.names import ServiceName
from hostkeeper_hook import DRAIN_DEADLINE_KEY, RUN_ID_KEY, SERVICE_KEY, Outcome as ExitOutcome, Params, Scalar, Step
from hostkeeper_proto.agent_maintenance import Maintain, MaintenanceKind
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.launcher import AdditiveCall, Bound, LaunchError, StepExit
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.maintenance_machine import Launch, Outcome
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import MaintenanceRecord
from hostkeeper_steps.maintenance_step import (
    MaintenanceCall,
    MaintenanceExit,
    MaintenanceOutcome,
    MaintenanceStep,
    run_maintenance_step,
)
from hostkeeper_steps._sys import join, read_text

from proto_codec import encode_json
from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_daemon_maintenance.drive import RunParams
from hostkeeper_daemon_maintenance.run_state import wire_kind
from hostkeeper_daemon_maintenance.run_texts import ended, launch_failed
from hostkeeper_daemon_maintenance.runs import PARAMS_FILE, params_path
from hostkeeper_daemon_maintenance.texts import sat_add_u64
from hostkeeper_daemon.boot_params import current_version, declared
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.files import WriteGate, write_atomic
from hostkeeper_daemon.installed import service_dirs
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.package_dirs import ARCHIVE_MANIFEST, is_archive
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.target_manifest import installed_release, seal_of

comptime CUTOVER_PARAMS_FILE = "maintain-cutover.json"
"""The params file of the hook's `cutover`: the run's parameters naming the one kind applied."""
comptime HOOK_SUBCOMMAND = "maintenance-hook"
"""The subcommand of this binary that is the maintenance hook."""
comptime EXE_UNREADABLE = "this binary's path cannot be read: the image of this process cannot be read"
"""The failure of a step launched when `exe` is empty."""


def run[
    P: DaemonPorts
](ctx: Ctx[P], exe: String, dir: String, record: MaintenanceRecord, step: Launch, params: RunParams) -> Outcome:
    """Launches `step` of the turn `record` (the record of its start written) and waits for its end; every failure is
    `Outcome.failed(why)`. `dir` is the run record's directory."""
    try:
        if step.kind == Launch.STAGE:
            return hook_step[P](ctx, exe, record, Step.PREPARE, params_path(dir))
        if step.kind == Launch.CHECK:
            return hook_step[P](ctx, exe, record, Step.VERIFY, params_path(dir))
        if step.kind == Launch.APPLY:
            var path = cutover_params(dir, params, step.apply_kind)
            return hook_step[P](ctx, exe, record, Step.CUTOVER, path)
        if step.kind == Launch.DRAIN:
            return service_step[P](ctx, dir, record, step.service_name(), MaintenanceStep.drain(), params)
        return service_step[P](ctx, dir, record, step.service_name(), MaintenanceStep.resume(), params)
    except why:
        return Outcome.failed(why)


def to_json(maintain: Maintain) raises String -> String:
    """`maintain` as proto3 canonical JSON, the form the maintenance hook reads."""
    try:
        return encode_json(maintain)
    except e:
        raise String(e)


def write_params(dir: String, maintain: Maintain) raises String:
    """Writes the run's parameters (`maintain` as proto3 JSON) to `PARAMS_FILE` in `dir`, durably, mode 0600; raises the text of
    the failure."""
    var json = to_json(maintain)
    try:
        write_atomic(dir, String(PARAMS_FILE), json.as_bytes(), WriteGate.never())
    except e:
        raise String(e)


def cutover_params(dir: String, params: RunParams, kind: RecordKind) raises String -> String:
    """Writes the params file of the `cutover` of `kind` (the run's parameters naming that kind alone) and gives its path; raises
    `params.error` when they did not read."""
    if not params.params:
        raise params.error.copy()
    var maintain = params.params.value().maintain()
    var wire = List[MaintenanceKind]()
    wire.append(wire_kind(kind))
    maintain.kinds = wire^
    var json = to_json(maintain)
    try:
        write_atomic(dir, String(CUTOVER_PARAMS_FILE), json.as_bytes(), WriteGate.never())
    except e:
        raise String(e)
    return join(dir, String(CUTOVER_PARAMS_FILE))


def unit_of(service: String, step: Step, record: MaintenanceRecord) -> String:
    """The unit of `step` of `service` in the turn of `record`: `updater-<service>-<step>-<order_try>`."""
    return "updater-" + service + "-" + String(step.name()) + "-" + String(record.order_try)


def _stopped[P: DaemonPorts](ctx: Ctx[P], unit: String, error: LaunchError) -> String:
    """A launcher that failed: its unit stopped, and the words of the failure."""
    try:
        ctx.ports.launcher_port().stop(unit)
    except stop:
        return launch_failed(String(error), unit, Optional[String](String(stop)))
    return launch_failed(String(error), unit, Optional[String]())


def hook_step[
    P: DaemonPorts
](ctx: Ctx[P], exe: String, record: MaintenanceRecord, step: Step, params: String) raises String -> Outcome:
    """Runs the maintenance hook's `step` with the params file `params` as an additive step of `SELF_SERVICE`; raises the words of
    a launcher that failed (its unit stopped)."""
    if exe.byte_length() == 0:
        raise String(EXE_UNREADABLE)
    var unit = unit_of(String(SELF_SERVICE), step, record)
    var launcher = ctx.ports.launcher_port()
    try:
        launcher.stop(unit)
    except lost:
        raise String(lost)
    var hook_args = List[String]()
    hook_args.append(String(HOOK_SUBCOMMAND))
    var exit: StepExit
    try:
        exit = launcher.run_additive(
            AdditiveCall(
                String(SELF_SERVICE), String(step.name()), hook_args^, params, exe, unit, Bound.unbounded()
            )
        )
    except error:
        raise _stopped[P](ctx, unit, error)
    if exit.code and exit.code.value() == ExitOutcome.SUCCESS.code():
        return Outcome.ok()
    if exit.code and exit.code.value() == ExitOutcome.DEFERRED.code():
        return Outcome.deferred(ended(exit))
    return Outcome.failed(ended(exit))


def _outcome_of_service(exit: MaintenanceExit) -> Outcome:
    """How the end of a `drain` or `resume` reads as the record's outcome."""
    if exit.outcome == MaintenanceOutcome.succeeded():
        return Outcome.ok()
    if exit.outcome == MaintenanceOutcome.deferred():
        if exit.deadline_passed:
            return Outcome.deferred("the drain deadline passed: " + ended(exit.exit))
        return Outcome.deferred(ended(exit.exit))
    return Outcome.failed(ended(exit.exit))


def service_step[
    P: DaemonPorts
](
    ctx: Ctx[P],
    dir: String,
    record: MaintenanceRecord,
    service: ServiceName,
    step: MaintenanceStep,
    params: RunParams,
) raises String -> Outcome:
    """Runs `step` (drain or resume) of `service`, as its `current` release's manifest names it; `Outcome.ok()` when it names
    none."""
    var found = release_of[P](ctx, service)
    if not found:
        return Outcome.ok()
    var release = found.take()
    var word = release.manifest.hook.resume.copy()
    if step == MaintenanceStep.drain():
        word = release.manifest.hook.drain.copy()
    if not word:
        return Outcome.ok()
    var deadline = Optional[UInt64]()
    if step == MaintenanceStep.drain():
        if not params.params:
            raise params.error.copy()
        deadline = params.params.value().maintain().drain_deadline_secs.copy()
    var hook_params: Params
    try:
        hook_params = declared(release.manifest.params)
    except bad:
        raise String(bad)
    hook_params.insert(String(SERVICE_KEY), Scalar.text(service.as_str()))
    hook_params.insert(String(RUN_ID_KEY), Scalar.text(record.run_id.copy()))
    var bound = step.default_bound()
    if deadline:
        var secs = deadline.value()
        var at = sat_add_u64(ctx.maintenance.unix_secs(), secs)
        var told = Int64.max
        if at <= UInt64(Int64.max):
            told = Int64(at)
        hook_params.insert(String(DRAIN_DEADLINE_KEY), Scalar.integer(told))
        bound = Bound(False, secs)
        if secs == 0:
            bound = Bound(False, 1)
    var name = service.as_str() + ".params"
    try:
        write_atomic(dir, name, hook_params.to_toml().as_bytes(), WriteGate.never())
    except wrote:
        raise String(wrote)
    var unit = unit_of(service.as_str(), step.step(), record)
    var launcher = ctx.ports.launcher_port()
    try:
        launcher.stop(unit)
    except lost:
        raise String(lost)
    ref command = release.manifest.hook.command
    var hook = String()
    var hook_args = List[String]()
    if len(command) > 0:
        hook = command[0].copy()
        for i in range(1, len(command)):
            hook_args.append(command[i].copy())
    var executable: String
    try:
        executable = release.staged.check(hook)
    except unsafe:
        raise String(unsafe)
    var ran: MaintenanceExit
    try:
        ran = run_maintenance_step(
            launcher,
            ctx.ports.clock_port(),
            MaintenanceCall(
                service.as_str(), step, word.value(), hook_args^, join(dir, name), executable, unit, bound
            ),
        )
    except error:
        raise _stopped[P](ctx, unit, error)
    return _outcome_of_service(ran)


struct Release(Copyable, Movable):
    """The installed release of a service: its manifest and its sealed tree."""

    var manifest: Manifest
    var staged: Staged

    def __init__(out self, var manifest: Manifest, var staged: Staged):
        self.manifest = manifest^
        self.staged = staged^


def release_of[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises String -> Optional[Release]:
    """The release `current` names for `service`, checked against its seal; none when it has no `current`."""
    var package_dir = ctx.dirs.packages + "/" + service.as_str()
    var found = installed_release(package_dir, service, ctx.own_version)
    if not found:
        return Optional[Release]()
    var release = found.take()
    var tree = seal_of(release)
    if not tree.matches():
        raise release.dir + " is not the tree its seal names"
    return Optional[Release](Release(release.manifest.copy(), tree.staged.copy()))


def planned_services[P: DaemonPorts](ctx: Ctx[P]) raises String -> List[ServiceName]:
    """The services a new turn drains and puts back, in name order; a release that cannot be read raises `<service>: <why>`, but
    for an archive version whose manifest names neither step (`archive_version`): it is passed over, with a line in the log."""
    var planned = List[ServiceName]()
    var services: List[ServiceName]
    try:
        services = service_dirs(ctx.dirs.packages)
    except listing:
        raise String(listing)
    for i in range(len(services)):
        var service = services[i].copy()
        var release = Optional[Release]()
        try:
            release = release_of[P](ctx, service)
        except why:
            var dir = archive_version[P](ctx, service)
            if dir:
                ctx.log(
                    "maintenance: "
                    + service.as_str()
                    + " is not drained: "
                    + dir.value()
                    + " is an archive version, which holds no target.json and names no drain"
                )
                continue
            raise service.as_str() + ": " + why
        if (
            Bool(release)
            and Bool(release.value().manifest.hook.drain)
            and Bool(release.value().manifest.hook.resume)
        ):
            planned.append(service^)
    return planned^


def archive_version[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) -> Optional[String]:
    """The version directory `service`'s `current` names when it is an archive version whose manifest names no drain and no
    resume: a release from before `target.json` (a regular `manifest.toml` at its top and no `target.json`) whose `[hook]` table
    names neither. None for anything else: a manifest that cannot be read or parsed, or one that names a drain or a resume, is
    refused as any unreadable release is."""
    var package_dir = ctx.dirs.packages + "/" + service.as_str()
    var version = Optional[String]()
    try:
        var found = current_version(package_dir)
        if found:
            version = Optional[String](found.value().as_str())
    except:
        return Optional[String]()
    if not version:
        return Optional[String]()
    var dir = Layout.package(package_dir).version_path(version.value())
    try:
        if not is_archive(dir):
            return Optional[String]()
    except:
        return Optional[String]()
    var text: String
    try:
        text = read_text(join(dir, String(ARCHIVE_MANIFEST)))
    except:
        return Optional[String]()
    try:
        var table = parse_toml(text.as_bytes())
        if table.has("hook"):
            ref hook = table.get("hook")
            if hook.kind() == TomlKind.TABLE and (hook.has("drain") or hook.has("resume")):
                return Optional[String]()
    except:
        return Optional[String]()
    return Optional[String](dir^)
