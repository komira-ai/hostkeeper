# =============================================================================
# settings.mojo -- where the daemon reads and keeps things, and its exit statuses.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/start.rs lines 48-104 (`LOCK_FILE`, `KBF_RUN_DIR`, `EXIT_*`, `Settings`). A leaf: `cli`,
# `layout` and the adapters import `Settings` from here, never from `start`. It also owns the two constants other modules
# share: `ROOT_UID` and `DEFAULT_PACKAGE_LOCK_WAIT_SECS` (start.rs:112 and the root account of the host files).
#
# Deviations from the Rust:
#   * Paths are `String`s, where Rust has `PathBuf`; `kbf_run_dir` joins with one `/`.
#   * Exit statuses are `Int`s, where Rust has `u8`.
#   * `Settings.write_to` prints a Debug-like text (`Settings { config: "...", ... }`); no test compares it.
# =============================================================================

from hostkeeper_config.debug_text import debug_str

comptime LOCK_FILE = "lock"
"""The lock file in the state directory (the installer's lock is `repository_ports.INSTALLER_LOCK_FILE`)."""

comptime KBF_RUN_DIR = "updater"
"""The directory of kbf's agent under the run directory."""

comptime ROOT_UID: UInt32 = 0
"""The account the daemon config must be owned by on a host: root."""

comptime DEFAULT_PACKAGE_LOCK_WAIT_SECS: UInt64 = 300
"""The default seconds a step of the repository installer waits for the package manager's lock."""

comptime EXIT_FAILED: Int = 1
"""The exit status of a daemon that could not start or serve for any reason but these below."""

comptime EXIT_CONFIG: Int = 3
"""The exit status of a daemon whose config failed to load (`2` is a usage error)."""

comptime EXIT_LOCKED: Int = 4
"""The exit status of a daemon that found another daemon holding the state directory."""


struct Settings(Copyable, Equatable, Movable, Writable):
    """Where the daemon reads and keeps things, from its flags."""

    var config: String
    """The daemon config."""
    var state_dir: String
    var packages_dir: String
    var facts_file: String
    """The host's facts file (`--facts-file`)."""
    var run_dir: String
    """The run directory, the host platform's: `/run` on Linux."""
    var trusted_uid: UInt32
    """The account the daemon config must be owned by: root (0) on a host."""
    var package_lock_wait_secs: UInt64
    """The seconds a step of the repository installer waits for the package manager's lock (`--package-lock-wait-secs`)."""
    var keep_versions: UInt64
    """How many versions of a service a prune keeps besides `current`, `previous`, the pin and what the records use (`--keep-versions`)."""
    var launchd_unload_secs: UInt64
    """The seconds a stop of a launchd job waits at most for launchd to unload it (`--launchd-unload-secs`); a Linux host does not read it."""

    def __init__(
        out self,
        config: String,
        state_dir: String,
        packages_dir: String,
        facts_file: String,
        run_dir: String,
        trusted_uid: UInt32,
        package_lock_wait_secs: UInt64,
        keep_versions: UInt64,
        launchd_unload_secs: UInt64,
    ):
        self.config = config.copy()
        self.state_dir = state_dir.copy()
        self.packages_dir = packages_dir.copy()
        self.facts_file = facts_file.copy()
        self.run_dir = run_dir.copy()
        self.trusted_uid = trusted_uid
        self.package_lock_wait_secs = package_lock_wait_secs
        self.keep_versions = keep_versions
        self.launchd_unload_secs = launchd_unload_secs

    def kbf_run_dir(self) -> String:
        """The run directory kbf's agent kept its registration socket in: `updater` in the run directory (`/run/updater` on Linux)."""
        if self.run_dir.endswith("/"):
            return self.run_dir + KBF_RUN_DIR
        return self.run_dir + "/" + KBF_RUN_DIR

    def __eq__(self, other: Self) -> Bool:
        return (
            self.config == other.config
            and self.state_dir == other.state_dir
            and self.packages_dir == other.packages_dir
            and self.facts_file == other.facts_file
            and self.run_dir == other.run_dir
            and self.trusted_uid == other.trusted_uid
            and self.package_lock_wait_secs == other.package_lock_wait_secs
            and self.keep_versions == other.keep_versions
            and self.launchd_unload_secs == other.launchd_unload_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Settings { config: ", debug_str(self.config), ", state_dir: ", debug_str(self.state_dir))
        writer.write(", packages_dir: ", debug_str(self.packages_dir), ", facts_file: ", debug_str(self.facts_file))
        writer.write(", run_dir: ", debug_str(self.run_dir), ", trusted_uid: ", self.trusted_uid)
        writer.write(", package_lock_wait_secs: ", self.package_lock_wait_secs, ", keep_versions: ", self.keep_versions)
        writer.write(", launchd_unload_secs: ", self.launchd_unload_secs, " }")
