# =============================================================================
# platform.mojo -- the paths and names that differ between the hosts the daemon runs on.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/platform.rs for the Linux and OpenRC hosts (there is no `hostkeeper_launchd`
# package): which service manager the host runs is read from the host when the daemon starts, never from the name of its
# distribution. systemd makes `SYSTEMD_MARKER` when it boots the system, OpenRC makes `OPENRC_MARKER` when it starts its first
# runlevel. A host with the first is a systemd host, whatever else it has; a host with only the second is an OpenRC host; a
# host with neither is taken for a systemd host.
#
# Deviations from the Rust:
#   * `host()` follows a link at a marker, as `Path::is_dir` does.
#   * `Platform` is `HostPlatform` (a name of its own: `hostkeeper_steps` and the link seam have other platform types).
#   * `detect` takes the three answers (`macos`, whether each marker is a directory) where Rust takes a closure.
#   * No `label_prefix`: a Mac job label is step H29's. `macos()` exists so the adapters can refuse it by name.
#   * `PlatformKind.write_to` prints Rust's Debug text (`Linux`, `Openrc`, `Macos`).
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.start_error import StartError

comptime SYSTEMD_MARKER = "/run/systemd/system"
"""The directory systemd makes at boot when it is the system's service manager."""

comptime OPENRC_MARKER = "/run/openrc"
"""The directory OpenRC makes when it starts its first runlevel: its state of the services."""


struct PlatformKind(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which service manager the host runs."""

    comptime LINUX = PlatformKind(0)
    """Linux under systemd."""
    comptime OPENRC = PlatformKind(1)
    """Linux under OpenRC (Alpine)."""
    comptime MACOS = PlatformKind(2)
    """A Mac under launchd."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Linux`, `Openrc` or `Macos`."""
        if self.kind == 0:
            writer.write("Linux")
        elif self.kind == 1:
            writer.write("Openrc")
        else:
            writer.write("Macos")


struct HostPlatform(Copyable, Equatable, Movable, Writable):
    """Where a host keeps its unit files and its run directory."""

    var kind: PlatformKind
    var unit_dir: String
    """The directory the service manager reads unit files, plists or init scripts from."""
    var unit_suffix: String
    """The end of a unit file's name (an OpenRC init script's name has none)."""
    var run_dir: String
    """The run directory: `/run` on Linux, `/var/run` on macOS."""

    def __init__(out self, kind: PlatformKind, unit_dir: String, unit_suffix: String, run_dir: String):
        self.kind = kind
        self.unit_dir = unit_dir.copy()
        self.unit_suffix = unit_suffix.copy()
        self.run_dir = run_dir.copy()

    @staticmethod
    def linux() -> Self:
        """A systemd host."""
        return Self(PlatformKind.LINUX, "/etc/systemd/system", ".service", "/run")

    @staticmethod
    def openrc() -> Self:
        """An OpenRC host: init scripts in `/etc/init.d`, the run directory a systemd host has."""
        return Self(PlatformKind.OPENRC, "/etc/init.d", "", "/run")

    @staticmethod
    def macos() -> Self:
        """A launchd host."""
        return Self(PlatformKind.MACOS, "/Library/LaunchDaemons", ".plist", "/var/run")

    @staticmethod
    def detect(macos: Bool, systemd_marker_is_dir: Bool, openrc_marker_is_dir: Bool) -> Self:
        """The Mac platform when `macos` is set; otherwise OpenRC when only its marker is a directory, else systemd."""
        if macos:
            return Self.macos()
        if not systemd_marker_is_dir and openrc_marker_is_dir:
            return Self.openrc()
        return Self.linux()

    @staticmethod
    def host() -> Self:
        """The platform of this host: the markers looked up on its filesystem (this build is for Linux)."""
        return Self.detect(False, _is_dir(SYSTEMD_MARKER), _is_dir(OPENRC_MARKER))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.unit_dir == other.unit_dir
            and self.unit_suffix == other.unit_suffix
            and self.run_dir == other.run_dir
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Platform { kind: ", self.kind, ", unit_dir: ", self.unit_dir, ", unit_suffix: ", self.unit_suffix)
        writer.write(", run_dir: ", self.run_dir, " }")


def _is_dir(path: String) -> Bool:
    """Whether `path` is a directory, or a link to one: `Path::is_dir`."""
    try:
        var found = stat_follow(path)
        return Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        return False


def check_supported(kind: PlatformKind) raises StartError:
    """Refuses a platform this build has no adapters for: a macOS daemon is a build for macOS (step H29)."""
    if kind == PlatformKind.MACOS:
        raise StartError.no_adapters("macOS")
