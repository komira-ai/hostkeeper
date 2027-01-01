# =============================================================================
# look_mac.mojo -- the collector `mac` of the maintenance look: what a macOS update needs of a Mac.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_mac.rs. The collector gives the `MacUpdateFacts` as far as it reads them:
# FileVault's state (`fdesetup status`) and whether it can restart authenticated (`fdesetup supportsauthrestart`), the free bytes of
# the data volume (`statvfs` of `DATA_VOLUME`, through a `FreeSpace`), and the Command Line Tools: their receipt and its version
# (`pkgutil --pkg-info`) and their compiler on disk (`CLANG`). The update account and the device-management settings are not read
# here; they stay at their defaults.
#
# `fdesetup status` writes `FileVault is On.` or `FileVault is Off.` (also `FileVault is Off, but will be enabled after the next
# restart.`), then, while the volume is being converted, `Encryption in progress: ...` or `Decryption in progress: ...`, which win
# over the first line; `Deferred enablement appears to be active for user ...` is known and gives nothing. Any other line is
# counted in the section's unparsed lines; with no state line the state is `FILE_VAULT_STATE_UNSPECIFIED`.
# `fdesetup supportsauthrestart` writes `true` or `false`; anything else is counted and read as `false`.
#
# A program that does not run, does not end by its deadline or (but `pkgutil`, whose non-zero exit means no receipt) exits non-zero
# fails the look with the step's name; so does a data volume whose free space cannot be read.
#
# Deviations from the Rust:
#   * One `ToolRunner` for `fdesetup` and `pkgutil` (the program and the deadline go with each call), where the Rust holds one
#     `Launchctl` port of each (`MacPorts`); `mac_readiness_at_host` is `MacReadiness::at_host`.
#   * `FreeSpace` is a trait over `raises String`; `Statvfs` calls komira's `libc.path_calls.statvfs`, whose available bytes are the
#     available blocks times the fragment size, and its failure text is `statvfs of <path> failed: <komira's text>` (the Rust
#     appends rustix's errno text).
#   * `parse_fdesetup_status` gives the state as the `Int` value of `FileVaultState`.
#
# Not ported: nothing of the file.
# =============================================================================

from libc.path_calls import statvfs

from hostkeeper_install._text import lines, trim
from hostkeeper_proto.agent_maintenance import CommandLineToolsState, FileVaultState, MacUpdateFacts, UpdateAccountState

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section, clip
from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.collect_proto import new_mac
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.mac_tools import CLANG, CLT_PACKAGE, DATA_VOLUME, FDESETUP, LOOK_DEADLINE_SECS, PKGUTIL
from hostkeeper_daemon_maintenance.report_bounds import MAX_MAC_TEXT
from hostkeeper_daemon_maintenance.texts import sat_add_u32
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner, run_tool
from hostkeeper_daemon_mac.xcode_clt import version_of


def _state_of(line: String) -> Optional[Int]:
    """The state a whole line of `fdesetup status` names."""
    if line == "FileVault is On.":
        return Optional[Int](FileVaultState.FILE_VAULT_STATE_ON)
    if line == "FileVault is Off." or line == "FileVault is Off, but will be enabled after the next restart.":
        return Optional[Int](FileVaultState.FILE_VAULT_STATE_OFF)
    return None


def _conversion_of(line: String) -> Optional[Int]:
    """The state a line that starts as a conversion's names."""
    if line.startswith("Encryption in progress:"):
        return Optional[Int](FileVaultState.FILE_VAULT_STATE_ENCRYPTING)
    if line.startswith("Decryption in progress:"):
        return Optional[Int](FileVaultState.FILE_VAULT_STATE_DECRYPTING)
    return None


comptime DEFERRED_LINE = "Deferred enablement appears to be active for user"
"""The start of the line of `fdesetup status` that says enablement is deferred."""


trait FreeSpace(Copyable, Deinitable, Movable):
    """The free space of a volume."""

    def free_bytes(self) raises String -> UInt64:
        """The bytes free to an unprivileged writer; the reason, naming the volume, when it cannot be read."""
        ...


