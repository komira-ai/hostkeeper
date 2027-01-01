# =============================================================================
# macos_stage.mojo -- the stage of the `macos` kind: the maintenance hook's `prepare` on a Mac, which downloads and installs nothing.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/macos/stage.rs (docs/design/maintenance-updates.md, section 5.2 step 1,
# section 5.5, and section 1, "Only what Apple offers now can be installed"). It runs while the Mac still serves, so it never fills the
# disk and installs nothing.
#
# On the order's path `wait` (`Maintain.macos_path`: device management installs the update) the daemon runs no Apple program for
# `macos`, so the stage runs nothing and succeeds; on any other path it stages:
#
# 1. What the Mac runs (`sw_vers`) and what Apple offers it now: `softwareupdate --list`, and, only when the order allows a major
#    upgrade (`Maintain.macos_major`), `softwareupdate --list-full-installers`, both read by the maintenance look's parser
#    (`parse_softwareupdate_list`). What is staged is named by these listings alone, never by the order: a minor update by the label
#    `--list` gives it, a major upgrade by the version of its full installer.
# 2. What to stage (`plan`): when the order allows a major upgrade and the Mac is offered a full installer of a higher major version,
#    the newest such installer, alone (the upgrade replaces the system, so an update of the old major is not staged beside it);
#    otherwise every macOS update `--list` offers within the running major version, by the rule by which the look makes them due
#    (`macos_due`: a title starting `macOS ` and the running major version). When neither is offered, the update the run was ordered
#    for is no longer offered, and the stage defers `macos_update_not_listed`.
# 3. The free space of the data volume (`FreeSpace`, `statvfs`): at least twice the bytes the listings give for what is staged, or
#    the stage defers `free_space_short` and downloads nothing. A size the listing does not give in KiB defers `stage_listing_failed`:
#    it is never guessed.
# 4. The download alone: `softwareupdate --download <label>` for each update, in the listing's order, or `softwareupdate
#    --fetch-full-installer --full-installer-version <version>` for the upgrade. An answer of `Update not found`, on either stream,
#    means Apple no longer offers it and defers `macos_update_not_listed`.
#
# Failure. Every failure is `KindError.deferred` (exit 75): the stage changed nothing the Mac runs, the Mac never left service, and
# the run goes on. Its detail names the step, and for a program that failed its exit code and the first line of its standard error;
# it never holds a parameter. Each program runs by its absolute path with a deadline, its output kept to its bound.
#
# Deviations from the Rust:
#   * the programs run through the package's `ToolRunner` (the program and the deadline go with each call), where the Rust's
#     `Programs` port makes one runner per program; `HostPrograms` is `ProcessToolRunner.in_c_locale()` (the Rust's empty
#     environment is komira's "inherit", see the package README);
#   * the deadlines are seconds, `UInt64`; a size sum is `UInt64` with the saturating add where the Rust sums in `u128` (a saturated
#     sum is larger than any volume, so the check still fails short);
#   * `newest_upgrade` returns the index of the installer, none for none.
#
# Not ported: nothing of the file.
# =============================================================================

from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.hook_params import MaintainParams
from hostkeeper_daemon_maintenance.look_mac import FreeSpace, Statvfs
from hostkeeper_daemon_maintenance.look_macos import parse_sw_vers
from hostkeeper_daemon_maintenance.look_softwareupdate import (
    FullInstaller,
    ListedUpdate,
    MACOS_TITLE,
    SoftwareUpdateListing,
    major_of,
    parse_softwareupdate_list,
)
from hostkeeper_daemon_maintenance.mac_tools import (
    DATA_VOLUME,
    LIST_DEADLINE_SECS,
    LOOK_DEADLINE_SECS,
    SOFTWAREUPDATE,
    SW_VERS,
)
from hostkeeper_daemon_maintenance.texts import sat_add_u64
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolOutput, ToolRunner, exit_failure, run_tool
from hostkeeper_daemon_maintenance.versions import compare_versions
from hostkeeper_daemon_maintenance.words import words

