# =============================================================================
# systemd_command.mojo -- the command lines of the systemd step launcher: each step of a hook is a transient systemd unit, run as
# root, with `RuntimeMaxSec=` and nothing else (docs/design/hostkeeper-design.md, section 5.3). The unit is there for the timeout,
# for the kill of its whole control group, and for the capture of the exit code, the last line of standard output and the log; a
# hook's unit confines nothing. A tool run (`StepLauncher.run_tool`, docs/design/packages.md, 5.3) is the same unit, offline
# (`PrivateNetwork=yes`) unless the call is a fetch (`ToolNetwork`), and confined to the paths it may write when the call lists
# them (`ToolCall.writable`).
# =============================================================================
#
# The port of the command lines of crates/hostkeeper-steps/src/systemd.rs (lines 62-330): `command`, `additive_command`,
# `tool_command` and `stop_command` are pure functions; starting a program sits behind `Spawner`, so the launcher
# (`systemd_launcher`) runs against a fake in a test and `systemd_spawn` is the real one.
#
# The line of one step is
#
#     systemd-run --system --quiet --wait --collect --pipe --unit=updater-<service>-<step>-<generation>
#         --property=RuntimeMaxSec=<secs|infinity> -- <executable> <step> [<artifact>] --params <file>
#
# `--wait` makes `systemd-run` wait for the unit and exit with the hook's exit status (a unit ended by `RuntimeMaxSec=` exits with
# one that is not the contract's: a failed step); `--collect` makes systemd unload the unit once it has ended, failed or not, so
# its name can be used again without `systemctl reset-failed`; `--pipe` carries the hook's output through.
#
# An additive step (the hook's `uninstall`, or a `[hook] boot` step) is run as a step is, its arguments the hook command's own
# before the step's name: `<executable> <hook_args...> <step> --params <file>`, its `RuntimeMaxSec=` the call's bound (`infinity`
# for an unbounded one). A tool run has the line
#
#     systemd-run --system --quiet --wait --collect --pipe --unit=<unit>
#         --property=RuntimeMaxSec=<secs|infinity> [--property=PrivateNetwork=yes]
#         [--property=ProtectSystem=strict --property=ProtectHome=read-only
#          --property=PrivateTmp=yes --property=ReadWritePaths=<path>...]
#         [--working-directory=<dir>] [--setenv=NAME=VALUE...] -- <program> <args...>
#
# Deviations from the Rust: arguments are `String`s where Rust has `OsString` (a path that is not UTF-8 cannot be told here); a
# program is a struct over an integer with comptime constants; `unit_line` takes the `Bound` where Rust takes the rendered
# `RuntimeMaxSec=` text; the Rust `Debug` of a path in a refusal is `debug_str`; `Spawner` is a trait of handles (a copy shares
# what the spawner behind it keeps), and its `spawn` raises an `IoError` where Rust answers an `io::Result`.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.launcher import AdditiveCall, Bound, LaunchError, StepCall, ToolCall, ToolNetwork
from hostkeeper_steps.step_log import Captured

comptime SYSTEMD_RUN = "/usr/bin/systemd-run"
"""Where `systemd-run` is."""
comptime SYSTEMCTL_PATH = "/usr/bin/systemctl"
"""Where `systemctl` is."""
comptime EXIT_NOT_LOADED: Int = 5
"""What `systemctl stop` exits with for a unit that is not loaded: nothing to stop."""


struct Program(Equatable, ImplicitlyCopyable, Movable, Writable):
    """A program the launcher starts."""

    comptime SYSTEMD_RUN = Program(0)
    """`systemd-run`."""
    comptime SYSTEMCTL = Program(1)
    """`systemctl`."""
    var kind: Int
    """Which of the two."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `SystemdRun` or `Systemctl`."""
        if self.kind == 0:
            writer.write("SystemdRun")
        else:
            writer.write("Systemctl")


trait Spawner(Copyable, Deinitable, Movable):
    """Starts a program with these arguments and waits for it to end, with no input and the environment the spawner gives. A
    spawner is a handle: its copies are the one spawner."""

    def spawn(self, program: Program, args: List[String]) raises IoError -> Captured:
        """Runs `program` with `args`, reads both of its output streams to their end and answers how it ended."""
        ...


