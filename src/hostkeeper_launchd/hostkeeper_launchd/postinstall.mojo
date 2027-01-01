# =============================================================================
# postinstall.mojo -- the `postinstall` script of the macOS installer pkg.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/postinstall.rs. The installer runs it as root once the payload is in place. It asks
# launchd whether the daemon's job is loaded (`launchctl print system/<label>`, its output discarded); a loaded job is left alone
# and the script exits 0, because an `installer -pkg` the daemon itself runs (its self-update) must not boot the running daemon
# out in the middle of its update, so the script never runs `launchctl bootout`. A job that is not loaded is enabled (a job marked
# disabled is not loaded by `bootstrap`) and then loaded, the bootstrap's status being the script's. The script writes nothing
# else: the daemon's start does what a postinstall did before.
#
# `Postinstall.pkg()` is the pkg's: the `launchctl` the Mac has and the plist the payload installs; a test gives other paths.
#
# Deviations from the Rust: none.
# =============================================================================

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import LAUNCHCTL

comptime DAEMON_CONFIG = "/etc/hostkeeper/hostkeeper.toml"
"""The daemon config the daemon reads by default, the file a Mac's daemon writes at its start from `MANAGED_CONFIG` when it is
absent."""
comptime MANAGED_CONFIG = "/Library/Managed Preferences/dev.hostkeeper.config.plist"
"""The managed preferences of the domain `dev.hostkeeper.config`, which the daemon builds `DAEMON_CONFIG` from."""
comptime MANAGED_STORES = "/Library/Managed Preferences/dev.hostkeeper.stores.plist"
"""The managed preferences of the domain `dev.hostkeeper.stores`, which the daemon's start renders as the stores file."""
comptime MANAGED_MACOS_PKG = "/Library/Managed Preferences/dev.hostkeeper.macos-pkg.plist"
"""The managed preferences of the domain `dev.hostkeeper.macos-pkg`, which the daemon's start renders as the signers file."""
comptime LAUNCH_DAEMONS = "/Library/LaunchDaemons"
"""The directory of the Mac's system launchd jobs."""


def _quoted(path: String) -> String:
    """`path` as one word of a POSIX shell: in single quotes, each `'` in it written `'\\''`."""
    return "'" + path.replace("'", "'\\''") + "'"


struct Postinstall(Copyable, Equatable, Movable):
    """The paths the `postinstall` names."""

    var launchctl: String
    """The `launchctl` program."""
    var plist: String
    """The daemon's launchd plist the pkg installed."""

    def __init__(out self, launchctl: String, plist: String):
        self.launchctl = launchctl.copy()
        self.plist = plist.copy()

    @staticmethod
    def pkg() -> Self:
        """The pkg's: `LAUNCHCTL`, and the daemon's plist in the Mac's unit directory."""
        return Self(LAUNCHCTL, String(LAUNCH_DAEMONS) + "/" + Label.daemon().as_str() + ".plist")

    def __eq__(self, other: Self) -> Bool:
        return self.launchctl == other.launchctl and self.plist == other.plist

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def script(self) -> String:
        """The text of the script; each path is quoted for the shell, so any path is passed as one word, unchanged."""
        var launchctl = _quoted(self.launchctl)
        var plist = _quoted(self.plist)
        var job = _quoted("system/" + Label.daemon().as_str())
        return (
            "#!/bin/sh\n"
            "# The hostkeeper pkg's postinstall: load the daemon's launchd job when launchd does\n"
            "# not have it loaded, and leave it alone when it does. An installer the daemon\n"
            "# itself runs (its self-update) must not boot the running daemon out, so the job is\n"
            "# never booted out here; its new plist takes effect at the next boot. A first\n"
            "# install, or a host where the job is not loaded, gets it enabled (a job marked\n"
            "# disabled is not loaded by bootstrap) and then loaded.\n"
            + launchctl
            + " print "
            + job
            + " >/dev/null 2>&1 && exit 0\n"
            + launchctl
            + " enable "
            + job
            + "\n"
            + "exec "
            + launchctl
            + " bootstrap system "
            + plist
            + "\n"
        )