comptime REASON_LISTING_FAILED = "stage_listing_failed"
"""The reason of a listing (`sw_vers`, `softwareupdate --list` or `--list-full-installers`) that failed, or that gave no running
version or no size in KiB for what is staged."""
comptime REASON_NOT_LISTED = "macos_update_not_listed"
"""The reason of a Mac that is no longer offered what the run would stage."""
comptime REASON_SPACE_UNREADABLE = "free_space_unreadable"
"""The reason of a data volume whose free space could not be read."""
comptime REASON_SPACE_SHORT = "free_space_short"
"""The reason of less free space than twice the download."""
comptime REASON_DOWNLOAD_FAILED = "stage_download_failed"
"""The reason of a download that failed."""
comptime DOWNLOAD_DEADLINE_SECS: UInt64 = 2 * 60 * 60
"""How long one download may take: a full installer is some 16 GB. One stopped at its deadline is deferred."""
comptime NOT_FOUND = "Update not found"
"""What `softwareupdate` answers for an update or installer Apple no longer offers."""
comptime MACOS_PATH_WAIT: Int = 2
"""`MacosPath.MACOS_PATH_WAIT`."""


struct Download(Copyable, Equatable, Movable):
    """One download of the stage."""

    var args: List[String]
    """The arguments of `softwareupdate` that make it."""
    var bytes: UInt64
    """Its bytes, as the listing gives them."""

    def __init__(out self, var args: List[String], bytes: UInt64):
        self.args = args^
        self.bytes = bytes

    def __eq__(self, other: Self) -> Bool:
        return self.args == other.args and self.bytes == other.bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def what(self) -> String:
        """The step's name in a detail: the command line, which holds no parameter."""
        var out = String("softwareupdate")
        for i in range(len(self.args)):
            out += " " + self.args[i]
        return out^


def deferred(reason: String, detail: String) -> KindError:
    """The deferral of `reason` with `detail`."""
    return KindError.deferred(reason, detail)


def listing_failed(detail: String) -> KindError:
    """The deferral of a listing that failed: `stage_listing_failed`."""
    return deferred(String(REASON_LISTING_FAILED), detail)


def _no_size(what: String, name: String) -> KindError:
    return listing_failed(what + " gave no size in KiB for " + name)


def _update_download(update: ListedUpdate) raises KindError -> Download:
    if not update.size:
        raise _no_size("softwareupdate --list", update.label)
    var args = List[String]()
    args.append("--download")
    args.append(update.label)
    return Download(args^, update.size.value())


def _installer_download(installer: FullInstaller) raises KindError -> Download:
    if not installer.size:
        raise _no_size("softwareupdate --list-full-installers", "macOS " + installer.version)
    var args = List[String]()
    args.append("--fetch-full-installer")
    args.append("--full-installer-version")
    args.append(installer.version)
    return Download(args^, installer.size.value())


def newest_upgrade(running: UInt64, installers: List[FullInstaller]) -> Optional[Int]:
    """The index of the newest of `installers` of macOS of a major version higher than `running`; of equal versions, the first."""
    var held = Optional[Int]()
    for i in range(len(installers)):
        var major = major_of(installers[i].version)
        if not installers[i].title.startswith(MACOS_TITLE) or not major or major.value() <= running:
            continue
        if not held or compare_versions(installers[i].version, installers[held.value()].version) > 0:
            held = Optional[Int](i)
    return held


