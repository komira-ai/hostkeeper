# =============================================================================
# observer.mojo -- the daemon's service observer (design section 5.8): what `Daemon.status` reports of how each installed
# service runs, and the real adapters it looks through.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/observer.rs.
#
#   * `service_input` reads what the observer needs of an installed service: the version `current` names, and the manifest of
#     that version. A service with no `current`, or whose manifest does not load, has no input and is not observed.
#   * `observe` makes one observation of such a service, with `status_deadline()` for each probe. It takes no lock of the
#     daemon's.
#   * `SealedExe` is the observer's `ExpectedExe` over the package tree: the digest of the executable the first `[units] run`
#     unit of a version starts, found through its unit file in the extracted tree (`ExecStart=`); for the daemon's own
#     service, `hostkeeper`, the program of the version in the binary directory its unit starts `current` of (the file, or `versions/<version>/hostkeeper` of a
#     runnable directory; the version's path when neither can be read).
#   * `OwnService` is how the daemon itself runs on the host: the unit it runs as and its binary directory.
#   * `host_observer` builds the observer of a host over `systemctl`, `/proc` and TCP; `observer_with` takes the manager and
#     the process probe, as the tests and the OpenRC host do.
#   * `service_health` is `beat_health`'s health of a service's observation.
#
# Deviations from the Rust:
#   * `Observer` is generic over its four ports (`Observer[M, P, H, E]`), so `observe`, `observer_with` and `HostObserver`
#     carry the type parameters where the Rust has `Box<dyn ...>`.
#   * `STATUS_DEADLINE` is the function `status_deadline()` and `SHOW_DEADLINE` is `SHOW_DEADLINE_MS` (milliseconds).
#   * `repository_exe` reads the program of the job's plist (`launchd_plist.plist_program`) when the unit file is not in the tree,
#     as the Rust does.
#   * `Path::components` is spelled out in `is_plain` (empty parts and `.` after the first part are no components, as `Path`
#     reads them; `.` first and `..` are not plain), and `str::split_whitespace` in `exec_start` is ASCII white space after
#     `trim`.
#   * The executable is opened with komira's `openat`, read only, a link at its end followed (`File::open`).
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.manifest import Expected, Manifest
from hostkeeper_config.names import ServiceName, UnitName, Version
from hostkeeper_config.platform import Platform
from hostkeeper_config.debug_text import debug_str
from hostkeeper_install.repository_stage import TREE
from hostkeeper_install.repository_tree import unit_file
from hostkeeper_observe.command import ProcessRunner
from hostkeeper_observe.health import HttpHealthClient, TcpConnect
from hostkeeper_observe.limits import Digest
from hostkeeper_observe.observe import Current, Observation, ObserveOptions, ServiceInput
from hostkeeper_observe.beat import beat_health
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import Deadline, ExpectedExe, HealthClient, ProcessProbe, ServiceManager
from hostkeeper_observe.proc import ProcProbe, digest_open_file
from hostkeeper_observe.systemd import SystemdManager
from hostkeeper_proto.agent import Health
from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps._text import trim
from hostkeeper_steps.layout import Layout

from hostkeeper_daemon_mac.launchd_plist import plist_program
from hostkeeper_launchd.unit_control import PLIST_SUFFIX

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.installed import CURRENT, linked_version
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.reply import ServiceStatus
from hostkeeper_daemon.target_manifest import manifest as read_manifest

comptime SHOW_DEADLINE_MS: UInt64 = 5000
"""How long one `systemctl show`, or one `rc-service <service> status` on OpenRC, may take, in milliseconds."""

comptime SHOW_OUTPUT_CAP: Int = 64 * 1024
"""How many bytes of a `systemctl show` (or an `rc-service` status) answer are read."""

comptime PROC = "/proc"
"""The `/proc` tree of the host."""

comptime LAUNCH_DAEMONS = "Library/LaunchDaemons"
"""Where a `.pkg` puts its jobs' plists, relative to its tree (read by H29)."""

comptime _EXEC_START = "ExecStart="
comptime _PREFIXES = "-@+!:"
"""The characters systemd reads as prefixes of a command, before its path."""


def status_deadline() -> Deadline:
    """How long each probe of a status read may wait, to connect and for each read after that: one second each."""
    return Deadline(1000, 1000)


