# =============================================================================
# look_dnf.mojo -- the collector `dnf` of the maintenance look.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_dnf.rs: the collector `dnf` of the maintenance look: the updates dnf offers on a Red
# Hat family host, from two listings: `dnf updateinfo list --security -q` names the packages a security advisory covers, and
# `dnf check-update -q` lists every update (exit 100) or none (exit 0). Each listing is parsed by one function
# (`parse_dnf_security`, `parse_dnf_check_update`), pinned by fixtures; a line that function does not know is counted and never
# guessed at. check-update does not give the installed version, so a due item has no `from`.
#
# The lock: both listings take dnf's metadata lock, for which dnf itself waits with no bound; each is run with
# --setopt=exit_on_lock=True (`EXIT_ON_LOCK`), so that a held lock ends it at once with exit `LOCK_HELD` (200), and is run again
# until the lock is free, for at most the look's bound (`LockWait`).
#
# Deviations from the Rust:
#   * One tool, the program and the deadline with each call (the Rust `Launchctl` holds them); `DnfLockHeld` is the struct the
#     `LockWait` is given (the Rust passes the function `lock_held`, which is kept as well).
#   * `DNF_KERNELS` is a function.
#   * `Dnf::at_host` is `look_dnf_at_host`, over `ProcessToolRunner.in_c_locale()` (both listings are parsed).
#   * `SecurityListing.packages` is a byte-sorted unique list.
#   * The indent test of a line is ASCII space or tab, as the Rust `starts_with([' ', '\t'])`; `trim_end` and `split_whitespace`
#     are Unicode White_Space (texts.mojo).
# =============================================================================

from hostkeeper_install._text import lines

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section, linux_item
from hostkeeper_daemon_maintenance.collect_listing import LockHeld, LockWait, LockWaiter, SleepWaiter, host_lock_wait
from hostkeeper_daemon_maintenance.texts import (
    contains_name,
    name_set,
    rsplit_once,
    rsplitn3,
    sat_add_u32,
    split_whitespace,
    trim_end,
)
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner


comptime DNF: String = "/usr/bin/dnf"
"""The program that is run."""

comptime DNF_DEADLINE_SECS: UInt64 = 300
"""How long each listing is waited for."""

comptime EXIT_ON_LOCK: String = "--setopt=exit_on_lock=True"
"""Makes dnf exit `LOCK_HELD` at once when another holds its lock, where it would wait with no bound."""

comptime LOCK_HELD: Int = 200
"""What dnf exits with when another holds its lock and `EXIT_ON_LOCK` is set."""

comptime _UPDATES_AVAILABLE: Int = 100
"""What `dnf check-update` exits with when it lists updates."""

comptime _METADATA_CHECK: String = "Last metadata expiration check:"
"""The line dnf starts its listings with."""

comptime _OBSOLETING: String = "Obsoleting Packages"
"""The header of the list of packages an update obsoletes, which check-update ends with."""

comptime _SECURITY_NOTE: String = "Security: "
"""The note check-update writes before a list of security updates it cannot fetch."""

comptime _SECURITY_SUFFIX: String = "/Sec."
"""What the severity of a security advisory ends with in `updateinfo list`."""


def DNF_KERNELS() -> List[String]:
    """The packages that are a kernel: a newer one needs a reboot."""
    var out = List[String]()
    out.append("kernel")
    out.append("kernel-core")
    out.append("kernel-uek")
    out.append("kernel-uek-core")
    return out^


def _security_args() -> List[String]:
    var out = List[String]()
    out.append(EXIT_ON_LOCK)
    out.append("updateinfo")
    out.append("list")
    out.append("--security")
    out.append("-q")
    return out^


def _check_args() -> List[String]:
    var out = List[String]()
    out.append(EXIT_ON_LOCK)
    out.append("check-update")
    out.append("-q")
    return out^


