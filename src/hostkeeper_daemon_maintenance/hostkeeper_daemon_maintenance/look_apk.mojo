# =============================================================================
# look_apk.mojo -- the collector `apk` of the maintenance look.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_apk.rs: the collector `apk` of the maintenance look: the updates apk offers on an
# Alpine host. It refreshes the package index (`apk update -q`), then lists the installed packages that have a newer version
# (`apk version -l <`), parsed by `parse_apk_version` and pinned by a fixture; a line the parser does not know is counted and never
# guessed at. apk has no security origin: no update is a security update, so under the security scope only a kernel is due.
#
# The lock: the refresh takes apk's database lock; when another apk holds it, the refresh fails at once (`Unable to lock database`,
# `LOCKED`) and is run again until the lock is free, for at most the look's bound (`LockWait`), as the dnf and apt collectors wait.
# The listing takes no lock.
#
# Deviations from the Rust:
#   * One tool, the program and the deadline with each call (the Rust `Launchctl` holds them); `ApkLockHeld` is the struct the
#     `LockWait` is given (the Rust passes the function `lock_held`, which is kept as well).
#   * `APK_KERNELS` is a function.
#   * `Apk::at_host` is `look_apk_at_host`, over `ProcessToolRunner.in_c_locale()` (the listing is parsed).
# =============================================================================

from hostkeeper_install._text import lines

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section, linux_item
from hostkeeper_daemon_maintenance.collect_listing import LockHeld, LockWait, LockWaiter, SleepWaiter, host_lock_wait
from hostkeeper_daemon_maintenance.texts import contains_name, rsplitn3, sat_add_u32, split_whitespace
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner


comptime APK: String = "/sbin/apk"
"""The program that is run."""

comptime APK_REFRESH_DEADLINE_SECS: UInt64 = 600
"""How long the index refresh is waited for."""

comptime APK_LIST_DEADLINE_SECS: UInt64 = 300
"""How long the listing is waited for."""

comptime LOCKED: String = "Unable to lock database"
"""What apk says when another holds its database lock."""


def APK_KERNELS() -> List[String]:
    """The packages that are a kernel: a newer one needs a reboot."""
    var out = List[String]()
    out.append("linux-lts")
    out.append("linux-virt")
    out.append("linux-edge")
    out.append("linux-stable")
    out.append("linux-rpi")
    return out^


def _refresh_args() -> List[String]:
    var out = List[String]()
    out.append("update")
    out.append("-q")
    return out^


def _version_args() -> List[String]:
    var out = List[String]()
    out.append("version")
    out.append("-l")
    out.append("<")
    return out^


def _accepted() -> List[Int]:
    var out = List[Int]()
    out.append(0)
    return out^


struct ApkUpdate(Copyable, Equatable, Movable, Writable):
    """One update `apk version -l <` lists."""

    var name: String
    """The package's name."""
    var from_: String
    """The installed version and release (`1.36.1-r29`)."""
    var to: String
    """The version and release it would be updated to."""

    def __init__(out self, name: String, from_: String, to: String):
        self.name = name.copy()
        self.from_ = from_.copy()
        self.to = to.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.from_ == other.from_ and self.to == other.to

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("ApkUpdate { name: ", self.name, ", from: ", self.from_, ", to: ", self.to, " }")


struct ApkListing(Copyable, Equatable, Movable, Writable):
    """What `apk version -l <` listed."""

    var updates: List[ApkUpdate]
    """The updates, in the order listed."""
    var unparsed: UInt32
    """How many lines were not known."""

    def __init__(out self, var updates: List[ApkUpdate], unparsed: UInt32):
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
        writer.write("ApkListing { updates: [")
        for i in range(len(self.updates)):
            if i > 0:
                writer.write(", ")
            writer.write(self.updates[i])
        writer.write("], unparsed: ", self.unparsed, " }")


def _split_package(package: String) -> Optional[Tuple[String, String]]:
    """`name-version-rN` as the name and `version-rN`, or none when it has not that shape."""
    var parts = rsplitn3(package, "-")
    if not parts or parts.value()[2].byte_length() == 0:
        return None
    return Optional[Tuple[String, String]](
        (parts.value()[2].copy(), parts.value()[1] + "-" + parts.value()[0])
    )


def parse_apk_version(text: String) -> ApkListing:
    """What `apk version -l <` wrote: the header line (`Installed:` and `Available:`), blank lines and rows
    `<name>-<version>-r<n> < <new version>` are known; anything else is counted."""
    var updates = List[ApkUpdate]()
    var unparsed = UInt32(0)
    var all = lines(text)
    for i in range(len(all)):
        var fields = split_whitespace(all[i])
        if len(fields) == 0 or (len(fields) == 2 and fields[0] == "Installed:" and fields[1] == "Available:"):
            continue
        var row = Optional[Tuple[String, String]]()
        if len(fields) == 3 and fields[1] == "<":
            row = _split_package(fields[0])
        if row:
            updates.append(ApkUpdate(row.value()[0], row.value()[1], fields[2]))
        else:
            unparsed = sat_add_u32(unparsed, 1)
    return ApkListing(updates^, unparsed)


def lock_held(code: Optional[Int], text: String) -> Bool:
    """Whether an `apk` run that did not exit 0 found the lock held: it says `LOCKED`."""
    if code and code.value() == 0:
        return False
    return text.find(LOCKED) >= 0


struct ApkLockHeld(LockHeld):
    """`lock_held` as the type a `LockWait` is given."""

    @staticmethod
    def held(code: Optional[Int], text: String) -> Bool:
        return lock_held(code, text)


struct Apk[T: ToolRunner, W: LockWaiter](Collector, Copyable, Movable):
    """The collector of the updates apk offers."""

    var tool: Self.T
    var lock: LockWait[Self.W]

    def __init__(out self, var tool: Self.T, var lock: LockWait[Self.W]):
        """A collector running apk through `tool`, waiting for a held lock as `lock` says."""
        self.tool = tool^
        self.lock = lock^

    def name(self) -> String:
        return "apk"

    def collect(self, look: Look) raises String -> Section:
        _ = self.lock.listing[Self.T, ApkLockHeld](
            self.tool, "apk update", APK, _refresh_args(), _accepted(), APK_REFRESH_DEADLINE_SECS
        )
        var listed = self.lock.listing[Self.T, ApkLockHeld](
            self.tool, "apk version", APK, _version_args(), _accepted(), APK_LIST_DEADLINE_SECS
        )
        var versions = parse_apk_version(listed[1])
        var section = Section.empty()
        section.unparsed = versions.unparsed
        var kernels = APK_KERNELS()
        for i in range(len(versions.updates)):
            ref update = versions.updates[i]
            var kernel = contains_name(kernels, update.name)
            if look.due(update.name, False, kernel):
                section.due.append(linux_item(update.name, update.from_, update.to, False, kernel))
        return section^


def look_apk_at_host(lock_wait_secs: UInt64) -> Apk[ProcessToolRunner, SleepWaiter]:
    """The collector of this host: `APK`, each refresh waited for `APK_REFRESH_DEADLINE_SECS`, a held lock for at most
    `lock_wait_secs`, and the listing for `APK_LIST_DEADLINE_SECS`."""
    return Apk[ProcessToolRunner, SleepWaiter](ProcessToolRunner.in_c_locale(), host_lock_wait(lock_wait_secs))