def service_input(
    packages: String, binaries: String, own: HostkeeperVersion, service: ServiceName
) -> Optional[ServiceInput]:
    """The part of `service` the observer reads: the version `current` names as the recorded version, and the manifest of that
    version. `None` when there is no `current`, or its manifest does not load for `own`.

    For the daemon's own service, `hostkeeper`, the recorded version is the one `current` of the binary directory `binaries`
    names, the binary its unit starts, when it names one: the package's `current` names the release the last update placed,
    which is not the binary that runs between the switch and the restart, nor after a fallback put the previous binary
    back."""
    var linked = linked_version(packages, service, CURRENT)
    if not linked:
        return Optional[ServiceInput]()
    var version = linked.value().copy()
    var dir = join(join(packages, service.as_str()), version.as_str())
    var expected = Expected(service.copy(), version.copy(), Platform.current())
    var manifest: Manifest
    try:
        manifest = read_manifest(dir, expected, own)
    except:
        return Optional[ServiceInput]()
    var recorded = version.as_str()
    if service.as_str() == SELF_SERVICE:
        try:
            var started = Layout.new(binaries).current()
            if started:
                recorded = started.value().copy()
        except:
            pass
    return Optional[ServiceInput](
        ServiceInput(service.as_str(), Optional[Current](Current.from_manifest(manifest)), Optional[String](recorded^))
    )


def observe[
    M: ServiceManager, P: ProcessProbe, H: HealthClient, E: ExpectedExe
](
    observer: Observer[M, P, H, E], packages: String, binaries: String, own: HostkeeperVersion, service: ServiceName
) -> Optional[Observation]:
    """One observation of `service`, `None` when it has no input (`service_input`)."""
    var input = service_input(packages, binaries, own, service)
    if not input:
        return Optional[Observation]()
    return Optional[Observation](observer.observe(input.value(), status_deadline()))


def service_health(status: ServiceStatus) -> Optional[Tuple[Health, Optional[String]]]:
    """The health of the service `status` describes, and its version, as `beat_health` maps its observation (the heartbeat then
    sends an unmonitored service with no health URL as healthy); `None` when it was not observed."""
    if not status.observation:
        return Optional[Tuple[Health, Optional[String]]]()
    return Optional[Tuple[Health, Optional[String]]](beat_health(status.observation.value()))


struct SealedExe(ExpectedExe, Copyable, Movable):
    """The digests of the executables sealed with each version, read from the package tree at `packages`: the file the first
    `[units] run` unit of the version starts, named by the `ExecStart=` of its unit file in the extracted tree (the template's
    file for an instance), and the file at that path under the tree (`repository_exe`).

    A version has no digest when it has no seal (`<version>.seal`) or no `target.json`, its manifest does not load, it runs no
    unit, the command is not an absolute path of plain names, or the file cannot be read.

    Given the daemon's binary directory (`with_binary_dir`), a version of the service `hostkeeper` is instead the file
    `versions/<version>` of that directory: the copy of the release's binary the self-update staged (or the first binary the
    deb seeded), which the daemon's unit starts through the directory's `current`, whether or not the package of that version
    is still installed. It has no digest when that file cannot be read."""

    var packages: String
    """The package directory."""
    var own: HostkeeperVersion
    """The version of the daemon, which a manifest's `min_hostkeeper` is read against."""
    var binaries: Optional[String]
    """The daemon's binary directory (`<state-dir>/hostkeeper/bin`), when the service `hostkeeper` is found there."""

    def __init__(out self, packages: String, own: HostkeeperVersion):
        """The sealed executables under `packages`, for a daemon of version `own`."""
        self.packages = packages.copy()
        self.own = own.copy()
        self.binaries = Optional[String]()

    def with_binary_dir(var self, binary_dir: String) -> Self:
        """The same sealed executables, the service `hostkeeper`'s found in the binary directory `binary_dir`."""
        self.binaries = Optional[String](binary_dir.copy())
        return self^

    def exe_path(self, service: String, version: String) -> Optional[String]:
        """Where the executable of `version` of `service` is."""
        var name: ServiceName
        var number: Version
        try:
            name = ServiceName.parse(service)
            number = Version.parse(version)
        except:
            return Optional[String]()
        if self.binaries and service == SELF_SERVICE:
            var layout = Layout.new(self.binaries.value())
            try:
                return Optional[String](layout.program_path(number.as_str()))
            except:
                return Optional[String](layout.version_path(number.as_str()))
        var expected = Expected(name^, number^, Platform.current())
        var service_dir = join(self.packages, service)
        var sealed = False
        try:
            var seal = stat_follow(join(service_dir, version + ".seal"))
            sealed = Bool(seal) and seal.value().kind == FileKind.REGULAR
        except:
            sealed = False
        if not sealed:
            return Optional[String]()
        return repository_exe(join(service_dir, version), expected, self.own)

    def digest(self, service: String, version: String) -> Optional[Digest]:
        var path = self.exe_path(service, version)
        if not path:
            return Optional[Digest]()
        var fd: OwnedFd
        try:
            fd = openat(at_cwd(), path.value(), OpenFlags.READ_ONLY)
        except:
            return Optional[Digest]()
        try:
            return Optional[Digest](digest_open_file(fd))
        except:
            return Optional[Digest]()