def runtime_max_sec(bound: Bound) -> String:
    """The value of `RuntimeMaxSec=` for a bound: its seconds, or `infinity` (never `0`)."""
    if bound.is_unbounded:
        return "infinity"
    return String(bound.secs)


def unit_line(
    unit: String,
    bound: Bound,
    properties: List[String],
    options: List[String],
    executable: String,
    rest: List[String],
) -> List[String]:
    """The arguments of `systemd-run` that run `executable` with `rest` in the transient unit `unit`, with `RuntimeMaxSec=` set
    from `bound`, then each of `properties` (`NAME=value`), then each of `options` (whole `systemd-run` flags), all before the
    `--`."""
    var args = List[String]()
    args.append("--system")
    args.append("--quiet")
    args.append("--wait")
    args.append("--collect")
    args.append("--pipe")
    args.append("--unit=" + unit)
    args.append("--property=RuntimeMaxSec=" + runtime_max_sec(bound))
    for i in range(len(properties)):
        args.append("--property=" + properties[i])
    for i in range(len(options)):
        args.append(options[i].copy())
    args.append("--")
    args.append(executable.copy())
    for i in range(len(rest)):
        args.append(rest[i].copy())
    return args^


def _is_absolute(path: String) -> Bool:
    """Whether `path` starts at the root (`Path::is_absolute`)."""
    return path.byte_length() > 0 and path.as_bytes()[0] == UInt8(ord("/"))


def _absolute_hook(executable: String, params: Optional[String]) raises LaunchError:
    """Nothing when the hook `executable` and the `params` file (if any) are absolute paths: the unit does not run in the
    daemon's directory."""
    if not _is_absolute(executable):
        raise LaunchError.launcher("the hook executable " + debug_str(executable) + " is not an absolute path")
    if params and not _is_absolute(params.value()):
        raise LaunchError.launcher("the params file " + debug_str(params.value()) + " is not an absolute path")


def command(call: StepCall) raises LaunchError -> List[String]:
    """The arguments of `systemd-run` that run one step: `<executable> <hook_args...> <step> [<artifact>] [--params <params>]`.
    A relative executable or params file is refused: the unit does not run in the daemon's directory."""
    _absolute_hook(call.executable, call.invocation.params)
    var rest = call.hook_args.copy()
    rest.append(call.invocation.step.name())
    if call.invocation.artifact:
        rest.append(call.invocation.artifact.value().copy())
    if call.invocation.params:
        rest.append("--params")
        rest.append(call.invocation.params.value().copy())
    return unit_line(call.unit, call.bound, List[String](), List[String](), call.executable, rest)


def additive_command(call: AdditiveCall) raises LaunchError -> List[String]:
    """The arguments of `systemd-run` that run one additive step: `<executable> <hook_args...> <step> --params <params>`,
    bounded by the call's bound (`infinity` for an unbounded one). A relative executable or params file is refused, as for
    `command`."""
    _absolute_hook(call.executable, Optional[String](call.params.copy()))
    var rest = call.hook_args.copy()
    rest.append(call.step.copy())
    rest.append("--params")
    rest.append(call.params.copy())
    return unit_line(call.unit, call.bound, List[String](), List[String](), call.executable, rest)


def literal_dollars(arg: String) -> String:
    """`arg` with each `$` doubled: systemd substitutes `$NAME` and `${NAME}` in a unit's command line from its environment when
    it runs it, and reads `$$` as one `$`, so a tool is given the text it was called with (`dpkg-query -f '${Version}'`)."""
    return arg.replace("$", "$$")


def _is_space(codepoint: Int) -> Bool:
    """Whether `char::is_whitespace` holds for the code point (Unicode `White_Space`)."""
    if codepoint >= 9 and codepoint <= 13:
        return True
    if codepoint == 32 or codepoint == 0x85 or codepoint == 0xA0 or codepoint == 0x1680:
        return True
    if codepoint >= 0x2000 and codepoint <= 0x200A:
        return True
    return codepoint == 0x2028 or codepoint == 0x2029 or codepoint == 0x202F or codepoint == 0x205F or codepoint == 0x3000


def _holds_space(text: String) -> Bool:
    """Whether `text` holds a white space character."""
    for c in text.codepoints():
        if _is_space(Int(c.to_u32())):
            return True
    return False


