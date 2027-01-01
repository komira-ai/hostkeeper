# =============================================================================
# start_error.mojo -- why the daemon could not start or serve.
# =============================================================================
#
# The port of `StartError` of crates/hostkeeper-daemon/src/start.rs (lines 106-186): the error of the start-up, with the exit
# status of the daemon for each of its kinds and its Display text byte for byte.
#
# A leaf over `settings` and `boot_error`: the config, stores and repositories errors are carried as the TEXT of their source
# (`{path}: {source}`), so this module imports no generic module and `state_lock`, `layout`, `config_load`, `repositories` and
# the hand-over modules can raise it without a cycle.
#
# Deviations from the Rust:
#   * An enum with data is a struct with a `kind` and the constructors below; the data is `path` and `text` (the Display of
#     the source error, or the platform name of `NO_ADAPTERS`).
#   * `MAC_CONFIG`, `MAC_FILES` and `MACOS_PKG` are the Mac's: `mac_config` and `mac_files` carry the text of the error of
#     `hostkeeper_daemon_mac` (the Rust `#[from]` conversions), `macos_pkg` the signers file's path and the text of its error.
#   * `OWN_VERSION` carries the text of `BadHostkeeperVersion` (its `Display`: `the version {0:?} ...`) given by the caller.
# =============================================================================

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon.boot_error import BootError
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_FAILED, EXIT_LOCKED


struct StartError(Copyable, Equatable, Movable, Writable):
    """Why the daemon could not start or serve."""

    comptime CONFIG: Int = 0
    """The daemon config did not load; the text names the key or the file."""
    comptime MAC_CONFIG: Int = 1
    """A Mac's daemon config could not be written from the managed preferences (the Mac)."""
    comptime MAC_FILES: Int = 2
    """A Mac's stores or signers file could not be written from its managed preferences (the Mac)."""
    comptime STORES: Int = 3
    """The host's `stores.toml` is not sound."""
    comptime MACOS_PKG: Int = 4
    """The Mac's `macos-pkg.toml` is not sound (the Mac)."""
    comptime REPOSITORIES: Int = 5
    """The host's repository configuration directory is not sound."""
    comptime LOCKED: Int = 6
    """Another daemon holds the state directory, or its lock cannot be taken."""
    comptime IO: Int = 7
    """A file or directory of the daemon could not be made or read."""
    comptime RUNTIME: Int = 8
    """The async runtime could not be made (kept for the exit-code table; the Mojo daemon builds none)."""
    comptime OWN_VERSION: Int = 9
    """This daemon's own version is not major.minor.patch."""
    comptime BOOT: Int = 10
    """The start pass could not list the step records."""
    comptime NO_NOTIFY_SOCKET: Int = 11
    """`--notify-systemd` was given, and the service manager named no notify socket."""
    comptime NO_ADAPTERS: Int = 12
    """The host's platform has no adapters in this build."""

    var kind: Int
    var path: String
    """The path the error is about (empty for the kinds that name none; the platform for `NO_ADAPTERS`)."""
    var text: String
    """The Display text of the source error."""

    def __init__(out self, kind: Int, path: String, text: String):
        self.kind = kind
        self.path = path.copy()
        self.text = text.copy()

    @staticmethod
    def config(path: String, source_text: String) -> Self:
        """The daemon config at `path` did not load; `source_text` is the text of the load error."""
        return Self(Self.CONFIG, path, source_text)

    @staticmethod
    def mac_config(source_text: String) -> Self:
        """A Mac's daemon config could not be written from the managed preferences; `source_text` is the text of the error."""
        return Self(Self.MAC_CONFIG, String(), source_text)

    @staticmethod
    def mac_files(source_text: String) -> Self:
        """A Mac's stores or signers file could not be written from the managed preferences; `source_text` is the text of the
        error."""
        return Self(Self.MAC_FILES, String(), source_text)

    @staticmethod
    def macos_pkg(path: String, source_text: String) -> Self:
        """The Mac's signers file at `path` is not sound; `source_text` is the text of the signers error."""
        return Self(Self.MACOS_PKG, path, source_text)

    @staticmethod
    def stores(path: String, source_text: String) -> Self:
        """The stores file at `path` is not sound; `source_text` is the text of the stores error."""
        return Self(Self.STORES, path, source_text)

    @staticmethod
    def repositories(path: String, source_text: String) -> Self:
        """The repository configuration at `path` is not sound; `source_text` is the text of the repositories error."""
        return Self(Self.REPOSITORIES, path, source_text)

    @staticmethod
    def locked(path: String, source: IoError) -> Self:
        """Another daemon holds `path`, or its lock cannot be taken."""
        return Self(Self.LOCKED, path, String(source))

    @staticmethod
    def io(path: String, source: IoError) -> Self:
        """`path` could not be made or read."""
        return Self(Self.IO, path, String(source))

    @staticmethod
    def runtime(source: IoError) -> Self:
        """The async runtime could not be made."""
        return Self(Self.RUNTIME, String(), String(source))

    @staticmethod
    def own_version(source_text: String) -> Self:
        """This daemon's own version is not major.minor.patch; `source_text` is the text of the version error."""
        return Self(Self.OWN_VERSION, String(), source_text)

    @staticmethod
    def boot(source: BootError) -> Self:
        """The start pass could not run."""
        return Self(Self.BOOT, String(), String(source))

    @staticmethod
    def no_notify_socket() -> Self:
        """`--notify-systemd` was given, and the service manager named no notify socket."""
        return Self(Self.NO_NOTIFY_SOCKET, String(), String())

    @staticmethod
    def no_adapters(platform: String) -> Self:
        """The host's platform, named `platform`, has no adapters in this build."""
        return Self(Self.NO_ADAPTERS, platform, String())

    def exit_code(self) -> Int:
        """The exit status of the daemon for this error."""
        if (
            self.kind == Self.CONFIG
            or self.kind == Self.MAC_CONFIG
            or self.kind == Self.MAC_FILES
            or self.kind == Self.STORES
            or self.kind == Self.MACOS_PKG
            or self.kind == Self.REPOSITORIES
        ):
            return EXIT_CONFIG
        if self.kind == Self.LOCKED:
            return EXIT_LOCKED
        return EXIT_FAILED

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.path == other.path and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The text Rust's `Display` prints."""
        if self.kind == Self.MAC_CONFIG:
            writer.write("the daemon config is not made from the managed preferences: ", self.text)
        elif self.kind == Self.MAC_FILES:
            writer.write("a file is not made from the managed preferences: ", self.text)
        elif self.kind == Self.LOCKED:
            writer.write("another daemon holds ", self.path, ", or its lock cannot be taken: ", self.text)
        elif self.kind == Self.RUNTIME:
            writer.write("the async runtime could not be made: ", self.text)
        elif self.kind == Self.OWN_VERSION:
            writer.write("this daemon's own version is not major.minor.patch: ", self.text)
        elif self.kind == Self.BOOT:
            writer.write("the start pass could not run: ", self.text)
        elif self.kind == Self.NO_NOTIFY_SOCKET:
            writer.write("--notify-systemd was given, but no notify socket was set for the daemon (NOTIFY_SOCKET)")
        elif self.kind == Self.NO_ADAPTERS:
            writer.write("this build of hostkeeper has no adapters for ", self.path)
        else:
            writer.write(self.path, ": ", self.text)
