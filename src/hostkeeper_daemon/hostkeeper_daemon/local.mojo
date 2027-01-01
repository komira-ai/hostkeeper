# =============================================================================
# local.mojo -- the verbs root runs on the host itself, with no coordinator, no network and no daemon: `hostkeeper activate`,
# `hostkeeper pin`, `hostkeeper unpin` and `hostkeeper renew`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/local.rs lines 172 to 429 (`main`, `activate_with`, `Local`, `open`, `KeepAll`, `said`,
# `holder`, `activate_on`, `pin`, `unpin`); `renew` is `local_renew`'s (a seam until H18).
#
#   - `activate --service S --version V [--pin]` switches `S` to `V`, a version the host keeps, with no fetch (`verbs_activate`).
#     It takes the state directory's lock, so it runs only where no daemon runs, and it says which process holds the lock when
#     one does.
#   - `pin` writes the pin of a service at a version the host keeps; `unpin` removes it. Neither needs the lock.
#
# Deviations from the Rust:
#   * `AdaptersOf` (a closure that makes the adapters once the config is loaded and the lock held) is the trait `PortsMaker`
#     with the associated `Ports`: `make` builds the whole bundle (`host_parts`, then the platform's `host`) and `open` asks
#     it after the lock is taken. The production makers are `SystemdHost` and `OpenrcHost`; a test gives its own.
#   * `KeepAll` (a `Prune` that deletes nothing) is not a type: `LayoutPrune.nothing()` is, and the production makers put
#     it in the bundle they build (a test's maker gives its own bundle with a prune that deletes nothing, as the Rust test
#     ports do).
#   * The platform is chosen by a branch at the top of `main` (a macOS host on a build that is not for macOS is answered
#     `no_adapters`, as the Rust Linux build answers it, but before the lock is taken, where Rust takes the lock first), each arm
#     calling `activate_with` over one maker (`SystemdHost`, `OpenrcHost`, `LaunchdHost`), so `Daemon[P]` is never a
#     runtime-polymorphic value.
#   * `Local` is a value that ends with `close()`, which drops the daemon first and then releases the lock, as the Rust fields
#     drop in order.
#   * Output goes through `Stream`s (`&mut dyn Write`); a write error is dropped, as `drop(writeln!(..))` does.
#   * `said` and `holder` are public, so the tests of the locked texts need not run a daemon. The pid of `holder` is read from the
#     lock file as the Rust reads it (trimmed, `parse::<u32>`), so the Mojo daemon's fixed-width `{pid:010}` text and the Rust
#     daemon's bare pid both read.
# =============================================================================

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.names import ServiceName
from hostkeeper_hook import VerdictKind
from hostkeeper_launchd.launcher import SystemPace
from hostkeeper_launchd.launchctl import LaunchctlProcess
from hostkeeper_observe.command import ProcessRunner
from hostkeeper_steps._sys import IoError, join, read_text
from hostkeeper_steps.layout import Layout

from hostkeeper_daemon.adapters import SYSTEMCTL_OUTPUT_CAP
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.host_files import HostFiles
from hostkeeper_daemon.host_ports import host_parts
from hostkeeper_daemon.installed import CURRENT, PREVIOUS, linked_version
from hostkeeper_daemon.local_args import ActivateArgs, LocalVerb, PinArgs, UnpinArgs
from hostkeeper_daemon.local_renew import renew
from hostkeeper_daemon.observer import SHOW_OUTPUT_CAP
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.pin import remove as remove_pin
from hostkeeper_daemon.pin import write as write_pin
from hostkeeper_daemon.platform import HostPlatform, PlatformKind, check_supported
from hostkeeper_daemon.ports import DaemonPorts, Dirs
from hostkeeper_daemon.ports_launchd import LaunchdPorts, host_launchd_ports
from hostkeeper_daemon.ports_openrc import OpenrcPorts
from hostkeeper_daemon.ports_systemd import SystemdPorts
from hostkeeper_daemon.prune import LayoutPrune
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.stamp import VERSION
from hostkeeper_daemon.start import load_config
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.state_lock import StateLock, lock_state_dir
from hostkeeper_daemon.streams import Stream, Streams
from hostkeeper_daemon.verbs_activate import activate as activate_verb
from hostkeeper_daemon.verbs_activate import kept, listing