def _holds_nul_or_newline(text: String) -> Bool:
    """Whether `text` holds a NUL or a line feed."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == UInt8(0) or bytes[i] == UInt8(10):
            return True
    return False


def valid_env_name(name: String) -> Bool:
    """Whether `name` is `[A-Z_][A-Z0-9_]*`."""
    var bytes = name.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        var upper = b >= ord("A") and b <= ord("Z")
        var digit = b >= ord("0") and b <= ord("9")
        if not (upper or b == ord("_") or (i > 0 and digit)):
            return False
    return True


def tool_command(call: ToolCall) raises LaunchError -> List[String]:
    """The arguments of `systemd-run` that run a tool, bounded by `timeout_secs` (0 is no bound: `infinity`). After
    `RuntimeMaxSec=` come, in this order: `--property=PrivateNetwork=yes` for `ToolNetwork.OFFLINE` (none for a fetch);
    `--property=ProtectSystem=strict`, `--property=ProtectHome=read-only`, `--property=PrivateTmp=yes` and one
    `--property=ReadWritePaths=<path>` per path of `ToolCall.writable` when it is set (`ProtectSystem=strict` leaves `/home`,
    `/root` and `/run/user` writable, which `ProtectHome=read-only` takes away, and the unit gets a writable `/tmp` of its own,
    which `ProtectSystem=strict` would leave read-only: apt runs `gpgv` with its files there); `--working-directory=<dir>`;
    one `--setenv=NAME=VALUE` per pair of `ToolCall.env`, in order; then `--`, the program and its arguments, each `$` of an
    argument doubled.

    Refused as `LaunchError.launcher`: a relative program, working directory or writable path, a writable path with white space
    in it (`ReadWritePaths=` would read it as two paths), an environment name that is not `[A-Z_][A-Z0-9_]*`, a value with a NUL
    or a newline, and a fetch with `ToolCall.writable` none."""
    if not _is_absolute(call.program):
        raise LaunchError.launcher("the tool " + debug_str(call.program) + " is not an absolute path")
    if call.network == ToolNetwork.FETCH and not call.writable:
        raise LaunchError.launcher("a tool that fetches must run confined, with a writable list")
    var properties = List[String]()
    if call.network == ToolNetwork.OFFLINE:
        properties.append("PrivateNetwork=yes")
    if call.writable:
        properties.append("ProtectSystem=strict")
        properties.append("ProtectHome=read-only")
        properties.append("PrivateTmp=yes")
        var paths = call.writable.value().copy()
        for i in range(len(paths)):
            if not _is_absolute(paths[i]):
                raise LaunchError.launcher("the writable path " + debug_str(paths[i]) + " is not an absolute path")
            if _holds_space(paths[i]):
                raise LaunchError.launcher("the writable path " + debug_str(paths[i]) + " holds whitespace")
            properties.append("ReadWritePaths=" + paths[i])
    var options = List[String]()
    if call.working_dir:
        var dir = call.working_dir.value().copy()
        if not _is_absolute(dir):
            raise LaunchError.launcher("the working directory " + debug_str(dir) + " is not an absolute path")
        options.append("--working-directory=" + dir)
    for i in range(len(call.env)):
        var name = call.env[i].name.copy()
        var value = call.env[i].value.copy()
        if not valid_env_name(name):
            raise LaunchError.launcher("the environment name " + debug_str(name) + " is not [A-Z_][A-Z0-9_]*")
        if _holds_nul_or_newline(value):
            raise LaunchError.launcher(
                "the value of the environment variable " + name + " holds a NUL or a newline"
            )
        options.append("--setenv=" + name + "=" + value)
    var bound = Bound.unbounded()
    if call.timeout_secs != 0:
        bound = Bound(False, call.timeout_secs)
    var rest = List[String]()
    for i in range(len(call.args)):
        rest.append(literal_dollars(call.args[i]))
    return unit_line(call.unit, bound, properties, options, call.program, rest)


def stop_command(unit: String) -> List[String]:
    """The arguments of `systemctl` that stop a unit and wait for it to end."""
    var args = List[String]()
    args.append("stop")
    args.append("--system")
    args.append(unit.copy())
    return args^
