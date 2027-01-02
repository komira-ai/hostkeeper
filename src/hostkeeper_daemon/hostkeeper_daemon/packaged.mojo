# =============================================================================
# packaged.mojo -- `hostkeeper daemon` started from the packaged binary.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/packaged.rs (docs/design/two-programs.md, section 2.1): when the running image is one of
# the two paths a package installs it at (`PACKAGED_DEB`: the deb's and the rpm's `/usr/bin/hostkeeper`, `PACKAGED_PKG`: the pkg's
# `/usr/local/bin/hostkeeper`), the start, before it reads its config or writes anything else:
#
#   1. seeds the binary directory of hostkeeper's own update with the running image (`seed`): nothing is written when `current`
#      starts a binary, and otherwise, under the state directory's lock (released before the next step), the image is
#      put in as this binary's version and `current` points at it;
#   2. `exec`s `current` with its own arguments, so the binary the self-update switched to runs as the daemon in this process: the
#      process id stays, and with it what the service manager set (systemd's notify socket and watchdog). When the version
#      `current` names is a runnable directory (docs/design/mojo-hostkeeper.md, step H33), its program is exec'd by its own path,
#      `versions/<version>/hostkeeper`, not through the link, so that the loader finds `lib/` beside the file it maps (`exec_path`).
#
# The trigger is the image's path and nothing else. A binary that runs from `versions/<version>` (through `current`, or by hand)
# is never one of the two, so it never execs and the exec happens at most once. Either step that fails ends the start with the
# error, nothing else run: the seed's exit status (`SeedError.exit_code`, `EXIT_LOCKED` when a daemon holds the state directory),
# and `EXIT_FAILED` for an exec that returned.
#
# Deviations from the Rust:
#   * `PACKAGED_BINARIES` is `packaged_binaries()`, a list of Strings (`host_binaries()` is the same list: paths are Strings here).
#   * The Rust `Exec<'a>` closure type and the process's own `exec` are the trait `PackagedExec` and the struct `RealExec` of the
#     leaf `exec` (this module imports the trait; callers take `RealExec` from `exec`), so that `handover` shares the leaf.
#   * `PackagedError` is a struct with a `kind`; the member of the kind not in use holds a placeholder. `exit_code` is an `Int`.
# =============================================================================

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.layout import Layout

from hostkeeper_daemon.exec import PackagedExec
from hostkeeper_daemon.seed import SeedError, seed
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.settings import EXIT_FAILED

comptime PACKAGED_DEB = "/usr/bin/hostkeeper"
"""Where the deb and the rpm install the `hostkeeper` binary."""
comptime PACKAGED_PKG = "/usr/local/bin/hostkeeper"
"""Where the macOS pkg installs the `hostkeeper` binary."""


def packaged_binaries() -> List[String]:
    """Where a package installs the `hostkeeper` binary: the deb's and the rpm's path, and the macOS pkg's."""
    var out = List[String]()
    out.append(String(PACKAGED_DEB))
    out.append(String(PACKAGED_PKG))
    return out^


def host_binaries() -> List[String]:
    """`packaged_binaries()` as the paths the host compares its image with."""
    return packaged_binaries()


struct PackagedError(Copyable, Movable, Writable):
    """Why a start from the packaged binary did not become the daemon `current` names."""

    comptime SEED: Int = 0
    """`current` could not be given a binary to start."""
    comptime EXEC: Int = 1
    """`current` could not be run in place of this process."""

    var kind: Int
    var seed: SeedError
    """`SEED`: the cause."""
    var path: String
    """`EXEC`: the program that could not be run."""
    var source: IoError
    """`EXEC`: why."""

    def __init__(out self, kind: Int, var seed: SeedError, path: String, var source: IoError):
        self.kind = kind
        self.seed = seed^
        self.path = path.copy()
        self.source = source^

    @staticmethod
    def of_seed(e: SeedError) -> Self:
        """`PackagedError::Seed(e)`."""
        return Self(Self.SEED, e.copy(), String(), IoError.other(String()))

    @staticmethod
    def exec(path: String, source: IoError) -> Self:
        """`PackagedError::Exec { path, source }`."""
        return Self(Self.EXEC, SeedError.io(String(), IoError.other(String())), path, source.copy())

    def exit_code(self) -> Int:
        """The exit status of `hostkeeper daemon` for this error."""
        if self.kind == Self.SEED:
            return self.seed.exit_code()
        return EXIT_FAILED

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Display` writes it: the seed error's text, or `{path} could not be run in place of the packaged binary:
        {source}`."""
        if self.kind == Self.SEED:
            writer.write(self.seed)
        else:
            writer.write(self.path, " could not be run in place of the packaged binary: ", self.source)


def exec_path(layout: Layout) -> String:
    """What the packaged start execs of `layout`: the program of the version `current` names when that version is a runnable
    directory, `current` itself otherwise (a version of one file, or a `current` that cannot be read, whose exec then answers
    why)."""
    var current = layout.current_path()
    try:
        var version = layout.current()
        if not version:
            return current^
        var program = layout.program_path(version.value())
        if program != layout.version_path(version.value()):
            return program^
    except:
        pass
    return current^


def start[
    E: PackagedExec
](
    image: String, packaged: List[String], state_dir: String, version: String, args: List[String], exec: E
) -> Optional[PackagedError]:
    """The start of `hostkeeper daemon` of version `version` from the image `image` with `args`, the arguments after the program's
    name: `None` when `image` is none of `packaged`, and the daemon starts in this process. Otherwise the module's steps, with
    `exec` in place of the process's own: what returns is why they could not end in `current`."""
    var listed = False
    for i in range(len(packaged)):
        if packaged[i] == image:
            listed = True
    if not listed:
        return None
    try:
        _ = seed(state_dir, image, version)
    except error:
        return Optional[PackagedError](PackagedError.of_seed(error))
    var path = exec_path(Layout.new(binary_dir(state_dir)))
    var source = exec.exec(path, args)
    return Optional[PackagedError](PackagedError.exec(path, source))