comptime EXIT_REFUSED: UInt8 = 1
"""The exit status of a local verb that was refused or failed (the hook contract's `EXIT_FAILURE`)."""

comptime NOT_ENROLLED = "not_enrolled"
"""The token `renew` refuses a host that holds no certificate with."""


trait PortsMaker(Copyable, Movable, Deinitable):
    """The host's ports, made once the config is loaded and the state directory's lock is held (Rust's `AdaptersOf`)."""

    comptime Ports: DaemonPorts

    def make(
        self, config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
    ) raises StartError -> Self.Ports:
        """The ports of the host, over its files, with a prune that keeps every version."""
        ...


struct SystemdHost(PortsMaker, Copyable, Movable):
    """The ports of a Linux host under systemd, as the daemon runs them, its prune keeping every version."""

    comptime Ports = SystemdPorts[ProcessRunner]

    def __init__(out self):
        pass

    def make(
        self, config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
    ) raises StartError -> Self.Ports:
        var parts = host_parts(config, settings, files, own_version)
        var ports = SystemdPorts[ProcessRunner].host(settings, own_version, parts, ProcessRunner(SYSTEMCTL_OUTPUT_CAP))
        ports.prune = LayoutPrune.nothing()
        return ports^


struct OpenrcHost(PortsMaker, Copyable, Movable):
    """The ports of an Alpine host under OpenRC, as the daemon runs them, its prune keeping every version."""

    comptime Ports = OpenrcPorts[ProcessRunner, ProcessRunner]

    def __init__(out self):
        pass

    def make(
        self, config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
    ) raises StartError -> Self.Ports:
        var parts = host_parts(config, settings, files, own_version)
        var ports = OpenrcPorts[ProcessRunner, ProcessRunner].host(
            settings,
            own_version,
            parts,
            ProcessRunner(SYSTEMCTL_OUTPUT_CAP),
            ProcessRunner(SHOW_OUTPUT_CAP),
        )
        ports.prune = LayoutPrune.nothing()
        return ports^


struct LaunchdHost(PortsMaker, Copyable, Movable):
    """The ports of a Mac under launchd, as the daemon runs them, its prune keeping every version. A one-verb daemon does not keep
    the Mac awake or change macOS's settings: that is the daemon's start."""

    comptime Ports = LaunchdPorts[LaunchctlProcess, ProcessRunner, SystemPace]

    var platform: HostPlatform
    """The platform whose plist directory the unit control reads: a Mac's."""

    def __init__(out self):
        self.platform = HostPlatform.macos()

    def __init__(out self, var platform: HostPlatform):
        self.platform = platform^

    def make(
        self, config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
    ) raises StartError -> Self.Ports:
        var parts = host_parts(config, settings, files, own_version)
        var ports = host_launchd_ports(self.platform.copy(), settings, own_version, parts)
        ports.prune = LayoutPrune.nothing()
        return ports^


struct Local[P: DaemonPorts](Movable):
    """A daemon put together for one verb: no boot work, no loop, and its state directory's lock held until `close`."""

    var daemon: Daemon[Self.P]
    var _lock: StateLock

    def __init__(out self, var daemon: Daemon[Self.P], var lock: StateLock):
        self.daemon = daemon^
        self._lock = lock^

    def close(deinit self):
        """Ends the verb: the daemon is dropped first, then the lock is released (the last use of a `Local`, so the lock outlives
        the verb)."""
        var daemon = self.daemon^
        _ = daemon^
        self._lock^.release()


def run_local(verb: LocalVerb, streams: Streams) -> UInt8:
    """Runs `verb` on this host to its exit status, writing to standard output and error (or the streams given)."""
    return run_local_for(HostPlatform.host().kind, HostFiles.host(), verb, streams)


