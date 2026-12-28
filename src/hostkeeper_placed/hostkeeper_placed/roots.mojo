# =============================================================================
# roots.mojo -- the directories the record and the switch work in, as the host names them (design section 4.7, "on the
# host").
# =============================================================================
#
# The port of crates/hostkeeper-placed/src/roots.rs. Every path here is the host's own spelling (`/etc/systemd/system/...`);
# the `Fs` the caller gives decides where on disk it is read and written, which is how the tests run under a scratch
# directory with no real root. A path is a `String`.
# =============================================================================

from hostkeeper_placed._sys import join

comptime STATE_DIR = "/var/lib/hostkeeper"
"""The daemon's state directory, which holds `placed.json`."""
comptime PACKAGES_DIR = "/var/lib/hostkeeper/packages"
"""The directory of every service's package directories."""
comptime SYSTEMD_UNIT_DIR = "/etc/systemd/system"
"""The systemd unit directory on Linux."""
comptime PLACED_FILE = "placed.json"
"""The name of the record of installed services in the state directory."""
comptime LOCK_FILE = "placed.lock"
"""The name of the lock file in the state directory: taken while `placed.json` is read and written, and around
`daemon-reload` (design section 8.7)."""


struct PackageDirs(Copyable, Equatable, Movable):
    """The package directories of every service (design section 4.7), laid out as:

    ```text
    <packages>/<service>/<version>/   a version directory
    <packages>/<service>/current  -> <version>
    <packages>/<service>/previous -> <version>
    ```
    """

    var _dir: String

    def __init__(out self, dir: String):
        self._dir = dir.copy()

    def dir(self) -> String:
        """The directory of every service's package directories."""
        return self._dir.copy()

    def service(self, service: String) -> String:
        """`<packages>/<service>`."""
        return join(self._dir, service)

    def current(self, service: String) -> String:
        """`<packages>/<service>/current`, the link to the version the host runs."""
        return join(self.service(service), "current")

    def previous(self, service: String) -> String:
        """`<packages>/<service>/previous`, the link to the version run before the last switch."""
        return join(self.service(service), "previous")

    def version(self, service: String, version: String) -> String:
        """`<packages>/<service>/<version>`, a version directory."""
        return join(self.service(service), version)

    def __eq__(self, other: Self) -> Bool:
        return self._dir == other._dir

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Roots(Copyable, Equatable, Movable):
    """The directories of one host: the state directory, the unit directory and the package directories."""

    var _state_dir: String
    var _unit_dir: String
    var _packages: PackageDirs

    def __init__(out self, state_dir: String, unit_dir: String, packages: String):
        """The directories of a host whose unit directory is `unit_dir` (the launchd directory on macOS, passed by the
        caller)."""
        self._state_dir = state_dir.copy()
        self._unit_dir = unit_dir.copy()
        self._packages = PackageDirs(packages)

    @staticmethod
    def new(state_dir: String, unit_dir: String, packages: String) -> Self:
        """The directories of a host whose unit directory is `unit_dir`."""
        return Self(state_dir, unit_dir, packages)

    @staticmethod
    def linux() -> Self:
        """The directories of a Linux host: `STATE_DIR`, `SYSTEMD_UNIT_DIR`, `PACKAGES_DIR`."""
        return Self(STATE_DIR, SYSTEMD_UNIT_DIR, PACKAGES_DIR)

    def state_dir(self) -> String:
        """The state directory."""
        return self._state_dir.copy()

    def unit_dir(self) -> String:
        """The unit directory."""
        return self._unit_dir.copy()

    def packages(self) -> PackageDirs:
        """The package directories."""
        return self._packages.copy()

    def placed_file(self) -> String:
        """`<state dir>/placed.json`."""
        return join(self._state_dir, PLACED_FILE)

    def lock_file(self) -> String:
        """`<state dir>/placed.lock`."""
        return join(self._state_dir, LOCK_FILE)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._state_dir == other._state_dir
            and self._unit_dir == other._unit_dir
            and self._packages == other._packages
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