def lock_held(code: Optional[Int], text: String) -> Bool:
    """Whether a dnf run found the lock held: it exited `LOCK_HELD`, which `EXIT_ON_LOCK` makes it do."""
    return Bool(code) and code.value() == LOCK_HELD


struct DnfLockHeld(LockHeld):
    """`lock_held` as the type a `LockWait` is given."""

    @staticmethod
    def held(code: Optional[Int], text: String) -> Bool:
        return lock_held(code, text)


struct SecurityListing(Copyable, Equatable, Movable, Writable):
    """The packages `dnf updateinfo list --security` names."""

    var packages: List[String]
    """The names of the packages a security advisory covers, without version or architecture; byte-sorted, each once."""
    var unparsed: UInt32
    """How many lines were not known."""

    def __init__(out self, var packages: List[String], unparsed: UInt32):
        self.packages = packages^
        self.unparsed = unparsed

    def __eq__(self, other: Self) -> Bool:
        return self.packages == other.packages and self.unparsed == other.unparsed

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("SecurityListing { packages: [")
        for i in range(len(self.packages)):
            if i > 0:
                writer.write(", ")
            writer.write(self.packages[i])
        writer.write("], unparsed: ", self.unparsed, " }")


struct DnfUpdate(Copyable, Equatable, Movable, Writable):
    """One update `dnf check-update` lists."""

    var name: String
    """The package's name, without its architecture."""
    var to: String
    """The version and release it would be updated to (`1:3.2.2-6.el9_5`)."""

    def __init__(out self, name: String, to: String):
        self.name = name.copy()
        self.to = to.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.to == other.to

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("DnfUpdate { name: ", self.name, ", to: ", self.to, " }")


