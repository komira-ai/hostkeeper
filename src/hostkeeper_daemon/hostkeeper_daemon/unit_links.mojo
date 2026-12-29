# =============================================================================
# unit_links.mojo -- the start's repair of a unit link an earlier move left.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/unit_links.rs (docs/design/packages-native.md, section 10.6): a release that moved a
# service from its archive to its native package without taking away the archive's unit link left `<unit dir>/<unit>` a link into
# the service's package directory, which dangles once `current` names the native version and hides the package's unit of the same
# name, so systemd finds no unit at all.
#
# At its start, after the `activate` of its own package and its adoption and before the boot pass starts any unit, the daemon
# removes each link directly in the unit directory that points into the package directory of a service `placed.json` records with a
# native installer and whose target is gone, then reloads the service manager (`hostkeeper_placed.archive.remove_dangling_unit_links`),
# and says what it removed in one log line. A link pointing anywhere else, or whose target is there, is left as it is. A record that
# cannot be read, or a repair that fails, is the alert `ALERT_START`, and the start goes on.
#
# Deviations from the Rust: `Vec<PathBuf>` is a `List[String]` of full paths (`<unit dir>/<name>`, as `remove_dangling_unit_links`
# returns them), and the `BTreeSet` of native services is the sorted list `installed_services()` filtered by installer.
# =============================================================================

from hostkeeper_placed.archive import remove_dangling_unit_links
from hostkeeper_release.installer import Installer

from hostkeeper_daemon.alerts import ALERT_START
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.ports import DaemonPorts


def repair[P: DaemonPorts](ctx: Ctx[P]) -> List[String]:
    """The dangling unit links the start removed (the module's header); an empty list when there was none, or when the repair
    could not run, which is then an alert."""
    var placer = ctx.placer()
    var services: List[String]
    var recorded = List[Optional[String]]()
    try:
        var record = placer.store().load()
        services = record.installed_services()
        for i in range(len(services)):
            recorded.append(record.installer_of(services[i]))
    except error:
        ctx.alert(
            String(ALERT_START),
            "placed.json cannot be read, so no dangling unit link is removed: " + String(error),
        )
        return List[String]()
    var native = List[String]()
    for i in range(len(services)):
        if not recorded[i]:
            continue
        try:
            if Installer.parse(recorded[i].value()).is_native():
                native.append(services[i].copy())
        except:
            pass
    if len(native) == 0:
        return List[String]()
    try:
        var removed = remove_dangling_unit_links(placer, native)
        if len(removed) > 0:
            ctx.log(
                "level=info removed the dangling unit links an earlier move left, then reloaded the service manager: "
                + " ".join(removed)
            )
        return removed^
    except error:
        ctx.alert(String(ALERT_START), "the dangling unit links were not all removed: " + String(error))
        return List[String]()