def run_local_for(kind: PlatformKind, files: HostFiles, verb: LocalVerb, streams: Streams) -> UInt8:
    """`run_local` on a host of the platform `kind` that keeps its files as `files` (what `run_local` reads from the host)."""
    if verb.kind == LocalVerb.ACTIVATE:
        ref args = verb.activate.value()
        if kind == PlatformKind.LINUX:
            return activate_with(args, args.settings(), files, SystemdHost(), streams.out, streams.err)
        try:
            check_supported(kind)
        except unsupported:
            return said(unsupported, streams.err)
        if kind == PlatformKind.OPENRC:
            return activate_with(args, args.settings(), files, OpenrcHost(), streams.out, streams.err)
        return activate_with(args, args.settings(), files, LaunchdHost(), streams.out, streams.err)
    if verb.kind == LocalVerb.PIN:
        return pin(verb.pin.value(), streams.out, streams.err)
    if verb.kind == LocalVerb.UNPIN:
        return unpin(verb.unpin.value(), streams.out, streams.err)
    return renew(verb.renew.value(), streams.out, streams.err)


def own_version_of(text: String) raises StartError -> HostkeeperVersion:
    """The daemon's own version, read from `text` (its build's `VERSION`): `StartError.own_version` when it is not
    major.minor.patch."""
    try:
        return HostkeeperVersion.parse(text)
    except bad:
        raise StartError.own_version(String(bad))


def activate_with[
    M: PortsMaker
](
    args: ActivateArgs, settings: Settings, files: HostFiles, maker: M, sout: Stream, err: Stream
) -> UInt8:
    """`hostkeeper activate` with the daemon of `settings` (`open`): its result said on `sout` or `err`, and its exit status."""
    try:
        var own = own_version_of(VERSION)
        var local = open(settings, files, own, maker)
        var code = activate_on(local.daemon, args, sout, err)
        local^.close()
        return code
    except error:
        return said(error, err)


def open[
    M: PortsMaker
](
    settings: Settings, files: HostFiles, own_version: HostkeeperVersion, maker: M
) raises StartError -> Local[M.Ports]:
    """The daemon of `settings` put together for one verb: the daemon config loaded, the state directory's lock taken, and the
    host's ports made by `maker` (its prune keeps every version, since a one-verb daemon does not know the daemon's
    `--keep-versions`). The boot work of a start is not run: the daemon's next start runs it."""
    var config = load_config(settings)
    var lock = lock_state_dir(settings.state_dir)
    var ports = maker.make(config, settings, files, own_version)
    var dirs = Dirs(settings.state_dir, settings.packages_dir, settings.facts_file)
    return Local[M.Ports](Daemon[M.Ports](config, dirs, ports^, own_version), lock^)


def said(error: StartError, err: Stream) -> UInt8:
    """Says why `activate` could not begin, and gives its exit status: the daemon's pid, read from the lock file, when the
    state directory is held."""
    var line: String
    if error.kind == StartError.LOCKED:
        line = holder(error.path) + " holds " + error.path + ": stop the daemon first"
    else:
        line = String(error)
    err.put("hostkeeper activate: " + line + "\n")
    return UInt8(error.exit_code())


def holder(path: String) -> String:
    """Who holds the lock file at `path`: the pid the daemon wrote in it, when it reads (`the daemon (pid N)`), else
    `another process`."""
    var text: String
    try:
        text = read_text(path)
    except:
        return String("another process")
    var pid = _parse_u32(String(text.strip()))
    if pid:
        return "the daemon (pid " + String(pid.value()) + ")"
    return String("another process")


