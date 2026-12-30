# =============================================================================
# daemon_flags.mojo -- the flags of `hostkeeper daemon`.
# =============================================================================
#
# The port of `DaemonFlags` and `DaemonFlags::settings` of crates/hostkeeper-daemon/src/cli.rs (lines 172 to 253), with the
# `LoopFlags` flag of crates/hostkeeper-link/src/heartbeater.rs and the `LinuxScope` of maintenance_collect.rs. The flags are
# the rows of `daemon_table`, in the order of the Rust declarations (the order of the help); `DaemonFlags.of` reads the
# `Matches` of `read_flags` into the struct.
#
# Deviations from the Rust:
#   * `LoopFlags` is not a type yet (the link loops are step H18's): `heartbeat_secs` is a plain field, never 0, and
#     `LinuxScope` is defined here until step H22 owns it.
#   * `--admin-socket`, `--maintenance-macos-major` and `--trusted-root-max-age-days` are not rows: they are unexpected
#     arguments, as in the Rust daemon.
#   * `write_to` of both types prints Rust's Debug text.
# =============================================================================

from hostkeeper_config.debug_text import debug_str

from hostkeeper_daemon.defaults import (
    DEFAULT_CONFIG,
    DEFAULT_FACTS_FILE,
    DEFAULT_HEARTBEAT_SECS,
    DEFAULT_LAUNCHD_UNLOAD_SECS,
    DEFAULT_PACKAGES_DIR,
    DEFAULT_STATE_DIR,
    MAX_LAUNCHD_UNLOAD_SECS,
    MAX_PACKAGE_LOCK_WAIT_SECS,
)
from hostkeeper_daemon.flag_table import FlagSpec, Matches
from hostkeeper_daemon.platform import HostPlatform
from hostkeeper_daemon.prune import DEFAULT_KEEP_VERSIONS, MAX_KEEP_VERSIONS
from hostkeeper_daemon.settings import DEFAULT_PACKAGE_LOCK_WAIT_SECS, Settings