struct UpdateListing(Copyable, Equatable, Movable, Writable):
    """What `dnf check-update` listed."""

    var updates: List[DnfUpdate]
    """The updates, in the order listed."""
    var unparsed: UInt32
    """How many lines were not known."""

    def __init__(out self, var updates: List[DnfUpdate], unparsed: UInt32):
        self.updates = updates^
        self.unparsed = unparsed

    def __eq__(self, other: Self) -> Bool:
        if self.unparsed != other.unparsed or len(self.updates) != len(other.updates):
            return False
        for i in range(len(self.updates)):
            if self.updates[i] != other.updates[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("UpdateListing { updates: [")
        for i in range(len(self.updates)):
            if i > 0:
                writer.write(", ")
            writer.write(self.updates[i])
        writer.write("], unparsed: ", self.unparsed, " }")


def _without_arch(text: String) -> Optional[String]:
    """`text` without its last `.` and what follows, when something is left."""
    var split = rsplit_once(text, ".")
    if not split or split.value()[0].byte_length() == 0:
        return None
    return Optional[String](split.value()[0].copy())


def _nevra_name(nevra: String) -> Optional[String]:
    """The name of `name-version-release.arch`, when it has that shape."""
    var bare = _without_arch(nevra)
    if not bare:
        return None
    var parts = rsplitn3(bare.value(), "-")
    if not parts or parts.value()[2].byte_length() == 0:
        return None
    return Optional[String](parts.value()[2].copy())


def parse_dnf_security(text: String) -> SecurityListing:
    """Reads `dnf updateinfo list --security -q`: rows `<advisory> <severity>/Sec. <name>-<version>-<release>.<arch>` give the
    name; the `Last metadata expiration check` line and blank lines are known and give nothing; any other line is counted and never
    guessed at."""
    var names = List[String]()
    var unparsed = UInt32(0)
    var all = lines(text)
    for i in range(len(all)):
        var fields = split_whitespace(all[i])
        if len(fields) == 0 or all[i].startswith(_METADATA_CHECK):
            continue
        var name = Optional[String]()
        if len(fields) == 3 and fields[1].endswith(_SECURITY_SUFFIX):
            name = _nevra_name(fields[2])
        if name:
            names.append(name.take())
        else:
            unparsed = sat_add_u32(unparsed, 1)
    return SecurityListing(name_set(names), unparsed)


def parse_dnf_check_update(text: String) -> UpdateListing:
    """Reads `dnf check-update -q`: rows `<name>.<arch> <version-release> <repo>` are the updates; a long name alone on its line,
    with the version and the repository on the next (indented) line, is one row; the `Obsoleting Packages` header and the indented
    lines under it, the `Last metadata expiration check` and `Security: ` lines and blank lines are known; any other line is
    counted and never guessed at."""
    var updates = List[DnfUpdate]()
    var unparsed = UInt32(0)
    var obsoleting = False
    # A name that was alone on its line, waiting for the line that holds its version.
    var waiting = Optional[String]()
    var all = lines(text)
    for i in range(len(all)):
        var line = all[i].copy()
        var fields = split_whitespace(line)
        var indented = line.startswith(" ") or line.startswith("\t")
        if waiting:
            var name = waiting.take()
            if indented and len(fields) == 2:
                updates.append(DnfUpdate(name, fields[0]))
                continue
            unparsed = sat_add_u32(unparsed, 1)
        if (
            len(fields) == 0
            or line.startswith(_METADATA_CHECK)
            or line.startswith(_SECURITY_NOTE)
            or (indented and obsoleting)
        ):
            continue
        if trim_end(line) == _OBSOLETING:
            obsoleting = True
            continue
        var name = Optional[String]()
        if not indented:
            name = _without_arch(fields[0])
        if name and len(fields) == 1:
            waiting = name^
        elif name and len(fields) == 3:
            updates.append(DnfUpdate(name.value(), fields[1]))
        else:
            unparsed = sat_add_u32(unparsed, 1)
    if waiting:
        unparsed = sat_add_u32(unparsed, 1)
    return UpdateListing(updates^, unparsed)


struct Dnf[T: ToolRunner, W: LockWaiter](Collector, Copyable, Movable):
    """The collector of the updates dnf offers."""

    var tool: Self.T
    var lock: LockWait[Self.W]

    def __init__(out self, var tool: Self.T, var lock: LockWait[Self.W]):
        """A collector running dnf through `tool`, waiting for a held lock as `lock` says."""
        self.tool = tool^
        self.lock = lock^

    def name(self) -> String:
        return "dnf"

    def collect(self, look: Look) raises String -> Section:
        var zero = List[Int]()
        zero.append(0)
        var either = List[Int]()
        either.append(0)
        either.append(_UPDATES_AVAILABLE)
        var advisories = self.lock.listing[Self.T, DnfLockHeld](
            self.tool, "dnf updateinfo list", DNF, _security_args(), zero, DNF_DEADLINE_SECS
        )
        var security = parse_dnf_security(advisories[1])
        var listed = self.lock.listing[Self.T, DnfLockHeld](
            self.tool, "dnf check-update", DNF, _check_args(), either, DNF_DEADLINE_SECS
        )
        var updates = parse_dnf_check_update(listed[1])
        var section = Section.empty()
        section.unparsed = sat_add_u32(security.unparsed, updates.unparsed)
        var kernels = DNF_KERNELS()
        for i in range(len(updates.updates)):
            ref update = updates.updates[i]
            var is_security = contains_name(security.packages, update.name)
            var kernel = contains_name(kernels, update.name)
            if look.due(update.name, is_security, kernel):
                section.due.append(linux_item(update.name, "", update.to, is_security, kernel))
        return section^


def look_dnf_at_host(lock_wait_secs: UInt64) -> Dnf[ProcessToolRunner, SleepWaiter]:
    """The collector of this host: `DNF`, each listing waited for `DNF_DEADLINE_SECS`, a held lock for at most
    `lock_wait_secs`."""
    return Dnf[ProcessToolRunner, SleepWaiter](ProcessToolRunner.in_c_locale(), host_lock_wait(lock_wait_secs))
