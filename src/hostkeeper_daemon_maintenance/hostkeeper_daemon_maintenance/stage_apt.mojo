# =============================================================================
# stage_apt.mojo -- apt's part of the stage: refresh, simulate, estimate the archives, download them and install nothing.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux/apt.rs lines 1-119 (less its tests). On a Debian or Ubuntu host:
#   1. `apt-get update -qq` refreshes the index (it takes the lists' lock);
#   2. `apt-get --simulate -qq dist-upgrade` names what an upgrade would install, read by the look's parser (`parse_apt_simulation`);
#      the packages the scope makes due are kept (`AptUpdate.is_due`: the installed security updates and kernels, or all), hostkeeper's own never;
#   3. `apt-get --print-uris -qq install --only-upgrade <packages>` lists each archive still to download with its size, apt's own
#      estimate (it takes no lock);
#   4. `apt-get --download-only -y -qq -o Dpkg::Options::=--force-confold install --only-upgrade <packages>` downloads them into
#      /var/cache/apt/archives and installs nothing.
# hostkeeper's own packages are never named. No variable is set: `--download-only` runs no package script. apt-get's own lock timeout is
# not used: a held lock is waited for by the stage (`Calls`).
#
# Deviations from the Rust: the const argument arrays are the private functions `_update`, `_simulate`, `_print_uris`, `_download`;
# `busy` is `Busy.apt()`; `plan` is generic over the programs and the waiter; `due_packages` is public (a test calls it).
# =============================================================================

from hostkeeper_install._text import trim

from hostkeeper_daemon_maintenance.collect import Look
from hostkeeper_daemon_maintenance.collect_listing import LockWaiter
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.look_apt import parse_apt_simulation
from hostkeeper_daemon_maintenance.stage_calls import (
    Busy,
    Calls,
    Download,
    LISTING_DEADLINE_SECS,
    REASON_LISTING_FAILED,
    arguments,
    listing_failed,
)
from hostkeeper_daemon_maintenance.stage_programs import Programs
from hostkeeper_daemon_maintenance.texts import parse_u64, split_once, split_whitespace, strip_prefix

comptime ARCHIVES: String = "/var/cache/apt/archives"
"""Where apt-get downloads."""


def _update() -> List[String]:
    var out = List[String]()
    out.append("update")
    out.append("-qq")
    return out^


def _simulate() -> List[String]:
    var out = List[String]()
    out.append("--simulate")
    out.append("-qq")
    out.append("dist-upgrade")
    return out^


def _print_uris() -> List[String]:
    var out = List[String]()
    out.append("--print-uris")
    out.append("-qq")
    out.append("install")
    out.append("--only-upgrade")
    return out^


def _download() -> List[String]:
    var out = List[String]()
    out.append("--download-only")
    out.append("-y")
    out.append("-qq")
    out.append("-o")
    out.append("Dpkg::Options::=--force-confold")
    out.append("install")
    out.append("--only-upgrade")
    return out^


def _accepted() -> List[Int]:
    var out = List[Int]()
    out.append(0)
    return out^


def _joined(lines: List[String]) -> String:
    var out = String()
    for i in range(len(lines)):
        if i > 0:
            out += "\n"
        out += lines[i]
    return out^


def plan[P: Programs, W: LockWaiter](calls: Calls[P, W], look: Look) raises KindError -> Optional[Download]:
    """What apt will download for `look`, or none when nothing is due or every archive is already downloaded."""
    _ = calls.command("apt-get update", _update(), Busy.apt(), REASON_LISTING_FAILED, LISTING_DEADLINE_SECS)
    var simulated = calls.listing("apt-get dist-upgrade simulation", _simulate(), Busy.never(), _accepted())
    var packages = due_packages(_joined(simulated[1]), look)
    if len(packages) == 0:
        return None
    var uris = calls.listing("apt-get --print-uris", arguments(_print_uris(), packages), Busy.never(), _accepted())
    var bytes = download_bytes(uris[1])
    if not bytes:
        raise listing_failed("apt-get --print-uris wrote a line that is not an archive")
    if bytes.value() == 0:
        return None
    return Optional[Download](
        Download(ARCHIVES, bytes.value(), "apt-get --download-only", arguments(_download(), packages))
    )


def due_packages(text: String, look: Look) -> List[String]:
    """The packages of the simulation `text` that `look` makes due, each once, in its order."""
    var parsed = parse_apt_simulation(text)
    var packages = List[String]()
    for i in range(len(parsed.updates)):
        ref update = parsed.updates[i]
        if not update.is_due(look):
            continue
        var seen = False
        for j in range(len(packages)):
            if packages[j] == update.package:
                seen = True
        if not seen:
            packages.append(update.package.copy())
    return packages^


def download_bytes(lines: List[String]) -> Optional[UInt64]:
    """The bytes of the archives `apt-get --print-uris` listed, one per line (`'<uri>' <file> <size> <hash>`), blank lines passed
    over; none when a line is not of that shape or the sum is more than `UInt64` holds."""
    var sum: UInt64 = 0
    for i in range(len(lines)):
        var line = trim(lines[i])
        if line.byte_length() == 0:
            continue
        var size = _archive_size(line)
        if not size:
            return None
        if sum > UInt64.MAX - size.value():
            return None
        sum += size.value()
    return Optional[UInt64](sum)


def _archive_size(line: String) -> Optional[UInt64]:
    """The size of one `--print-uris` line."""
    var unquoted = strip_prefix(line, "'")
    if not unquoted:
        return None
    var halves = split_once(unquoted.value(), "' ")
    if not halves:
        return None
    var fields = split_whitespace(halves.value()[1])
    if len(fields) < 2:
        return None
    return parse_u64(fields[1])
