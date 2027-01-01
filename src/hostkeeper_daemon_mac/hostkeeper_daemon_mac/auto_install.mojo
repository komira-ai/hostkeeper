# =============================================================================
# auto_install.mojo -- a Mac's own automatic install of macOS updates, turned off at the start of the daemon.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/auto_install.rs. macOS installs a macOS update on its own when the key
# `AutomaticallyInstallMacOSUpdates` of `/Library/Preferences/com.apple.SoftwareUpdate` says so; a build Mac restarted by that
# at the wrong moment fails a build, and an update the daemon did not plan is not one it can verify. The start reads the key with
# `defaults read` and, unless it already reads `0`, writes it false with `defaults write ... -bool false`, then says in one line
# what it replaced (`unset` when the key was not there). A `defaults` that cannot run, or that fails, is said as an error and the
# start goes on: nothing here stops a daemon.
#
# Deviations from the Rust:
#   * `at_start` takes no platform kind: the daemon's start calls it for a Mac only (`mac_start`), where the Rust's returned
#     early for another kind, and `defaults` is a `Launchctl` of the daemon's choosing.
#   * `from` is `from_`, the word being Mojo's.
# Not ported: nothing.
# =============================================================================

from hostkeeper_install._text import trim
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlError, LaunchctlOutput, LaunchctlProcess

from hostkeeper_daemon_mac.say import Say, StderrSay
from hostkeeper_daemon_mac.tool_text import did_not_run, ended_with

comptime DEFAULTS = "/usr/bin/defaults"
"""The tool that reads and writes a preference."""
comptime DOMAIN = "/Library/Preferences/com.apple.SoftwareUpdate"
"""The preference domain of Software Update, the file `defaults` takes without its `.plist`."""
comptime KEY = "AutomaticallyInstallMacOSUpdates"
"""The key that makes macOS install its own updates."""
comptime DEFAULTS_DEADLINE_SECS: UInt64 = 30
"""How long one `defaults` may run before it is killed."""


def read_args() -> List[String]:
    """The arguments of the read: `read <domain> <key>`."""
    var args = List[String]()
    args.append("read")
    args.append(DOMAIN)
    args.append(KEY)
    return args^


def write_args() -> List[String]:
    """The arguments of the write: `write <domain> <key> -bool false`."""
    var args = List[String]()
    args.append("write")
    args.append(DOMAIN)
    args.append(KEY)
    args.append("-bool")
    args.append("false")
    return args^


struct Change(Copyable, Equatable, Movable, Writable):
    """The value the key was set from."""

    var from_: String
    """What the key read before the write, trimmed: `1`, `true`, `unset` for a key that was not there."""

    def __init__(out self, from_: String):
        self.from_ = from_.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.from_ == other.from_

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Change { from: ", self.from_, " }")


def line(change: Change) -> String:
    """The line the start says for `change`."""
    return "level=info auto_install: " + String(KEY) + " was " + change.from_ + ", set to 0"


def at_start[L: Launchctl, S: Say](defaults: L, say: S) -> Optional[Change]:
    """Turns the key off on a Mac: reads it, and unless it reads `0` writes it false and says what it was. None when it was off
    already, or when the write did not run or failed (said as an error)."""
    var from_ = String("unset")
    try:
        var output = defaults.run(read_args())
        if output.code and output.code.value() == 0:
            var value = trim(output.stdout_text())
            if value == "0":
                return Optional[Change]()
            from_ = value^
    except error:
        say.say(did_not_run("level=error auto_install: defaults", " ".join(read_args()), error, DEFAULTS_DEADLINE_SECS))
    var command = write_args()
    try:
        var output = defaults.run(command)
        if output.code and output.code.value() == 0:
            var change = Change(from_)
            say.say(line(change))
            return Optional[Change](change^)
        say.say(ended_with("level=error auto_install: defaults", " ".join(command), output))
        return Optional[Change]()
    except error:
        say.say(did_not_run("level=error auto_install: defaults", " ".join(command), error, DEFAULTS_DEADLINE_SECS))
        return Optional[Change]()


def at_host_start() -> Optional[Change]:
    """`at_start` over the host's `defaults`, saying each line on standard error as `hostkeeper daemon: <line>`."""
    return at_start(LaunchctlProcess(DEFAULTS, DEFAULTS_DEADLINE_SECS * 1000), StderrSay())
