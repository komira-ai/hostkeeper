# =============================================================================
# maintenance_hook_host.mojo -- `hostkeeper maintenance-hook` on this host: the kinds of its platform, its boot id, its reboot and its run record.
# =============================================================================
#
# The port of `host_main` and `unwired_record`'s use of crates/hostkeeper-daemon/src/maintenance_hook.rs lines 240 to 358 (`registry_for` is
# `hook_linux_host`; the step, the parameters' reading and the report are `hostkeeper_daemon_maintenance.hook`). `hook_main` is what
# `cli.run_with` calls for `maintenance-hook`: the step is the word `args.step` names; the run record is the one beside the parameters file
# (`StoreRecord.beside_params`), none for `--params -`, whose `cutover` is refused (`run_record_failed`) before any kind runs and before the
# parameters are read; the kinds are the platform's (systemd and OpenRC: `linux` and `reboot`, checked by `LinuxCheck`; a Mac: `macos`, `xcode`, `probe`),
# the boot id the kernel's, the reboot the platform's (`systemctl reboot`, OpenRC's `reboot`; none on a Mac). The parameters come from the file
# or, for `-`, from standard input; the report line goes to standard output; the exit status is the outcome's (0 done, 75 deferred, 1 failed).
#
# Deviations from the Rust:
#   * `host_main(&HookArgs) -> Outcome` is `hook_main(args, streams) -> UInt8`; `hook_main_on` takes the platform, the version text, the
#     standard input and the boot id as arguments (the tests give fakes); `hook_main` gives the host's;
#   * the registry is a type parameter of one generic runner (`_run`), built by one branch per platform (`hook_linux_host`); the either/or
#     "a record or none", "a rebooter or none" are `HostRecord` and `MaybeRebooter`, so `main_with` is instantiated once per registry type;
#   * the Mac's registry is `hook_mac_host`'s (`macos`, `xcode` and `probe`; no reboot wired); its `run_dir` is `run_dir_of`: the directory of the
#     parameters file (`"."` for a bare name), none for `-`, as the Rust takes `params.parent()`;
#   * a step word that is none of the three (`cli_parse` refuses it; a direct call can give it) is said on standard error, exit `EXIT_FAILED`;
#   * a report that cannot be written does not change the outcome (`Stream.put` drops a write error, as the Rust drops it);
#   * standard input is `FdInput.stdin()`, which reads descriptor 0 until the limit or the end (the Rust's `io::stdin().take(limit)`).
# =============================================================================


from hostkeeper_config.hostkeeper_version import BadHostkeeperVersion, HostkeeperVersion
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.clock import BootIdSource

from hostkeeper_daemon_maintenance.hook import HookPorts, HookStep, main_with, unwired_record
from hostkeeper_daemon_maintenance.hook_input import FileInput, ParamsInput, STDIN_PARAMS
from hostkeeper_daemon_maintenance.hook_registry import KindSet
from hostkeeper_daemon_maintenance.hook_store import HostRecord, StoreRecord, _parent_of
from hostkeeper_daemon_maintenance.linux_rebooter import (
    HostRebooter,
    MaybeRebooter,
    host_rebooter_openrc,
    host_rebooter_systemd,
)
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner

from hostkeeper_daemon._sys import read_up_to
from hostkeeper_daemon.adapters import host_boot_id
from hostkeeper_daemon.hook_linux_host import openrc_registry, systemd_registry, unchecked_registry_at_host
from hostkeeper_daemon.hook_mac_host import mac_registry_at_host
from hostkeeper_daemon.local_args import HookArgs
from hostkeeper_daemon.platform import HostPlatform, PlatformKind
from hostkeeper_daemon.settings import EXIT_FAILED
from hostkeeper_daemon.stamp import VERSION
from hostkeeper_daemon.streams import Streams

comptime UNKNOWN_STEP = "hostkeeper maintenance-hook: unknown step "
"""What `hook_main_on` says on standard error before the word of a step it does not know (then the word and a new line)."""


struct FdInput(ParamsInput, Copyable, Movable):
    """The parameters read from a file descriptor: the process's standard input for `--params -`."""

    var fd: Int32
    """The descriptor."""

    def __init__(out self, fd: Int32):
        self.fd = fd

    @staticmethod
    def stdin() -> Self:
        """Descriptor 0."""
        return Self(Int32(0))

    def read_at_most(self, limit: Int) raises IoError -> List[UInt8]:
        """At most `limit` bytes read from the descriptor (fewer at its end); a read error is `IoError.os(errno)`."""
        var out = List[UInt8]()
        var chunk = List[UInt8]()
        while len(out) < limit:
            var n = read_up_to(self.fd, limit - len(out), chunk)
            if n < 0:
                raise IoError.os(-n)
            if n == 0:
                break
            out.extend(Span(chunk))
        return out^