def repository_exe(dir: String, expected: Expected, own: HostkeeperVersion) -> Optional[String]:
    """Where the executable of the repository version in `dir` is (packages-lifecycle.md section 6.6): the first `run` unit's
    file in the extracted tree (`tree/usr/lib/systemd/system/<unit>` or `tree/lib/systemd/system/<unit>`, the template's for an
    instance), its `ExecStart=` program an absolute path of plain names that the package installs, and the file at that path
    under `tree/`: for a `.deb` that installs `/usr/bin/x`, `tree/usr/bin/x`."""
    var manifest: Manifest
    try:
        manifest = read_manifest(dir, expected, own)
    except:
        return Optional[String]()
    if len(manifest.run) == 0:
        return Optional[String]()
    var unit = manifest.run[0].copy()
    var template = Optional[String]()
    try:
        template = UnitName.of(expected.name.as_str(), unit, False).template()
    except:
        template = Optional[String]()
    var tree = join(dir, String(TREE))
    var files = List[String]()
    files.append(unit.copy())
    if template:
        files.append(template.value().copy())
    var found = Optional[String]()
    for i in range(len(files)):
        found = unit_file(tree, files[i])
        if found:
            break
    var program = Optional[String]()
    if found:
        var text: String
        try:
            text = read_text(join(tree, found.value()))
        except:
            return Optional[String]()
        program = exec_start(text)
    else:
        # A `.pkg` has no unit file: the job's plist under `Library/LaunchDaemons` names the program.
        var plist: String
        try:
            plist = read_text(join(join(tree, String(LAUNCH_DAEMONS)), unit + PLIST_SUFFIX))
        except:
            return Optional[String]()
        program = plist_program(plist)
    if not program:
        return Optional[String]()
    var rest = _plain_rest(program.value())
    if not rest:
        return Optional[String]()
    return Optional[String](join(tree, rest.value()))


