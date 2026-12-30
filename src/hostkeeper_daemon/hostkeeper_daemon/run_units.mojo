# =============================================================================
# run_units.mojo -- what the start does around the package manager's host: the stale `policy-rc.d`, and the run units.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/run_units.rs. At every start (boot or restart) the daemon removes the host root's
# `policy-rc.d` when it is byte-equal to the one hostkeeper writes (`clear_policy_rc_d`, before any package-manager call), and
# starts the run units of repository services (`start_run_units`): the units the tree of each apt service's `current` version gives
# no enablement link (`repository_enable.unlinked`), from the services whose update the start pass left idle or finished, hostkeeper's
# own package skipped, a version with no `target.json` or staged by another installer skipped, and a service whose hook names a
# `boot` step skipped (that step runs right after this one and decides which units run). `UnitControl.start_unit` on a unit already
# active changes nothing; a unit that cannot be started is an alert (`start_incomplete`, with the service and the unit), and the
# start goes on. Then the units of an archive version the start opened (`package_dirs`): the run units the archive enabled that are
# enabled still (`archive_enabled_units`), started again under the same rules, each one started recorded in the report.
#
# Deviations from the Rust:
#   * The four methods of `impl Daemon` are free functions over a `Ctx[P]` (the bodies only use `ctx`; `boot` calls them with
#     `daemon.ctx()`), and the `&mut BootReport` is `mut report`.
#   * `names.into_values()` is the list `service_dirs` returns (sorted); `unwrap_or_default` of an entry without a manifest is an
#     empty run list and no hook.
#   * `Ok(Some(entry))` of `target::read` is the `Optional` it returns; any error reads as "no units".
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_install.repository_enable import unlinked as _unlinked
from hostkeeper_install.repository_policy import POLICY_RC_D, clear_stale
from hostkeeper_install.repository_stage import TREE
from hostkeeper_placed.archive import archive_enabled_units
from hostkeeper_steps._sys import join

from hostkeeper_daemon.alerts import ALERT_START
from hostkeeper_daemon.boot_params import current_version
from hostkeeper_daemon.boot_types import BootReport, Outcome, Stage
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.installed import service_dirs
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.target import read as read_target

comptime APT = "apt"
"""The installer whose versions this start pass looks at."""


def clear_policy_rc_d[P: DaemonPorts](ctx: Ctx[P], mut report: BootReport):
    """Removes the stale `policy-rc.d` of the host's root, and records the stage. A failure is an alert, and the start goes on."""
    report.stages.append(Stage.CLEAR_POLICY_RC_D)
    try:
        if clear_stale(ctx.ports.repository_port().dirs.root):
            ctx.log(
                "level=info removed the stale "
                + String(POLICY_RC_D)
                + " that a killed run of the package manager left"
            )
    except error:
        ctx.alert(String(ALERT_START), "the stale policy-rc.d could not be removed: " + String(error))


def _free(report: BootReport, service: String) -> Bool:
    """Whether the start pass left the update of `service` idle or finished (or the report has no entry): its units may be
    started here."""
    var entry = report.services.get(service)
    if not entry:
        return True
    var kind = entry.value().outcome.kind
    return kind == Outcome.IDLE or kind == Outcome.FINISHED


def _start[P: DaemonPorts](ctx: Ctx[P], service: String, unit: String) -> Bool:
    """Starts `unit` of `service`; an alert, and `False`, when it cannot be started."""
    try:
        ctx.ports.units_port().start_unit(unit)
        return True
    except error:
        ctx.alert(
            String(ALERT_START),
            "service=" + service + " unit=" + unit + ": it could not be started: " + String(error),
        )
        return False


def start_run_units[P: DaemonPorts](ctx: Ctx[P], mut report: BootReport):
    """Starts the run units the tree of each apt service's `current` version gives no enablement link, and records the stage;
    then the units of the archive versions the start opened."""
    report.stages.append(Stage.START_RUN_UNITS)
    var names = List[ServiceName]()
    try:
        names = service_dirs(ctx.dirs.packages)
    except:
        pass
    for i in range(len(names)):
        var service = names[i].as_str()
        if not _free(report, service) or service == SELF_SERVICE:
            continue
        var units = unlinked_units(ctx, names[i])
        for j in range(len(units)):
            _ = _start(ctx, service, units[j])
    start_archive_units(ctx, report)


def start_archive_units[P: DaemonPorts](ctx: Ctx[P], mut report: BootReport):
    """Starts again the run units the archive enabled of each service whose archive version the start opened, and records each
    unit started in the report."""
    var opened = report.package_dirs.opened.copy()
    for i in range(len(opened)):
        var service = opened[i].copy()
        if not _free(report, service) or service == SELF_SERVICE:
            continue
        var units: List[String]
        try:
            units = archive_enabled_units(ctx.placer(), service)
        except error:
            ctx.alert(
                String(ALERT_START),
                "service="
                + service
                + ": the units its archive version enabled cannot be read, so none is started: "
                + String(error),
            )
            continue
        for j in range(len(units)):
            if _start(ctx, service, units[j]):
                report.archive_units_started.append(units[j].copy())


def unlinked_units[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) -> List[String]:
    """The run units of `service`'s `current` version that its tree gives no link; none when the version is not an apt one or
    cannot be read, or when its hook names a `boot` step."""
    var package_dir = join(ctx.dirs.packages, service.as_str())
    var version = String()
    try:
        var current = current_version(package_dir)
        if not current:
            return List[String]()
        version = current.value().as_str()
    except:
        return List[String]()
    var dir = join(package_dir, version)
    try:
        var found = read_target(dir)
        if not found:
            return List[String]()
        ref entry = found.value()
        if entry.installer != APT:
            return List[String]()
        var run = List[String]()
        if entry.manifest:
            ref manifest = entry.manifest.value()
            if manifest.hook and manifest.hook.value().boot:
                return List[String]()
            run = manifest.run.copy()
        return _unlinked(join(dir, TREE), run)
    except:
        return List[String]()
