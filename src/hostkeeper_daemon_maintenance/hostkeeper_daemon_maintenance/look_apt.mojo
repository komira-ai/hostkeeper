# =============================================================================
# look_apt.mojo -- the `apt` collector of the maintenance look.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_apt.rs: the `apt` collector of the maintenance look
# (docs/design/maintenance-updates.md section 1): on a Debian or Ubuntu host, which package updates are due, from a refreshed index
# and a simulated `dist-upgrade`. Nothing is installed. A package held back is not in the simulation's `Inst` lines, so it is never
# due. Under the scope security a package not yet installed is never due either (`AptUpdate.is_due`).
#
# The lock: `apt-get update` takes the lock of /var/lib/apt/lists; when another `apt-get` holds it, the update is run again until it
# is free, for at most the look's bound (`LockWait`); `DPkg::Lock::Timeout` is not passed (apt 2.4, 2.6 and 2.8 wait with it for the
# dpkg lock alone). The simulation takes no lock.
#
# Deviations from the Rust:
#   * One tool, and the program and the deadline with each call (the Rust holds two `Launchctl`s, one per step).
#   * `LockHeld` is the struct `AptLockHeld` (the Rust passes the function `lock_held`, which is kept as well).
#   * `Apt::at_host(secs)` is `look_apt_at_host(secs)`, over `ProcessToolRunner.in_c_locale()` (the simulation is parsed).
#   * The needles of a held lock are `hostkeeper_install.apt_parse.BUSY()`.
#   * `AptUpdate.is_due` is public (the stage and the upgrader call it).
# =============================================================================

from hostkeeper_install._text import lines
from hostkeeper_install.apt_parse import BUSY
from hostkeeper_proto.agent_maintenance import DueItem

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section, linux_item
from hostkeeper_daemon_maintenance.collect_listing import LockHeld, LockWait, LockWaiter, SleepWaiter, host_lock_wait, listing
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.texts import (
    rsplit_once,
    sat_add_u32,
    split_once,
    starts_with_whitespace,
    strip_prefix,
    strip_suffix,
)
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner


comptime APT_GET: String = "/usr/bin/apt-get"
"""The program that refreshes the index and simulates the upgrade."""

comptime UPDATE_DEADLINE_SECS: UInt64 = 600
"""How long `apt-get update` may take: it fetches the index of every source."""

comptime SIMULATE_DEADLINE_SECS: UInt64 = 300
"""How long the simulation may take."""

comptime _SUMMARY_SHAPE: String = " upgraded,  newly installed,  to remove and  not upgraded."
"""The line `apt-get` ends its simulation with, its counts replaced by nothing."""


def _update_args() -> List[String]:
    var out = List[String]()
    out.append("update")
    out.append("-qq")
    return out^


def _simulate_args() -> List[String]:
    var out = List[String]()
    out.append("--simulate")
    out.append("-qq")
    out.append("dist-upgrade")
    return out^


def _progress() -> List[String]:
    """The progress lines of `apt-get` that carry no update (each may end with ` Done`)."""
    var out = List[String]()
    out.append("Reading package lists...")
    out.append("Building dependency tree...")
    out.append("Reading state information...")
    out.append("Calculating upgrade...")
    return out^


def _accepted() -> List[Int]:
    var out = List[Int]()
    out.append(0)
    return out^


def lock_held(code: Optional[Int], text: String) -> Bool:
    """Whether an `apt-get` run that did not exit 0 found a lock held: it says so in one of the forms the repository installer
    reads (`BUSY`: `Could not get lock`, `Unable to acquire the dpkg frontend lock`, a lock that `is` or `was locked by another
    process`)."""
    if code and code.value() == 0:
        return False
    var needles = BUSY()
    for i in range(len(needles)):
        if text.find(needles[i]).or_else(-1) >= 0:
            return True
    return False


struct AptLockHeld(LockHeld):
    """`lock_held` as the type a `LockWait` is given."""

    @staticmethod
    def held(code: Optional[Int], text: String) -> Bool:
        return lock_held(code, text)