struct Statvfs(FreeSpace, Copyable, Equatable, Movable):
    """The free space of the volume holding a path, as `statvfs` gives it: its available blocks times its fragment size."""

    var path: String
    """The path whose volume is read."""

    def __init__(out self, path: String):
        self.path = path.copy()

    @staticmethod
    def at(path: String) -> Self:
        """The volume holding `path`."""
        return Self(path)

    @staticmethod
    def data_volume() -> Self:
        """The Mac's data volume, `DATA_VOLUME`."""
        return Self(String(DATA_VOLUME))

    def free_bytes(self) raises String -> UInt64:
        try:
            return UInt64(statvfs(self.path).available_bytes)
        except e:
            raise String("statvfs of ") + self.path + " failed: " + String(e)

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct MacReadiness[T: ToolRunner, S: FreeSpace](Collector, Copyable, Movable):
    """The collector `mac`."""

    var tool: Self.T
    """Runs `fdesetup` and `pkgutil`."""
    var space: Self.S
    """The data volume's free space."""
    var root: HostRoot
    """The files the collector asks about (`CLANG`)."""

    def __init__(out self, var tool: Self.T, var space: Self.S, var root: HostRoot):
        self.tool = tool^
        self.space = space^
        self.root = root^

    def _command_line_tools(self) raises String -> CommandLineToolsState:
        """The Command Line Tools: the receipt when `pkgutil` exits 0, with the version it names, and whether the compiler is a
        file."""
        var args = List[String]()
        args.append(String("--pkg-info=") + CLT_PACKAGE)
        var output = run_tool(self.tool, "pkgutil --pkg-info", PKGUTIL, args, LOOK_DEADLINE_SECS)
        var receipt = Bool(output.code) and output.code.value() == 0
        var version = String()
        if receipt:
            version = clip(version_of(output.stdout_text()), MAX_MAC_TEXT)
        return CommandLineToolsState(receipt, self.root.is_file(CLANG), version)

    def name(self) -> String:
        return "mac"

    def collect(self, look: Look) raises String -> Section:
        var status = listing(self.tool, "fdesetup status", FDESETUP, [String("status")], [0], LOOK_DEADLINE_SECS)[1]
        var read = parse_fdesetup_status(status)
        var answer = listing(
            self.tool,
            "fdesetup supportsauthrestart",
            FDESETUP,
            [String("supportsauthrestart")],
            [0],
            LOOK_DEADLINE_SECS,
        )[1]
        var restart = parse_supportsauthrestart(answer)
        var free = self.space.free_bytes()
        var tools = self._command_line_tools()
        var facts = new_mac()
        facts.filevault = FileVaultState(read[0])
        facts.authrestart_supported = restart[0]
        facts.data_free_bytes = Optional[UInt64](free)
        facts.command_line_tools = Optional[CommandLineToolsState](tools^)
        var section = Section.empty()
        section.mac = Optional[MacUpdateFacts](facts^)
        section.unparsed = sat_add_u32(read[1], restart[1])
        return section^


def mac_readiness_at_host() -> MacReadiness[ProcessToolRunner, Statvfs]:
    """The collector over the Mac's own programs, its data volume and its own files."""
    return MacReadiness[ProcessToolRunner, Statvfs](
        ProcessToolRunner.in_c_locale(), Statvfs.data_volume(), HostRoot.host()
    )


def parse_fdesetup_status(text: String) -> Tuple[Int, UInt32]:
    """FileVault's state (the value of a `FileVaultState`) in what `fdesetup status` wrote, and how many of its lines were not
    known, as the module says."""
    var state = FileVaultState.FILE_VAULT_STATE_UNSPECIFIED
    var converting = False
    var unparsed: UInt32 = 0
    var all = lines(text)
    for i in range(len(all)):
        var line = trim(all[i])
        var named = _state_of(line)
        if named:
            if not converting:
                state = named.value()
            continue
        var conversion = _conversion_of(line)
        if conversion:
            state = conversion.value()
            converting = True
        elif not (line.byte_length() == 0 or line.startswith(DEFERRED_LINE)):
            unparsed = sat_add_u32(unparsed, 1)
    return (state, unparsed)


def parse_supportsauthrestart(text: String) -> Tuple[Bool, UInt32]:
    """Whether `fdesetup supportsauthrestart` said `true`, and 1 when it said neither `true` nor `false` (then read as `false`)."""
    var word = trim(text)
    if word == "true":
        return (True, UInt32(0))
    if word == "false":
        return (False, UInt32(0))
    return (False, UInt32(1))
