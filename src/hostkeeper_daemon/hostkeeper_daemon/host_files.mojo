# =============================================================================
# host_files.mojo -- the files outside the daemon's own directories that the host's ports and loops read.
# =============================================================================
#
# The port of `HostFiles` and `ConsoleFiles` of crates/hostkeeper-daemon/src/cli.rs (lines 700 to 830): the stores
# file, the pki directory, the console's issue file and agetty, the directory of repository entries, and the root the host's
# `os-release` is read under. `HostFiles.for_platform` says where a host of each platform keeps them.
#
# Deviations from the Rust:
#   * `macos_pkg_signers`, `managed_config`, `managed_stores` and `managed_macos_pkg` are `Optional[String]` fields that
#     `HostFiles.__init__` defaults to none (a Linux host has none), so a caller that builds a Linux set names none of them.
#     `for_platform(PlatformKind.MACOS)` gives the Mac's: the managed preferences of `hostkeeper_launchd.postinstall`, the
#     signers file `SIGNERS_FILE`, no console and no repository directory. `load_signers` is `hostkeeper_install.macos_signers.load`.
#   * `ENROLLMENT_ISSUE` and `AGETTY` (console.rs, where they stay until the console's step H18) are declared here, the one
#     place this build reads them.
#   * `tls_roots`: the roots a host's TLS client trusts (`CA_BUNDLE_MACOS`, `/etc/ssl/cert.pem`, on a Mac).
# =============================================================================

from hostkeeper_install.macos_signers import SIGNERS_FILE
from hostkeeper_install.repository_config import REPOSITORIES_DIR
from hostkeeper_launchd.postinstall import MANAGED_CONFIG, MANAGED_MACOS_PKG, MANAGED_STORES

from hostkeeper_daemon.defaults import PKI_DIR, STORES_FILE
from hostkeeper_daemon.platform import HostPlatform, PlatformKind

comptime ENROLLMENT_ISSUE = "/run/hostkeeper/enrollment.issue"
"""The issue file the daemon writes on a Linux host: in its runtime directory, which only root reads, as a getty does."""

comptime AGETTY = "/sbin/agetty"
"""The agetty the daemon asks to redraw, on a Linux host: `/sbin`, which is `/usr/sbin` on a system with a merged `/usr`."""

comptime CA_BUNDLE_MACOS = "/etc/ssl/cert.pem"
"""The roots a Mac's TLS client trusts: the bundle macOS ships at `/etc/ssl/cert.pem`."""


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
    var macos_pkg_signers: Optional[String]
    """The signers file of the macos-pkg installer (`hostkeeper_install.macos_signers`); none on Linux, which never reads it."""
    var managed_config: Optional[String]
    """The managed preferences a Mac's device management installs, which the start writes the daemon config from when that is
    not there (`hostkeeper_daemon_mac.mac_config`); none on Linux."""
    var managed_stores: Optional[String]
    """The managed preferences of `dev.hostkeeper.stores`, rendered as `stores` at each start; none on Linux."""
    var managed_macos_pkg: Optional[String]
    """The managed preferences of `dev.hostkeeper.macos-pkg`, rendered as `macos_pkg_signers` at each start; none on Linux."""
    var os_root: String
    """The directory the host's `os-release` is read under, which the installers the daemon announces are decided by: `/`."""

    def __init__(
        out self,
        stores: String,
        pki: String,
        console: Optional[ConsoleFiles],
        repositories: Optional[String],
        os_root: String,
        macos_pkg_signers: Optional[String] = None,
        managed_config: Optional[String] = None,
        managed_stores: Optional[String] = None,
        managed_macos_pkg: Optional[String] = None,
    ):
        self.macos_pkg_signers = macos_pkg_signers.copy()
        self.managed_config = managed_config.copy()
        self.managed_stores = managed_stores.copy()
        self.managed_macos_pkg = managed_macos_pkg.copy()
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
        else:
            return Self(
                String(STORES_FILE),
                String(PKI_DIR),
                console^,
                repositories^,
                String("/"),
                Optional[String](String(SIGNERS_FILE)),
                Optional[String](String(MANAGED_CONFIG)),
                Optional[String](String(MANAGED_STORES)),
                Optional[String](String(MANAGED_MACOS_PKG)),
            )
        return Self(String(STORES_FILE), String(PKI_DIR), console^, repositories^, String("/"))

    @staticmethod
    def tls_roots(kind: PlatformKind) -> Optional[String]:
        """The roots a host of `kind`'s TLS client trusts: `CA_BUNDLE_MACOS` on a Mac; none on Linux, whose client reads its own."""
        if kind == PlatformKind.MACOS:
            return Optional[String](String(CA_BUNDLE_MACOS))
        return Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.stores == other.stores
            and self.pki == other.pki
            and self.console == other.console
            and self.repositories == other.repositories
            and self.os_root == other.os_root
            and self.macos_pkg_signers == other.macos_pkg_signers
            and self.managed_config == other.managed_config
            and self.managed_stores == other.managed_stores
            and self.managed_macos_pkg == other.managed_macos_pkg
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