struct AptUpdate(Copyable, Equatable, Movable, Writable):
    """One package the simulation installs."""

    var package: String
    """The package's name, as `apt-get` prints it (with `:arch` for a foreign architecture)."""
    var from_: String
    """The installed version; empty for a package not yet installed."""
    var to: String
    """The version the upgrade installs."""
    var security: Bool
    """Whether one of the origins of the new version is a security archive."""
    var kernel: Bool
    """Whether it is a kernel image (`linux-image-`), which needs a reboot."""

    def __init__(out self, package: String, from_: String, to: String, security: Bool, kernel: Bool):
        self.package = package.copy()
        self.from_ = from_.copy()
        self.to = to.copy()
        self.security = security
        self.kernel = kernel

    def is_due(self, look: Look) -> Bool:
        """Whether this update is due under `look`, the one rule of the look, the stage, the install and the check after it:
        never for a package of hostkeeper's own; under `LinuxScope.ALL` (`dist-upgrade`) always; under `LinuxScope SECURITY` when
        it is a security update or a kernel image and the package is installed (`from_` is not empty). That scope's install is
        `apt-get install --only-upgrade`, which installs no package by its own name that is not installed yet, so a new package
        is not due under it: it comes in only as a dependency of an installed package the install upgrades."""
        var installed_or_all = self.from_.byte_length() > 0 or look.scope == LinuxScope(LinuxScope.ALL)
        return installed_or_all and look.due(self.package, self.security, self.kernel)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.package == other.package
            and self.from_ == other.from_
            and self.to == other.to
            and self.security == other.security
            and self.kernel == other.kernel
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "AptUpdate { package: ", self.package, ", from: ", self.from_, ", to: ", self.to, ", security: ", self.security,
            ", kernel: ", self.kernel, " }",
        )


struct AptListing(Copyable, Equatable, Movable, Writable):
    """What `parse_apt_simulation` read."""

    var updates: List[AptUpdate]
    """The packages the simulation installs, in its order."""
    var unparsed: UInt32
    """How many lines it did not know."""

    def __init__(out self, var updates: List[AptUpdate], unparsed: UInt32):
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
        writer.write("AptListing { updates: [")
        for i in range(len(self.updates)):
            if i > 0:
                writer.write(", ")
            writer.write(self.updates[i])
        writer.write("], unparsed: ", self.unparsed, " }")


struct Apt[T: ToolRunner, W: LockWaiter](Collector, Copyable, Movable):
    """The collector `apt`."""

    var tool: Self.T
    var lock: LockWait[Self.W]

    def __init__(out self, var tool: Self.T, var lock: LockWait[Self.W]):
        """A collector running `apt-get` through `tool`, waiting for a held lock as `lock` says."""
        self.tool = tool^
        self.lock = lock^

    def name(self) -> String:
        return "apt"

    def collect(self, look: Look) raises String -> Section:
        _ = self.lock.listing[Self.T, AptLockHeld](
            self.tool, "apt-get update", APT_GET, _update_args(), _accepted(), UPDATE_DEADLINE_SECS
        )
        var found = listing(
            self.tool, "apt-get dist-upgrade simulation", APT_GET, _simulate_args(), _accepted(), SIMULATE_DEADLINE_SECS
        )
        var parsed = parse_apt_simulation(found[1])
        var section = Section.empty()
        for i in range(len(parsed.updates)):
            ref update = parsed.updates[i]
            if update.is_due(look):
                section.due.append(linux_item(update.package, update.from_, update.to, update.security, update.kernel))
        section.unparsed = parsed.unparsed
        return section^


def look_apt_at_host(lock_wait_secs: UInt64) -> Apt[ProcessToolRunner, SleepWaiter]:
    """The collector of this host: `APT_GET` as root, each index refresh bounded at 600 seconds, a held lock waited for at most
    `lock_wait_secs`, and the simulation bounded at 300 seconds."""
    return Apt[ProcessToolRunner, SleepWaiter](ProcessToolRunner.in_c_locale(), host_lock_wait(lock_wait_secs))