comptime StdinInput = FdInput
"""The standard-input source of the hook, as `hostkeeper_daemon_maintenance.hook_input` names it."""


struct _Input[S: ParamsInput](ParamsInput, Copyable, Movable):
    """`--params`: the file it names, or `stdin` for `-`."""

    var path: String
    var stdin: Self.S

    def __init__(out self, path: String, var stdin: Self.S):
        self.path = path.copy()
        self.stdin = stdin^

    def read_at_most(self, limit: Int) raises IoError -> List[UInt8]:
        if self.path == String(STDIN_PARAMS):
            return self.stdin.read_at_most(limit)
        return FileInput(self.path).read_at_most(limit)


def _rebooter(kind: PlatformKind) -> MaybeRebooter[ProcessToolRunner]:
    """The reboot of a host of `kind`: `systemctl reboot`, OpenRC's `reboot`, none on a Mac."""
    if kind == PlatformKind.LINUX:
        return MaybeRebooter[ProcessToolRunner](Optional[HostRebooter[ProcessToolRunner]](host_rebooter_systemd()))
    if kind == PlatformKind.OPENRC:
        return MaybeRebooter[ProcessToolRunner](Optional[HostRebooter[ProcessToolRunner]](host_rebooter_openrc()))
    return MaybeRebooter[ProcessToolRunner](Optional[HostRebooter[ProcessToolRunner]]())


def _refuse_unwired(step: HookStep, streams: Streams) -> Optional[UInt8]:
    """The ending of a step that needs a run record on a host that has none (`cutover` of `--params -`), put to standard output."""
    var ending = unwired_record(step)
    if not ending:
        return Optional[UInt8]()
    streams.out.put(ending.value().line() + "\n")
    return Optional[UInt8](UInt8(ending.value().outcome.code()))


def _run[
    K: KindSet, S: ParamsInput, B: BootIdSource
](
    var kinds: K,
    var record: HostRecord,
    var rebooter: MaybeRebooter[ProcessToolRunner],
    step: HookStep,
    var input: _Input[S],
    var boot_id: B,
    streams: Streams,
) -> UInt8:
    """Runs `step` over `kinds`, reads the parameters from `input` and puts the report line to standard output."""
    var ports = HookPorts[K, HostRecord, MaybeRebooter[ProcessToolRunner], B](
        kinds^, record^, rebooter^, boot_id^
    )
    var text = String()
    var outcome = main_with(step, input, ports, text)
    streams.out.put(text)
    return UInt8(outcome.code())


def run_dir_of(params: String) -> Optional[String]:
    """The directory of the parameters file `params`, where a kind keeps what it needs between steps; none for `-`."""
    if params == String(STDIN_PARAMS):
        return None
    return _parent_of(params)


def hook_main(args: HookArgs, streams: Streams) -> UInt8:
    """`maintenance-hook` on this host: the platform, the version, standard input and boot id of the host."""
    return hook_main_on(args, streams, HostPlatform.host(), String(VERSION), FdInput.stdin(), host_boot_id())


def hook_main_on[
    S: ParamsInput, B: BootIdSource
](
    args: HookArgs, streams: Streams, platform: HostPlatform, own: String, var stdin: S, var boot_id: B
) -> UInt8:
    """The hook of a host of `platform` for a daemon of version `own`; `stdin` is read when `args.params` is `-`; the report line is
    put to `streams.out`; the status is the outcome's code."""
    var word = HookStep.from_word(args.step)
    if not word:
        streams.err.put(String(UNKNOWN_STEP) + args.step + "\n")
        return UInt8(EXIT_FAILED)
    var step = word.value()
    var beside = StoreRecord.beside_params(args.params)
    if not beside:
        var refused = _refuse_unwired(step, streams)
        if refused:
            return refused.value()
    var record = HostRecord(beside^)
    var input = _Input[S](args.params, stdin^)
    var rebooter = _rebooter(platform.kind)
    if platform.kind == PlatformKind.MACOS:
        return _run(mac_registry_at_host(run_dir_of(args.params)), record^, rebooter^, step, input^, boot_id^, streams)
    var version: HostkeeperVersion
    try:
        version = HostkeeperVersion.parse(own)
    except:
        return _run(
            unchecked_registry_at_host(platform, args.package_lock_wait_secs),
            record^,
            rebooter^,
            step,
            input^,
            boot_id^,
            streams,
        )
    if platform.kind == PlatformKind.OPENRC:
        return _run(
            openrc_registry(platform, version, args.package_lock_wait_secs),
            record^,
            rebooter^,
            step,
            input^,
            boot_id^,
            streams,
        )
    return _run(
        systemd_registry(platform, version, args.package_lock_wait_secs),
        record^,
        rebooter^,
        step,
        input^,
        boot_id^,
        streams,
    )
