# =============================================================================
# stage_dnf.mojo -- dnf's part of the stage: estimate with --assumeno, download with --downloadonly, install nothing.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux/dnf.rs lines 1-99 (less its tests). On a Red Hat family host (dnf 4):
#   1. `dnf upgrade --assumeno <options>` resolves the upgrade and prints dnf's own estimate, `Total download size: <size>`, then answers no
#      and exits 1 ("Operation aborted."); with nothing to upgrade it exits 0 and prints no total;
#   2. `dnf upgrade --downloadonly -y -q <options>` downloads into dnf's cache (/var/cache/dnf) and installs nothing.
# The options are the same for both: `--setopt=exit_on_lock=True`, so a held lock ends the run with exit 200 at once and the stage waits for
# it (`Calls`) instead of dnf waiting with no bound; `--security` under the scope security; and `--exclude=<name>` for each of hostkeeper's own
# packages, which dnf cannot hold.
#
# Deviations from the Rust: the const argument arrays are private functions; `busy` is `Busy.dnf()`; `parse_size` is public (a test calls it).
# =============================================================================

from hostkeeper_install._text import trim

from hostkeeper_daemon_maintenance.collect import Look
from hostkeeper_daemon_maintenance.collect_listing import LockWaiter
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_dnf import EXIT_ON_LOCK
from hostkeeper_daemon_maintenance.stage_calls import Busy, Calls, Download, arguments, listing_failed, scaled
from hostkeeper_daemon_maintenance.stage_programs import Programs
from hostkeeper_daemon_maintenance.texts import split_once, strip_prefix

comptime CACHE: String = "/var/cache/dnf"
"""Where dnf keeps what it downloads."""
comptime ABORTED: Int = 1
"""What `--assumeno` exits with once it has printed the transaction."""
comptime _TOTAL: String = "Total download size:"


def _estimate() -> List[String]:
    var out = List[String]()
    out.append("upgrade")
    out.append("--assumeno")
    return out^


def _download() -> List[String]:
    var out = List[String]()
    out.append("upgrade")
    out.append("--downloadonly")
    out.append("-y")
    out.append("-q")
    return out^


def _options(look: Look) -> List[String]:
    """The options of both runs under `look`."""
    var options = List[String]()
    options.append(String(EXIT_ON_LOCK))
    if look.scope == LinuxScope(LinuxScope.SECURITY):
        options.append("--security")
    for i in range(len(look.own_packages)):
        options.append("--exclude=" + look.own_packages[i])
    return options^


def plan[P: Programs, W: LockWaiter](calls: Calls[P, W], look: Look) raises KindError -> Optional[Download]:
    """What dnf will download for `look`, or none when there is nothing to upgrade or nothing left to download."""
    var options = _options(look)
    var what = String("dnf upgrade --assumeno")
    var codes = List[Int]()
    codes.append(0)
    codes.append(ABORTED)
    var found = calls.listing(what, arguments(_estimate(), options), Busy.dnf(), codes)
    var code = found[0]
    var total = Optional[String]()
    for i in range(len(found[1])):
        var rest = strip_prefix(trim(found[1][i]), _TOTAL)
        if rest:
            total = Optional[String](trim(rest.value()))
            break
    var bytes: UInt64
    if total:
        var size = parse_size(total.value())
        if not size:
            raise listing_failed(what + " printed a size it does not know")
        bytes = size.value()
    elif code == 0:
        return None
    else:
        raise listing_failed(what + " exited " + String(code) + " and printed no download size")
    if bytes == 0:
        return None
    return Optional[Download](Download(CACHE, bytes, "dnf upgrade --downloadonly", arguments(_download(), options)))


def parse_size(text: String) -> Optional[UInt64]:
    """A size as dnf prints it: a number, then nothing for bytes or ` k`, ` M`, ` G`, ` T` for a power of 1024; rounded up to a byte."""
    var number = text.copy()
    var unit = String()
    var parts = split_once(text, " ")
    if parts:
        number = parts.value()[0].copy()
        unit = parts.value()[1].copy()
    var word = trim(unit)
    var power: Int
    if word == "":
        power = 0
    elif word == "k":
        power = 1
    elif word == "M":
        power = 2
    elif word == "G":
        power = 3
    elif word == "T":
        power = 4
    else:
        return None
    var factor: UInt64 = 1
    for _ in range(power):
        factor *= 1024
    return scaled(number, factor)
