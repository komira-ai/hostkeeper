# =============================================================================
# keep_awake.mojo -- a Mac that builds must never sleep: the power settings the start of its daemon makes.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/keep_awake.rs. At its start a Mac's daemon sets the host's power management so that it
# stays awake, as a built-in host setting with no per-host config (`keep_awake` of the daemon config turns it off; the default is
# on).
#
# The start reads the host's power settings with `pmset -g custom` (`read_args`), which lists the settings of each power source
# (`Battery Power:`, `AC Power:`; a desktop has the second alone) as indented lines of a key and a value. `plan` compares them with
# `WANTED`: `sleep`, `disksleep`, `standby`, `autopoweroff` and `powernap` are 0, `autorestart` is 1 (the Mac starts again after a
# power loss) and `womp` is 1 (the Mac wakes for network access). `displaysleep` is left as it is. A key the host does not list is
# never set, and a key every power source already has at its value is not touched, so a Mac that is set up gets no command at
# all. What differs is changed by one `pmset -a` command (`args`), and each change is logged once, with the value it replaced. A
# `pmset` that cannot be run or that fails is logged as an error and the start goes on: the host is as it was.
#
# Deviations from the Rust:
#   * `at_start` takes no platform kind: the daemon's start calls it for a Mac only (`mac_start`).
#   * Words are split at ASCII white space (`pmset` writes nothing else).
# Not ported: nothing.
# =============================================================================

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_install._text import lines
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlOutput, LaunchctlProcess

from hostkeeper_daemon_mac._numbers import parse_u32
from hostkeeper_daemon_mac.say import Say, StderrSay
from hostkeeper_daemon_mac.tool_text import did_not_run, ended_with

comptime PMSET = "/usr/bin/pmset"
"""The tool that reads and sets the power settings."""
comptime PMSET_DEADLINE_SECS: UInt64 = 30
"""How long `pmset` may run before it is killed and the setting is not made."""


struct Wanted(Copyable, Movable):
    """A setting a build Mac has: its key and its value."""

    var key: String
    var value: Int

    def __init__(out self, key: String, value: Int):
        self.key = key.copy()
        self.value = value


def wanted() -> List[Wanted]:
    """The settings a build Mac has, in the order they are set."""
    var out = List[Wanted]()
    out.append(Wanted("sleep", 0))
    out.append(Wanted("disksleep", 0))
    out.append(Wanted("standby", 0))
    out.append(Wanted("autopoweroff", 0))
    out.append(Wanted("powernap", 0))
    out.append(Wanted("autorestart", 1))
    out.append(Wanted("womp", 1))
    return out^


def read_args() -> List[String]:
    """The arguments of the read: `-g custom`."""
    var args = List[String]()
    args.append("-g")
    args.append("custom")
    return args^


struct Change(Copyable, Equatable, Movable, Writable):
    """A setting to change."""

    var key: String
    var from_: String
    """The value of the first power source whose value is not the wanted one, as written."""
    var to: Int

    def __init__(out self, key: String, from_: String, to: Int):
        self.key = key.copy()
        self.from_ = from_.copy()
        self.to = to

    def line(self) -> String:
        """The log line of the change: its key and both values."""
        return "level=info keep_awake: pmset " + self.key + " was " + self.from_ + ", set to " + String(self.to)

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.from_ == other.from_ and self.to == other.to

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Change { key: ", self.key, ", from: ", self.from_, ", to: ", self.to, " }")


def args(changes: List[Change]) -> Optional[List[String]]:
    """The one `pmset -a <key> <value> ...` command that makes `changes`; none when there are none."""
    if len(changes) == 0:
        return Optional[List[String]]()
    var out = List[String]()
    out.append("-a")
    for change in changes:
        out.append(change.key.copy())
        out.append(String(change.to))
    return Optional[List[String]](out^)


def _is_space(b: UInt8) -> Bool:
    return b == 0x20 or b == 0x09 or b == 0x0A or b == 0x0B or b == 0x0C or b == 0x0D


def _words(text: String) -> List[String]:
    """The words of `text`, split at white space."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = -1
    for i in range(len(bytes)):
        if _is_space(bytes[i]):
            if start >= 0:
                out.append(String(text[byte=start:i]))
                start = -1
        elif start < 0:
            start = i
    if start >= 0:
        out.append(String(text[byte=start : len(bytes)]))
    return out^


def _wrong_value(custom: String, key: String, to: Int) -> Optional[String]:
    """The first value of `key` in an indented line of `custom` that is not the number `to`."""
    for line in lines(custom):
        var bytes = line.as_bytes()
        if len(bytes) == 0 or not _is_space(bytes[0]):
            continue
        var words = _words(line)
        if len(words) == 0 or words[0] != key:
            continue
        var value = String()
        if len(words) > 1:
            value = words[1].copy()
        if parse_u32(value, 10) != to:
            return Optional[String](value^)
    return Optional[String]()


def plan(custom: String) -> List[Change]:
    """What differs between the `pmset -g custom` output `custom` and `wanted()`: the keys the host lists, at a value another than
    wanted in some power source."""
    var changes = List[Change]()
    for want in wanted():
        var wrong = _wrong_value(custom, want.key, want.value)
        if wrong:
            changes.append(Change(want.key, wrong.value(), want.value))
    return changes^


def at_start[
    L: Launchctl, S: Say
](config: DaemonConfig, pmset: L, say: S) -> List[Change]:
    """Sets the power settings of a Mac: nothing when the config turns `keep_awake` off (said once); otherwise reads them, and
    makes what differs with one `pmset -a` command, saying each change. A `pmset` that fails or does not run is said as an error
    and no change is reported."""
    if not config.keep_awake:
        say.say("level=info keep_awake: is off in the config; the power settings are not touched")
        return List[Change]()
    var read = String()
    try:
        var output = pmset.run(read_args())
        if not output.code or output.code.value() != 0:
            say.say(ended_with("level=error keep_awake: pmset", "-g custom", output))
            return List[Change]()
        read = output.stdout_text()
    except error:
        say.say(did_not_run("level=error keep_awake: pmset", "-g custom", error, PMSET_DEADLINE_SECS))
        return List[Change]()
    var changes = plan(read)
    var command = args(changes)
    if not command:
        return List[Change]()
    var joined = " ".join(command.value())
    try:
        var output = pmset.run(command.value())
        if output.code and output.code.value() == 0:
            for change in changes:
                say.say(change.line())
            return changes^
        say.say(ended_with("level=error keep_awake: pmset", joined, output))
    except error:
        say.say(did_not_run("level=error keep_awake: pmset", joined, error, PMSET_DEADLINE_SECS))
    return List[Change]()


def at_host_start(config: DaemonConfig) -> List[Change]:
    """`at_start` over the host's `pmset`, saying each line on standard error as `hostkeeper daemon: <line>`."""
    return at_start(config, LaunchctlProcess(PMSET, PMSET_DEADLINE_SECS * 1000), StderrSay())