def exec_start(text: String) -> Optional[String]:
    """The program of the first `ExecStart=` line of a systemd unit: its first word, without the prefixes systemd reads before
    it."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    var at = 0
    while at < n:
        var end = at
        while end < n and bytes[end] != 10:
            end += 1
        var stop = end
        if stop > at and bytes[stop - 1] == 13:
            stop -= 1
        var line = trim(String(text[byte=at:stop]))
        at = end + 1
        if not line.startswith(_EXEC_START):
            continue
        var rest = String(line[byte = String(_EXEC_START).byte_length() : line.byte_length()])
        var head = rest.as_bytes()
        var from_ = 0
        while from_ < len(head) and _is_prefix(head[from_]):
            from_ += 1
        var words = trim(String(rest[byte = from_ : rest.byte_length()]))
        var chars = words.as_bytes()
        var word_end = 0
        while word_end < len(chars) and not _is_blank(chars[word_end]):
            word_end += 1
        if word_end == 0:
            return Optional[String]()
        return Optional[String](String(words[byte=0:word_end]))
    return Optional[String]()


def _is_prefix(byte: UInt8) -> Bool:
    """Whether `byte` is one of the characters systemd reads as a prefix of a command."""
    var prefixes = _PREFIXES.as_bytes()
    for i in range(len(prefixes)):
        if prefixes[i] == byte:
            return True
    return False


def _is_blank(byte: UInt8) -> Bool:
    """Whether `byte` is ASCII white space."""
    return byte == 32 or (byte >= 9 and byte <= 13)


def is_plain(path: String) -> Bool:
    """Whether `path` is one or more plain names: no `..`, no `.` first, nothing absolute. Empty parts and a `.` after the
    first name are no components, as `Path::components` reads them."""
    return Bool(_plain_names(path))


def _plain_names(path: String) -> Optional[List[String]]:
    """The names of `path` when it is plain, `None` otherwise."""
    var names = List[String]()
    var parts = path.split("/")
    for i in range(len(parts)):
        var part = String(parts[i])
        if part.byte_length() == 0:
            continue
        if part == ".":
            if len(names) == 0:
                return Optional[List[String]]()
            continue
        if part == "..":
            return Optional[List[String]]()
        names.append(part^)
    if len(names) == 0:
        return Optional[List[String]]()
    return Optional[List[String]](names^)


def _plain_rest(program: String) -> Optional[String]:
    """The program as a path under the tree: what follows the root of an absolute path, when that is plain."""
    if not program.startswith("/"):
        return Optional[String]()
    var names = _plain_names(program)
    if not names:
        return Optional[String]()
    var out = String()
    var list = names.value().copy()
    for i in range(len(list)):
        if i > 0:
            out += "/"
        out += list[i]
    return Optional[String](out^)


struct OwnService(Copyable, Equatable, Movable, Writable):
    """How the daemon itself runs on its host: the unit it runs as, which the platform's adapters name, and the binary
    directory that unit starts `current` of."""

    var unit: String
    """The unit the daemon runs as: `hostkeeper.service`."""
    var binary_dir: String
    """`<state-dir>/hostkeeper/bin`."""

    def __init__(out self, unit: String, binary_dir: String):
        self.unit = unit.copy()
        self.binary_dir = binary_dir.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.unit == other.unit and self.binary_dir == other.binary_dir

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("OwnService { unit: ", debug_str(self.unit), ", binary_dir: ", debug_str(self.binary_dir), " }")


comptime HostObserver = Observer[SystemdManager[ProcessRunner], ProcProbe, HttpHealthClient[TcpConnect], SealedExe]
"""The observer of a Linux host: `systemctl show` for the units, `/proc` for the processes, TCP to the loopback for health."""


def systemd_manager() -> SystemdManager[ProcessRunner]:
    """The host's systemd: `systemctl show`, bounded in time and output."""
    return SystemdManager[ProcessRunner](ProcessRunner(SHOW_OUTPUT_CAP), SHOW_DEADLINE_MS)


def proc_probe() -> ProcProbe:
    """The host's `/proc`."""
    return ProcProbe(String(PROC))


def observer_with[
    M: ServiceManager, P: ProcessProbe
](
    var manager: M, var process: P, packages_dir: String, own: HostkeeperVersion, own_service: OwnService
) -> Observer[M, P, HttpHealthClient[TcpConnect], SealedExe]:
    """The observer of a host whose units `manager` reads and whose processes `process` reads: otherwise as `host_observer`.
    The service `hostkeeper` is observed through `own_service`'s unit when its manifest names none, and its version confirmed
    against the file in `own_service`'s binary directory. Making it reads nothing."""
    var expected = SealedExe(packages_dir, own).with_binary_dir(own_service.binary_dir)
    var observer = Observer[M, P, HttpHealthClient[TcpConnect], SealedExe](
        manager^, process^, HttpHealthClient[TcpConnect](TcpConnect()), expected^, ObserveOptions()
    )
    var units = List[String]()
    units.append(own_service.unit.copy())
    return observer.with_run_of(String(SELF_SERVICE), units^)


def host_observer(packages_dir: String, own: HostkeeperVersion, own_service: OwnService) -> HostObserver:
    """The observer of a Linux host that runs as `own_service`, over the executables sealed under `packages_dir`, for a daemon
    of version `own`. Making it reads nothing."""
    return observer_with(systemd_manager(), proc_probe(), packages_dir, own, own_service)
