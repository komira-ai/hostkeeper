# =============================================================================
# host_files.mojo -- the files outside the daemon's own directories that the host's ports and loops read.
# =============================================================================
#
# The port of `HostFiles` and `ConsoleFiles` of crates/hostkeeper-daemon/src/cli.rs (lines 700 to 830): the stores
# file, the pki directory, the console's issue file and agetty, the directory of repository entries, and the root the host's
# `os-release` is read under. `HostFiles.for_platform` says where a host of each platform keeps them.
#
# Deviations from the Rust:
#   * Only the Linux and OpenRC fields are carried: `macos_pkg_signers`, `managed_config`, `managed_stores` and
#     `managed_macos_pkg`, `SIGNERS_FILE`, `load_signers` and the Mac's managed paths come with the Mac (step H29).
#     `for_platform(PlatformKind.MACOS)` answers the Linux shape with no repository directory (the start refuses a Mac before it
#     reads any of it: `StartError.no_adapters`).
#   * `ENROLLMENT_ISSUE` and `AGETTY` (console.rs, where they stay until the console's step H18) are declared here, the one
#     place this build reads them.
#   * `tls_roots` (its one caller is the Mac's start) comes with the Mac (step H29).
# =============================================================================

from hostkeeper_install.repository_config import REPOSITORIES_DIR

from hostkeeper_daemon.defaults import PKI_DIR, STORES_FILE
from hostkeeper_daemon.platform import HostPlatform, PlatformKind

comptime ENROLLMENT_ISSUE = "/run/hostkeeper/enrollment.issue"
"""The issue file the daemon writes on a Linux host: in its runtime directory, which only root reads, as a getty does."""

comptime AGETTY = "/sbin/agetty"
"""The agetty the daemon asks to redraw, on a Linux host: `/sbin`, which is `/usr/sbin` on a system with a merged `/usr`."""


struct ConsoleFiles(Copyable, Equatable, Movable):
    """What the enrollment loop shows on the machine's console through."""

    var issue: String
    """The issue file the enrollment loop writes."""
    var agetty: String
    """The agetty run with `--reload` after each write."""

    def __init__(out self, issue: String, agetty: String):
        self.issue = issue.copy()
        self.agetty = agetty.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.issue == other.issue and self.agetty == other.agetty

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct HostFiles(Copyable, Equatable, Movable):
    """The files outside the daemon's own directories that the host's ports and loops read."""

    var stores: String
    """The stores file (`hostkeeper_package.stores`); a start refuses a file that is not sound, and has no store when it is not
    there."""
    var pki: String
    """The pki directory, which the enrollment loop writes and the heartbeat loop reads."""
    var console: Optional[ConsoleFiles]
    """The console's issue file and the agetty that redraws it; none on an OpenRC host."""
    var repositories: Optional[String]
    """The directory of repository entries (`hostkeeper_install.repository_config`), which a start refuses when it is not sound,
    and which the repository sets the coordinator pushes replace; none on a Mac, which has no repository entries."""
    var os_root: String
    """The directory the host's `os-release` is read under, which the installers the daemon announces are decided by: `/`."""

    def __init__(
        out self,
        stores: String,
        pki: String,
        console: Optional[ConsoleFiles],
        repositories: Optional[String],
        os_root: String,
    ):
        self.stores = stores.copy()
        self.pki = pki.copy()
        self.console = console.copy()
        self.repositories = repositories.copy()
        self.os_root = os_root.copy()

    @staticmethod
    def host() -> Self:
        """Where this host keeps them: `for_platform` for the platform this binary runs on."""
        return Self.for_platform(HostPlatform.host().kind)

    @staticmethod
    def for_platform(kind: PlatformKind) -> Self:
        """Where a host of `kind` keeps them; the pki directory is `PKI_DIR` on all. Linux: the repository entries' directory, and
        the console's issue file `ENROLLMENT_ISSUE` redrawn by `AGETTY`, under systemd; an OpenRC host (Alpine) has the same files
        and no console (its getty is busybox's, which reads no issue directory and has no `--reload`). A Mac: none of the Linux
        files are read (the Mac's own are step H29's), so it has no console and no repository directory."""
        var console = Optional[ConsoleFiles]()
        if kind == PlatformKind.LINUX:
            console = Optional[ConsoleFiles](ConsoleFiles(String(ENROLLMENT_ISSUE), String(AGETTY)))
        var repositories = Optional[String]()
        if kind != PlatformKind.MACOS:
            repositories = Optional[String](String(REPOSITORIES_DIR))
        return Self(String(STORES_FILE), String(PKI_DIR), console^, repositories^, String("/"))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.stores == other.stores
            and self.pki == other.pki
            and self.console == other.console
            and self.repositories == other.repositories
            and self.os_root == other.os_root
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