def _parse_u32(text: String) -> Optional[UInt64]:
    """What Rust's `str::parse::<u32>` reads: an optional `+`, then digits (leading zeros allowed), no more than a `u32` holds."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == 43:
        at = 1
    if at >= len(bytes):
        return None
    var value: UInt64 = 0
    while at < len(bytes):
        var digit = Int(bytes[at])
        if digit < 48 or digit > 57:
            return None
        value = value * 10 + UInt64(digit - 48)
        if value > 4294967295:
            return None
        at += 1
    return Optional[UInt64](value)


def activate_on[P: DaemonPorts](daemon: Daemon[P], args: ActivateArgs, sout: Stream, err: Stream) -> UInt8:
    """`hostkeeper activate` with `daemon`, which holds the state directory: its result said on `sout` or `err`, and its exit
    status."""
    var reply = activate_verb(daemon.ctx, args.service, args.version, args.pin)
    return tell_activate(daemon.ctx, args, reply, sout, err)


def tell_activate[P: DaemonPorts](ctx: Ctx[P], args: ActivateArgs, reply: Reply, sout: Stream, err: Stream) -> UInt8:
    """Says `reply`, the answer of the activate of `args` on the daemon whose context is `ctx`, on `sout` or `err`, and gives the
    exit status."""
    ref service = args.service
    var line: String
    if reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.SUCCEEDED:
        var pinned = String()
        if args.pin:
            pinned = ", pinned at " + args.version.as_str()
        var said_line = (
            service.as_str()
            + ": "
            + _link(ctx.dirs.packages, service, CURRENT)
            + " is current, "
            + _link(ctx.dirs.packages, service, PREVIOUS)
            + " previous"
            + pinned
        )
        sout.put(said_line + "\n")
        return 0
    if reply.kind == Reply.FINISHED:
        var why = String("failed")
        if reply.reason:
            why = reply.reason.value().copy()
        line = (
            "failed: "
            + why
            + ": "
            + service.as_str()
            + " is on "
            + _link(ctx.dirs.packages, service, CURRENT)
            + ", and nothing is put back"
        )
    elif reply.kind == Reply.REFUSED or reply.kind == Reply.INTERRUPTED:
        line = "refused: " + reply.cause.token() + ": " + reply.detail
    else:
        line = "refused: " + Refusal.BUSY.token()
    err.put("hostkeeper activate: " + line + "\n")
    return EXIT_REFUSED


def _link(packages: String, service: ServiceName, name: String) -> String:
    """The version the link `name` of `service` points at, or `none`."""
    var version = linked_version(packages, service, name)
    if version:
        return version.value().as_str()
    return String("none")


def pin(args: PinArgs, sout: Stream, err: Stream) -> UInt8:
    """`hostkeeper pin`: the pin written when the host keeps the version, and the exit status."""
    ref service = args.service
    if service.as_str() == SELF_SERVICE:
        var why = service.as_str() + " updates itself by its own path, which no pin holds"
        return _pin_refused(err, Refusal.SELF_SERVICE, why)
    var layout = Layout.package(join(args.packages_dir, service.as_str()))
    var held = List[String]()
    try:
        held = kept(layout)
    except:
        pass
    var found = False
    for i in range(len(held)):
        if held[i] == args.version.as_str():
            found = True
            break
    if not found:
        var why = (
            service.as_str()
            + " "
            + args.version.as_str()
            + " is not kept on this host, which keeps "
            + listing(args.packages_dir, service)
        )
        return _pin_refused(err, Refusal.NOT_KEPT, why)
    try:
        write_pin(args.state_dir, service, args.version)
    except error:
        return _pin_refused(err, Refusal.STORE_FAILED, "the pin: " + String(error))
    sout.put(service.as_str() + ": pinned at " + args.version.as_str() + "\n")
    return 0


def _pin_refused(err: Stream, refusal: Refusal, why: String) -> UInt8:
    """Says on `err` that `pin` was refused for `refusal`, and gives the exit status."""
    err.put("hostkeeper pin: refused: " + refusal.token() + ": " + why + "\n")
    return EXIT_REFUSED


def unpin(args: UnpinArgs, sout: Stream, err: Stream) -> UInt8:
    """`hostkeeper unpin`: whatever is at the pin's path removed, and the exit status."""
    ref service = args.service
    try:
        if remove_pin(args.state_dir, service):
            sout.put(service.as_str() + ": unpinned\n")
        else:
            sout.put(service.as_str() + ": not pinned\n")
        return 0
    except error:
        err.put("hostkeeper unpin: refused: " + Refusal.STORE_FAILED.token() + ": the pin: " + String(error) + "\n")
        return EXIT_REFUSED