def parse_apt_simulation(text: String) -> AptListing:
    """Reads what `apt-get --simulate dist-upgrade` wrote: its `Inst` lines are the updates; `Conf`, `Remv` and `Purg` lines,
    indented lines, blank lines, progress lines, the lists headed `The following ...:`, the summary and the simulation note are
    known and give nothing; any other line, and an `Inst` line of another shape, is counted and never guessed at."""
    var updates = List[AptUpdate]()
    var unparsed = UInt32(0)
    var all = lines(text)
    for i in range(len(all)):
        var rest = strip_prefix(all[i], "Inst ")
        if rest:
            var update = _parse_inst(rest.value())
            if update:
                updates.append(update.take())
            else:
                unparsed = sat_add_u32(unparsed, 1)
        elif not _is_known(all[i]):
            unparsed = sat_add_u32(unparsed, 1)
    return AptListing(updates^, unparsed)


def _parse_inst(rest: String) -> Optional[AptUpdate]:
    """`name [old] (new origin, origin [arch])`, the old version absent for a new package."""
    var first = split_once(rest, " ")
    if not first:
        return None
    var package = first.value()[0].copy()
    var tail = first.value()[1].copy()
    var from_ = String()
    var after = strip_prefix(tail, "[")
    if after:
        var old = split_once(after.value(), "] ")
        if not old:
            return None
        from_ = old.value()[0].copy()
        tail = old.value()[1].copy()
    var opened = strip_prefix(tail, "(")
    if not opened:
        return None
    var inner = strip_suffix(opened.value(), ")")
    if not inner:
        return None
    var versioned = split_once(inner.value(), " ")
    if not versioned:
        return None
    var to = versioned.value()[0].copy()
    var closed = strip_suffix(versioned.value()[1], "]")
    if not closed:
        return None
    var origins = rsplit_once(closed.value(), " [")
    if not origins:
        return None
    var security = False
    var each = origins.value()[0].split(", ")
    for i in range(len(each)):
        if _is_security(String(each[i])):
            security = True
    return Optional[AptUpdate](AptUpdate(package, from_, to, security, package.startswith("linux-image-")))


def _is_security(origin: String) -> Bool:
    """Whether an origin (`Ubuntu:24.04/noble-security`, `Debian-Security:12/stable-security`) is a security archive: its suite,
    after the first `/`, ends with `-security`, or its label, before the first `:`, is `Debian-Security`."""
    var label = origin.copy()
    var colon = split_once(origin, ":")
    if colon:
        label = colon.value()[0].copy()
    if label == "Debian-Security":
        return True
    var suite = split_once(origin, "/")
    return Bool(suite) and suite.value()[1].endswith("-security")


def _is_known(line: String) -> Bool:
    """Whether `line` is one `apt-get` writes that holds no `Inst` update."""
    if line.byte_length() == 0 or starts_with_whitespace(line):
        return True
    if line.startswith("Conf ") or line.startswith("Remv ") or line.startswith("Purg "):
        return True
    if line == "NOTE: This is only a simulation!":
        return True
    if line.startswith("The following ") and line.endswith(":"):
        return True
    var bare = line.copy()
    var done = strip_suffix(line, " Done")
    if done:
        bare = done.value()
    var progress = _progress()
    for i in range(len(progress)):
        if progress[i] == bare:
            return True
    return _is_summary(line)


def _is_summary(line: String) -> Bool:
    """`N upgraded, N newly installed, N to remove and N not upgraded.`: the line without its ASCII digits is the shape."""
    var shape = _SUMMARY_SHAPE.as_bytes()
    var at = 0
    for b in line.as_bytes():
        if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
            continue
        if at >= len(shape) or shape[at] != b:
            return False
        at += 1
    return at == len(shape)