struct LinuxScope(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which Linux updates a host reports due (`--maintenance-linux-scope`): `security`, the default, security updates and newer
    kernels; `all`, every update."""

    comptime SECURITY: Int = 0
    """Security updates and newer kernels."""
    comptime ALL: Int = 1
    """Every update."""

    var kind: Int
    """`SECURITY` or `ALL`."""

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def parse(word: String) raises -> Self:
        """`security` or `all`, as clap's `ValueEnum` takes them (exact, in lower case); any other word is refused."""
        if word == "security":
            return Self(Self.SECURITY)
        if word == "all":
            return Self(Self.ALL)
        raise Error("invalid value '" + word + "' for the maintenance linux scope: security or all")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Security` or `All`."""
        if self.kind == Self.ALL:
            writer.write("All")
        else:
            writer.write("Security")


struct DaemonFlags(Copyable, Equatable, Movable, Writable):
    """The flags of `hostkeeper daemon`."""

    var config: String
    """The daemon config: root-owned, not writable by group or others."""
    var state_dir: String
    """The step records, params files and held halts, a directory per service, and the lock."""
    var packages_dir: String
    """The packages, a directory per service with its versions and `current` and `previous`."""
    var facts_file: String
    """The host's facts file, which the daemon writes from the facts the coordinator sends."""
    var notify_systemd: Bool
    """Tell systemd the daemon is ready once its boot work is over."""
    var ready_file: Optional[String]
    """Write this file, with the daemon's pid, once the boot work is over."""
    var package_lock_wait_secs: UInt64
    """The seconds a step of the repository installer waits at most for the package manager's lock, 1 to 3600."""
    var keep_versions: UInt64
    """How many versions of each service the host keeps besides the ones in use, 0 to 32."""
    var launchd_unload_secs: UInt64
    """The seconds a Mac's stop of a launchd job waits at most for launchd to unload it, 1 to 3600."""
    var maintenance_linux_scope: LinuxScope
    """Which Linux updates the host reports due."""
    var heartbeat_secs: UInt64
    """Seconds between two heartbeats while no order runs, at least 1 (the Rust `link: LoopFlags`)."""

    def __init__(
        out self,
        config: String,
        state_dir: String,
        packages_dir: String,
        facts_file: String,
        notify_systemd: Bool,
        ready_file: Optional[String],
        package_lock_wait_secs: UInt64,
        keep_versions: UInt64,
        launchd_unload_secs: UInt64,
        maintenance_linux_scope: LinuxScope,
        heartbeat_secs: UInt64,
    ):
        self.config = config.copy()
        self.state_dir = state_dir.copy()
        self.packages_dir = packages_dir.copy()
        self.facts_file = facts_file.copy()
        self.notify_systemd = notify_systemd
        self.ready_file = ready_file.copy()
        self.package_lock_wait_secs = package_lock_wait_secs
        self.keep_versions = keep_versions
        self.launchd_unload_secs = launchd_unload_secs
        self.maintenance_linux_scope = maintenance_linux_scope
        self.heartbeat_secs = heartbeat_secs

    @staticmethod
    def defaults() -> Self:
        """What `hostkeeper daemon` alone parses to."""
        return Self(
            DEFAULT_CONFIG,
            DEFAULT_STATE_DIR,
            DEFAULT_PACKAGES_DIR,
            DEFAULT_FACTS_FILE,
            False,
            Optional[String](),
            DEFAULT_PACKAGE_LOCK_WAIT_SECS,
            DEFAULT_KEEP_VERSIONS,
            DEFAULT_LAUNCHD_UNLOAD_SECS,
            LinuxScope(LinuxScope.SECURITY),
            DEFAULT_HEARTBEAT_SECS,
        )

    @staticmethod
    def of(matches: Matches) -> Self:
        """The flags `matches` holds, the default of each one not given (`read_flags` has judged every value)."""
        var scope = LinuxScope(LinuxScope.SECURITY)
        if matches.path("--maintenance-linux-scope") == "all":
            scope = LinuxScope(LinuxScope.ALL)
        return Self(
            matches.path("--config"),
            matches.path("--state-dir"),
            matches.path("--packages-dir"),
            matches.path("--facts-file"),
            matches.given("--notify-systemd"),
            matches.value("--ready-file"),
            matches.number("--package-lock-wait-secs"),
            matches.number("--keep-versions"),
            matches.number("--launchd-unload-secs"),
            scope,
            matches.number("--heartbeat-secs"),
        )

    def settings(self) -> Settings:
        """The settings of these flags: the daemon config is trusted when root owns it, and the run directory is the host
        platform's."""
        return Settings(
            self.config,
            self.state_dir,
            self.packages_dir,
            self.facts_file,
            HostPlatform.host().run_dir,
            0,
            self.package_lock_wait_secs,
            self.keep_versions,
            self.launchd_unload_secs,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.config == other.config
            and self.state_dir == other.state_dir
            and self.packages_dir == other.packages_dir
            and self.facts_file == other.facts_file
            and self.notify_systemd == other.notify_systemd
            and self.ready_file == other.ready_file
            and self.package_lock_wait_secs == other.package_lock_wait_secs
            and self.keep_versions == other.keep_versions
            and self.launchd_unload_secs == other.launchd_unload_secs
            and self.maintenance_linux_scope == other.maintenance_linux_scope
            and self.heartbeat_secs == other.heartbeat_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("DaemonFlags { config: ", debug_str(self.config), ", state_dir: ", debug_str(self.state_dir))
        writer.write(", packages_dir: ", debug_str(self.packages_dir), ", facts_file: ", debug_str(self.facts_file))
        writer.write(", notify_systemd: ", self.notify_systemd)
        if self.ready_file:
            writer.write(", ready_file: Some(", debug_str(self.ready_file.value()), ")")
        else:
            writer.write(", ready_file: None")
        writer.write(", package_lock_wait_secs: ", self.package_lock_wait_secs, ", keep_versions: ", self.keep_versions)
        writer.write(", launchd_unload_secs: ", self.launchd_unload_secs)
        writer.write(", maintenance_linux_scope: ", self.maintenance_linux_scope, ", link: LoopFlags { heartbeat_secs: ")
        writer.write(self.heartbeat_secs, " } }")


def daemon_table() -> List[FlagSpec]:
    """The eleven flags of `hostkeeper daemon`, in the order of the Rust declarations."""
    var table = List[FlagSpec]()
    var excludes = List[String]()
    excludes.append("--ready-file")
    var scopes = List[String]()
    scopes.append("security")
    scopes.append("all")
    table.append(FlagSpec.path("--config", DEFAULT_CONFIG))
    table.append(FlagSpec.path("--state-dir", DEFAULT_STATE_DIR))
    table.append(FlagSpec.path("--packages-dir", DEFAULT_PACKAGES_DIR))
    table.append(FlagSpec.path("--facts-file", DEFAULT_FACTS_FILE))
    table.append(FlagSpec.switch("--notify-systemd", excludes))
    table.append(FlagSpec.optional_path("--ready-file"))
    table.append(FlagSpec.bounded("--package-lock-wait-secs", 1, MAX_PACKAGE_LOCK_WAIT_SECS, DEFAULT_PACKAGE_LOCK_WAIT_SECS))
    table.append(FlagSpec.bounded("--keep-versions", 0, MAX_KEEP_VERSIONS, DEFAULT_KEEP_VERSIONS))
    table.append(FlagSpec.bounded("--launchd-unload-secs", 1, MAX_LAUNCHD_UNLOAD_SECS, DEFAULT_LAUNCHD_UNLOAD_SECS))
    table.append(FlagSpec.choice("--maintenance-linux-scope", scopes, "security"))
    table.append(FlagSpec.nonzero("--heartbeat-secs", DEFAULT_HEARTBEAT_SECS))
    return table^


def daemon_usage() -> String:
    """The usage line of `hostkeeper daemon`."""
    return "Usage: hostkeeper daemon [OPTIONS]"
