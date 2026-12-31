# =============================================================================
# cli.mojo -- the command line of `hostkeeper-bootstrap` and its host: the ports a Mac provides.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/src/cli.rs (and lib.rs). Every path has the Mac's own as its default, and a flag changes it, but for
# the host certificate's and the daemon's launchd plist, which are fixed (configuration is passed as flags, never read from the environment).
# A run ends with exit status 0 when hostkeeper is installed, was already there with its job loaded, or was already there and had its job
# enabled and loaded by this run; 1 when it gave up (launchd starts the program again); and 2 for a command line that is not understood.
#
# Deviations from the Rust: the flags are komira's `cli_flags` where the Rust has clap (the help is `cli_flags`'s, in clap's layout; `--version`
# is not offered, as in the Rust); `execute` answers the exit status as an `Int` and takes the log as a port, where the Rust prints to standard
# error; the roots the downloads trust are the PEM file `/etc/ssl/cert.pem` (a Mac's system roots, read whole), where the Rust loads the system's
# DER certificates; on a Mac the three tools run through `hostkeeper_launchd`'s process runner (which `hostkeeper_install` has no Mojo runner
# for), with the deadline of each call.
#
# Not ported: nothing.
# =============================================================================

from std.sys import stderr, stdout
from std.sys.info import CompilationTarget

from cli_flags import CliError, Command, Flag, Parsed
from cli_flags.error import output_fd

from hostkeeper_bootstrap.run import (
    CONFIG_DIR,
    STAGING_DIR,
    Log,
    Paths,
    Pause,
    Ports,
    StderrLog,
    ThreadPause,
    run,
)
from hostkeeper_bootstrap.settings import FALLBACK_FILE, MANAGED_PREFERENCES
from hostkeeper_bootstrap.update_account import UPDATE_ACCOUNT_FILE
from hostkeeper_install.tools import Tool, ToolError, ToolOutput, Tools
from hostkeeper_launchd.launchctl import LaunchctlProcess
from hostkeeper_launchd.plist import INSTALLED_BINARY
from hostkeeper_package.net import HttpsTransport, Transport
from hostkeeper_steps._sys import read_text

comptime PROGRAM = "hostkeeper-bootstrap"
"""The program's name."""
comptime ROOTS_FILE = "/etc/ssl/cert.pem"
"""The PEM file of the roots a Mac trusts, which the downloads' TLS trusts alone."""
comptime U32_MAX: UInt64 = 4294967295
"""The largest `--trusted-uid`."""


def command() -> Command:
    """The flags of the program."""
    return (
        Command(String(PROGRAM), "Installs hostkeeper's signed macOS pkg and exits; the daemon then enrolls.")
        .flag(
            Flag.string(
                "managed-preferences",
                "The managed preferences of dev.hostkeeper.config: the first source of the farm values.",
            )
            .value("MANAGED_PREFERENCES")
            .default(String(MANAGED_PREFERENCES))
        )
        .flag(
            Flag.string(
                "fallback-file",
                "The settings file of a manual install: the source when there are no managed preferences.",
            )
            .value("FALLBACK_FILE")
            .default(String(FALLBACK_FILE))
        )
        .flag(
            Flag.string("config-dir", "The directory of hostkeeper.toml and macos-pkg.toml.")
            .value("CONFIG_DIR")
            .default(String(CONFIG_DIR))
        )
        .flag(
            Flag.string("staging-dir", "The root-only directory the pkg is staged in.")
            .value("STAGING_DIR")
            .default(String(STAGING_DIR))
        )
        .flag(
            Flag.unsigned("trusted-uid", "The user id that must own the settings files: root's.")
            .value("TRUSTED_UID")
            .default(String("0"))
        )
        .flag(
            Flag.string(
                "installed-binary",
                "The binary hostkeeper's pkg installs; the bootstrap does not install again when it is there.",
            )
            .value("INSTALLED_BINARY")
            .default(String(INSTALLED_BINARY))
        )
        .flag(
            Flag.string(
                "update-account-file", "The update-account file, written when the settings name the update account."
            )
            .value("UPDATE_ACCOUNT_FILE")
            .default(String(UPDATE_ACCOUNT_FILE))
        )
    )


def _paths(parsed: Parsed) raises CliError -> Paths:
    """The paths the flags name; the daemon's plist has no flag: it is the pkg's fixed path, as `pki_current` is."""
    var uid = parsed.unsigned("trusted-uid")
    if uid > U32_MAX:
        var refused = parsed.value_error("trusted-uid", String(uid) + " is not in 0..=4294967295")
        raise refused^
    var paths = Paths.host()
    paths.sources.managed = parsed.string("managed-preferences")
    paths.sources.fallback = parsed.string("fallback-file")
    paths.sources.trusted_uid = UInt32(uid)
    paths.config_dir = parsed.string("config-dir")
    paths.staging_dir = parsed.string("staging-dir")
    paths.binary = parsed.string("installed-binary")
    paths.update_account = parsed.string("update-account-file")
    return paths^


def _paths_of(args: List[String]) raises CliError -> Paths:
    return _paths(command().parse(args))


def execute[
    T: Transport, K: Tools, P: Pause, L: Log
](args: List[String], var transport: T, var tools: K, var pause: P, var log: L) -> Int:
    """One run of the program with `args` (the arguments after the program's name), against the given ports: the exit status, 0, 1 or 2."""
    var paths: Paths
    try:
        paths = _paths_of(args)
    except e:
        if output_fd(e) == 1:
            print(e.text, end="", file=stdout)
        else:
            print(e.text, end="", file=stderr)
        return e.exit_status
    var ports = Ports(transport^, tools^, pause^, log.copy())
    try:
        var outcome = run(paths, ports)
        log.line(String(outcome))
        return 0
    except gave_up:
        log.line(String(gave_up))
        return 1


struct HostTools(Tools, Copyable, Movable):
    """The Mac's `pkgutil`, `installer` and `launchctl`; on any other system, a tool that cannot be run."""

    def __init__(out self):
        pass

    def run(self, tool: Tool, args: List[String], deadline_secs: UInt64) raises ToolError -> ToolOutput:
        comptime if CompilationTarget.is_macos():
            var runner = LaunchctlProcess(tool.path(), deadline_secs * 1000)
            try:
                var output = runner.run(args)
                return ToolOutput(output.code, output.stdout.copy(), output.stderr.copy())
            except e:
                if e.kind == e.TIMED_OUT:
                    raise ToolError.timed_out(e.args)
                raise ToolError.spawn(e.args, e.why)
        else:
            raise ToolError.spawn(" ".join(args), tool.path() + " is a tool of a Mac, and this is not one")


def roots_pem(path: String) -> String:
    """The PEM text of the roots file `path`; none when it cannot be read, which no certificate is trusted for."""
    try:
        return read_text(path)
    except:
        return String()


def host_transport(path: String) -> HttpsTransport:
    """The downloads' transport: HTTPS trusting the roots of the file `path` and no others, following no redirect."""
    return HttpsTransport(roots_pem(path), 0)


def run_program[L: Log](args: List[String], roots_file: String, var log: L) -> Int:
    """The program on the host's ports: the roots of `roots_file`, the host's tools and the real pause."""
    return execute(args, host_transport(roots_file), HostTools(), ThreadPause(), log^)


def main_program(args: List[String]) -> Int:
    """The program's entry point: `run_program` on `ROOTS_FILE` and standard error."""
    return run_program(args, ROOTS_FILE, StderrLog())
