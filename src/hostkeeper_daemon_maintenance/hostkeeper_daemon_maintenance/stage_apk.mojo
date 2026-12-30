# =============================================================================
# stage_apk.mojo -- apk's part of the stage: refresh, list, estimate with `apk info --size`, fetch into hostkeeper's staging directory, install nothing.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux/apk.rs lines 1-132 (less its tests). On an Alpine host:
#   1. `apk update -q` refreshes the index (it takes apk's database lock);
#   2. `apk version -l <` lists the installed packages that have a newer version, read by the look's parser (`parse_apk_version`); the
#      packages the scope makes due are kept (`Look.due`: apk has no security origin, so under security only a kernel is, and hostkeeper's own never are);
#   3. `apk info --size <packages>` prints apk's size of each version it knows of those packages (`<name>-<version> installed size:`, then
#      `<n> <unit>`); a package's estimate is the larger of its installed and its new version's, the unpacked size, which is more than the archive;
#   4. `apk fetch --quiet --output /var/cache/hostkeeper/maintenance/apk <packages>` downloads the new versions into hostkeeper's own staging
#      directory, and installs nothing.
# hostkeeper's own packages are never named; the pin that keeps them where they are during the upgrade is the apply's (the stage changes
# nothing apk reads). A held lock (`Unable to lock database`) is waited for by the stage (`Calls`).
#
# Deviations from the Rust: the const argument arrays are private functions; `busy` is `Busy.apk()`; the sizes are a `Dict[String, UInt64]` (S6);
# `parse_apk_sizes` and `parse_apk_size` are public (tests call them).
# =============================================================================

from hostkeeper_install._text import trim

from hostkeeper_daemon_maintenance.collect import Look
from hostkeeper_daemon_maintenance.collect_listing import LockWaiter
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.look_apk import APK_KERNELS, ApkUpdate, parse_apk_version
from hostkeeper_daemon_maintenance.stage_calls import (
    Busy,
    Calls,
    Download,
    LISTING_DEADLINE_SECS,
    REASON_LISTING_FAILED,
    arguments,
    listing_failed,
    scaled,
)
from hostkeeper_daemon_maintenance.stage_programs import Programs
from hostkeeper_daemon_maintenance.texts import parse_u64, split_once, strip_suffix

comptime STAGE_DIR: String = "/var/cache/hostkeeper/maintenance/apk"
"""Where `apk fetch` downloads."""
comptime _SIZE_HEADER: String = " installed size:"


def _update() -> List[String]:
    var out = List[String]()
    out.append("update")
    out.append("-q")
    return out^


def _version() -> List[String]:
    var out = List[String]()
    out.append("version")
    out.append("-l")
    out.append("<")
    return out^


def _info() -> List[String]:
    var out = List[String]()
    out.append("info")
    out.append("--size")
    return out^


def _fetch() -> List[String]:
    var out = List[String]()
    out.append("fetch")
    out.append("--quiet")
    out.append("--output")
    out.append(String(STAGE_DIR))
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


def _is_kernel(name: String) -> Bool:
    var kernels = APK_KERNELS()
    for i in range(len(kernels)):
        if kernels[i] == name:
            return True
    return False


def plan[P: Programs, W: LockWaiter](calls: Calls[P, W], look: Look) raises KindError -> Optional[Download]:
    """What apk will download for `look`, or none when nothing is due."""
    _ = calls.command("apk update", _update(), Busy.apk(), REASON_LISTING_FAILED, LISTING_DEADLINE_SECS)
    var listed = calls.listing("apk version", _version(), Busy.never(), _accepted())
    var parsed = parse_apk_version(_joined(listed[1]))
    var updates = List[ApkUpdate]()
    var names = List[String]()
    for i in range(len(parsed.updates)):
        ref update = parsed.updates[i]
        if look.due(update.name, False, _is_kernel(update.name)):
            updates.append(update.copy())
            names.append(update.name.copy())
    if len(updates) == 0:
        return None
    var info = calls.listing("apk info --size", arguments(_info(), names), Busy.never(), _accepted())
    var found = parse_apk_sizes(info[1])
    if not found:
        raise listing_failed("apk info --size wrote a line it does not know")
    var sizes = found.take()
    var bytes: UInt64 = 0
    for i in range(len(updates)):
        ref update = updates[i]
        var largest = Optional[UInt64]()
        var keys = List[String]()
        keys.append(update.name + "-" + update.from_)
        keys.append(update.name + "-" + update.to)
        for k in range(len(keys)):
            var found_size = sizes.get(keys[k])
            if found_size:
                var size = found_size.value()
                if not largest or size > largest.value():
                    largest = Optional[UInt64](size)
        if not largest:
            raise listing_failed("apk info --size gave no size of " + update.name)
        var room = UInt64.MAX - bytes
        bytes = UInt64.MAX if largest.value() > room else bytes + largest.value()
    return Optional[Download](Download(STAGE_DIR, bytes, "apk fetch", arguments(_fetch(), names)))


def parse_apk_sizes(lines: List[String]) -> Optional[Dict[String, UInt64]]:
    """The sizes `apk info --size` printed, by `<name>-<version>`: each header `<name>-<version> installed size:` followed by its size
    line, blank lines passed over; none when a line is neither, or a header has no size after it."""
    var sizes = Dict[String, UInt64]()
    var header = Optional[String]()
    for i in range(len(lines)):
        var line = trim(lines[i])
        if line.byte_length() == 0:
            continue
        var package = strip_suffix(line, _SIZE_HEADER)
        if not header and package:
            header = Optional[String](package.value())
        elif header and not package:
            var size = parse_apk_size(line)
            if not size:
                return None
            sizes[header.value()] = size.value()
            header = None
        else:
            return None
    if header:
        return None
    return Optional[Dict[String, UInt64]](sizes^)


def parse_apk_size(text: String) -> Optional[UInt64]:
    """A size as apk prints it: a whole number, then `B` or a power of 1024 (`KiB`, `MiB`, `GiB`, `TiB`). apk rounds down, so a size
    in a unit larger than a byte is taken one unit up."""
    var parts = split_once(text, " ")
    if not parts:
        return None
    var word = trim(parts.value()[1])
    var power: Int
    var rounded: UInt64
    if word == "B":
        power = 0
        rounded = 0
    elif word == "KiB":
        power = 1
        rounded = 1
    elif word == "MiB":
        power = 2
        rounded = 1
    elif word == "GiB":
        power = 3
        rounded = 1
    elif word == "TiB":
        power = 4
        rounded = 1
    else:
        return None
    var whole = parse_u64(parts.value()[0])
    if not whole:
        return None
    if whole.value() > UInt64.MAX - rounded:
        return None
    var factor: UInt64 = 1
    for _ in range(power):
        factor *= 1024
    return scaled(String(whole.value() + rounded), factor)