def plan(running: UInt64, offered: SoftwareUpdateListing, major_allowed: Bool) raises KindError -> List[Download]:
    """What to stage on a Mac of the major version `running`, from what `offered` lists, a major upgrade only when `major_allowed`,
    as the module says: `macos_update_not_listed` when nothing is offered, `stage_listing_failed` when what would be staged has no
    size."""
    if major_allowed:
        var newest = newest_upgrade(running, offered.installers)
        if newest:
            var one = List[Download]()
            one.append(_installer_download(offered.installers[newest.value()]))
            return one^
    var downloads = List[Download]()
    for i in range(len(offered.updates)):
        var update = offered.updates[i].copy()
        var major = major_of(update.version)
        if update.title.startswith(MACOS_TITLE) and major and major.value() == running:
            downloads.append(_update_download(update))
    if len(downloads) == 0:
        var detail = "softwareupdate offers no update of macOS " + String(running)
        if major_allowed:
            detail += " and no full installer of a later major version"
        raise deferred(String(REASON_NOT_LISTED), detail)
    return downloads^


def _not_found(output_stdout: String, output_stderr: String) -> Bool:
    return NOT_FOUND in output_stdout or NOT_FOUND in output_stderr


struct Stage[T: ToolRunner, F: FreeSpace](Copyable, Movable):
    """The stage of a Mac: the programs it runs and the data volume it measures."""

    var tool: Self.T
    var space: Self.F

    def __init__(out self, var tool: Self.T, var space: Self.F):
        self.tool = tool^
        self.space = space^

    def run(self, params: MaintainParams) raises KindError:
        """Stages what the run's `params` allow, as the module says; the deferral of the step that did not succeed."""
        var maintain = params.maintain()
        if maintain.macos_path.number() == MACOS_PATH_WAIT:
            return
        var major_allowed = maintain.macos_major
        var running = self._running_major()
        var offered = self._offered(words("--list"))
        if major_allowed:
            offered.installers = self._offered(words("--list-full-installers")).installers.copy()
        var downloads = plan(running, offered, major_allowed)
        var bytes: UInt64 = 0
        for i in range(len(downloads)):
            bytes = sat_add_u64(bytes, downloads[i].bytes)
        var free: UInt64
        try:
            free = self.space.free_bytes()
        except why:
            raise deferred(String(REASON_SPACE_UNREADABLE), why)
        if free / 2 < bytes:
            raise deferred(
                String(REASON_SPACE_SHORT),
                String(DATA_VOLUME)
                + " has "
                + String(free)
                + " bytes free, less than twice the "
                + String(bytes)
                + " bytes to download",
            )
        for i in range(len(downloads)):
            self._download(downloads[i])

    def _running_major(self) raises KindError -> UInt64:
        var text: String
        try:
            text = listing(self.tool, "sw_vers", SW_VERS, List[String](), [0], LOOK_DEADLINE_SECS)[1]
        except why:
            raise listing_failed(why)
        var version = parse_sw_vers(text)[0]
        var major = major_of(version)
        if not major:
            raise listing_failed("sw_vers named the version \"" + version + "\", which has no major number")
        return major.value()

    def _offered(self, args: List[String]) raises KindError -> SoftwareUpdateListing:
        var what = String("softwareupdate")
        for i in range(len(args)):
            what += " " + args[i]
        try:
            return parse_softwareupdate_list(listing(self.tool, what, SOFTWAREUPDATE, args, [0], LIST_DEADLINE_SECS)[1])
        except why:
            raise listing_failed(why)

    def _download(self, download: Download) raises KindError:
        var what = download.what()
        var output: ToolOutput
        try:
            output = run_tool(self.tool, what, SOFTWAREUPDATE, download.args, DOWNLOAD_DEADLINE_SECS)
        except why:
            raise deferred(String(REASON_DOWNLOAD_FAILED), why)
        if _not_found(output.stdout_text(), output.stderr_text()):
            raise deferred(
                String(REASON_NOT_LISTED),
                what + " answered \"" + String(NOT_FOUND) + "\": Apple no longer offers it",
            )
        if output.code and output.code.value() == 0:
            return
        raise deferred(String(REASON_DOWNLOAD_FAILED), exit_failure(what, output, True))


def stage_at_host() -> Stage[ProcessToolRunner, Statvfs]:
    """The stage of this Mac: its own programs and its data volume."""
    return Stage[ProcessToolRunner, Statvfs](ProcessToolRunner.in_c_locale(), Statvfs.data_volume())
