# =============================================================================
# cli.mojo -- the command line of `pxe`, the boot server of network install: `serve` (serve.mojo), `seed-image`, the seed of one
# recorded machine as a seed volume image (seed_image.mojo), and `update-hook`, the six steps of the hook the `pxe` .deb ships
# and its boot step `reconcile` (hook.mojo).
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/cli.rs, over komira's `cli_flags` where the Rust has clap:
#
#   pxe serve --mode proxy|router --address <IPv4> --dir <sealed directory>
#       --daemon-config <file> --ssh-authorized-keys <file> --coordinator <https URL>
#       --ca-file <file> --token-file <file> --user-id <n> --group-id <n>
#       [--interface <name>] [--dhcp-listen <a:p>] [--proxy-listen <a:p>] [--tftp-listen <a:p>]
#       [--http-listen <a:p>] [--dhcp-reply-to <a:p>] [--install-disk <form>=<glob>]
#       [--serial-console <port>] [--extra-partition <partition>]...
#       [--kernel-parameter <word>]... [--repositories <dir>] [--reinstall <host id>]...
#       [--tftp-timeout-ms <n>] [--settings <file>] [--notify-systemd]
#   pxe seed-image --settings <file> --dir <sealed directory> --host-id <host id> --mac <MAC>
#       --output <file> [--platform linux-x86_64|linux-arm64] [--reinstall <host id>]...
#   pxe update-hook prepare <staged release> --params <file>
#   pxe update-hook cutover|verify|rollback|cleanup|uninstall|reconcile --params <file>
#
# `serve`'s flags are declared once, in serve_flags.mojo (what each flag means is in its help text and in
# docs/operations/network-install.md, section 3); `--settings <file>` has the file's `[serve]` table expanded into flags
# appended after the command line's, so the one parser judges both. `seed-image` writes the seed `serve` would serve one
# recorded machine as an ISO 9660 image labelled `CIDATA` that holds `user-data`, `meta-data` and the platform's deb, for a USB
# stick (seed_image.mojo). The steps are run by hostkeeper's daemon as the manifest's hook command, `/usr/lib/pxe/pxe
# update-hook`, then `<step> [<staged release>] --params <file>` (hook.mojo says what each does); `--params` is the file of the
# package's `[params]` and the updater's `updater.*` keys.
#
# Exit status: 0 when `serve` stops on SIGINT or SIGTERM, an image is written (one line on standard output says what) or a
# step succeeds, 1 when the verb is refused (one line on standard error says why, as `pxe <verb>: <why>`; a refused step also
# ends its standard output with a JSON report), 75 for a step deferred, 2 for a command line that does not parse (for
# `update-hook`, one `pxe update-hook: <why>` line). `serve` logs one line per event on standard error. Configuration is flags
# and the settings file; the one thing read from the environment is systemd's `NOTIFY_SOCKET`, by `main_process`.
#
# Where this differs from the Rust:
#   * `cli_flags` reads the flags of `serve` and `seed-image` and answers `--help` and `--version`; it has no raw trailing
#     arguments, so `update-hook` is taken before it, by hand: everything after the word is the hook's own command line (a
#     first argument of `--help` or `-h` is still the parser's, which answers with the help of the verb).
#   * `--version` writes `pxe 0.1.0`, the workspace's version when this was written, as hostkeeper_hk's `VERSION` does.
#   * The serve is a port, `Serve` (the Rust holds a `&dyn Fn`), and the hook's host a `Host[S, F]`.
#   * The program's arguments do not hold its own name: `main_with(args, ...)` takes what follows it.
# =============================================================================

from std.io import RawFileDescriptor
from std.os import getenv

from cli_flags import CliError, Command, Parsed

from hostkeeper_hook import Step

from hostkeeper_pxe._text import tail
from hostkeeper_pxe.hook import RECONCILE_STEP, run as run_hook, run_reconcile
from hostkeeper_pxe.hook_args import parse_invocation
from hostkeeper_pxe.hook_flags import one_line
from hostkeeper_pxe.hook_host import BootFetch, Host
from hostkeeper_pxe.hook_prepare import HostFetch
from hostkeeper_pxe.hook_systemctl import HostSystemctl, Systemctl
from hostkeeper_pxe.seed_image import seed_image
from hostkeeper_pxe.seed_image_flags import SeedImageFlags, seed_image_command
from hostkeeper_pxe.serve import ServePorts, serve_with
from hostkeeper_pxe.serve_flags import ServeFlags, serve_command
from hostkeeper_pxe.serve_text import Why
from hostkeeper_pxe.settings import read as read_settings

comptime VERSION = "0.1.0"
"""The version `--version` reports: `pxe <VERSION>`."""
comptime ROOT: UInt32 = 0
"""The owner the daemon config, the settings file, `gh` and the trusted root must have: root."""
comptime NOTIFY_SOCKET = "NOTIFY_SOCKET"
"""The variable systemd sets for a `Type=notify` unit: the address of its notify socket."""
comptime UPDATE_HOOK = "update-hook"
"""The word of the verb of the hook."""


trait Serve(Copyable, Deinitable, Movable):
    """How `serve` is run once its flags parse: `serve_with` on a host. It returns when the run stops."""

    def serve(self, flags: ServeFlags) raises Why:
        """Runs `serve` as `flags` say. Raises the line that says why the start was refused or a socket failed."""
        ...


struct HostServe(Serve, Copyable, Movable):
    """`serve_with` on the host: the daemon config owned by `owner`, standard error as the log, SIGINT or SIGTERM as the stop,
    and the notify socket systemd named, if it did."""

    var owner: UInt32
    var notify_socket: Optional[String]

    def __init__(out self, owner: UInt32, var notify_socket: Optional[String]):
        self.owner = owner
        self.notify_socket = notify_socket^

    def serve(self, flags: ServeFlags) raises Why:
        serve_with(flags, self.owner, ServePorts.host_ports(self.notify_socket.copy()))


def program() -> Command:
    """The command `pxe`: its three verbs, `--help` and `--version`."""
    return (
        Command("pxe", "The boot server of network install")
        .with_version(VERSION)
        .requires_subcommand()
        .subcommand(
            serve_command(
                "serve",
                (
                    "Serve a sealed directory to the machines the coordinator's inventory may install: by proxyDHCP or behind"
                    " the router, by TFTP and by HTTP, until SIGINT or SIGTERM."
                ),
            )
        )
        .subcommand(seed_image_command())
        .subcommand(
            Command(
                UPDATE_HOOK,
                (
                    "The update hook hostkeeper runs as root: <step> [<staged release>] --params <file>, the step being"
                    " prepare, cutover, verify, rollback, cleanup or uninstall."
                ),
            )
        )
    )


def with_settings(args: List[String], owner: UInt32) raises Why -> List[String]:
    """`args` with, for a `serve` that names `--settings`, the file's `[serve]` table expanded into flags after them. Any other
    command line is returned as it is. Raises the line that says why the file was refused."""
    var out = args.copy()
    if len(args) == 0 or args[0] != "serve":
        return out^
    var named = Optional[String]()
    var at = 1
    while at < len(args):
        var arg = args[at].copy()
        at += 1
        if arg == "--settings":
            named = None
            if at < len(args):
                named = Optional[String](args[at].copy())
                at += 1
        elif arg.startswith("--settings="):
            named = Optional[String](tail(arg, 11))
    if not named:
        return out^
    try:
        var expanded = read_settings(named.value(), owner)
        out.extend(expanded.serve.copy())
    except e:
        raise Why(String(e))
    return out^


def reconcile_params(rest: Span[String, _]) raises Why -> String:
    """The params file of the boot step: its arguments are `--params <file>` and nothing else."""
    if len(rest) == 2 and rest[0] == "--params":
        return rest[1].copy()
    raise Why(String(RECONCILE_STEP, " takes --params <file> and nothing else"))


def update_hook[S: Systemctl, F: BootFetch](
    args: List[String], host: Host[S, F], mut out: Some[Writer], mut err: Some[Writer]
) -> Int:
    """Runs the hook step `args` give (`<step> [<staged release>] --params <file>`, parsed as the contract of
    `hostkeeper_hook` has it); a command line it cannot read exits 2 with `pxe update-hook: <why>` and runs nothing."""
    if len(args) > 0 and args[0] == RECONCILE_STEP:
        var params: String
        try:
            params = reconcile_params(Span(args)[1:])
        except why:
            err.write("pxe ", UPDATE_HOOK, ": ", why, "\n")
            return 2
        return run_reconcile(host, params, out, err)
    var invocation: Step
    var artifact = Optional[String]()
    var params = Optional[String]()
    try:
        var call = parse_invocation(args)
        invocation = call.step
        artifact = call.artifact.copy()
        params = call.params.copy()
    except why:
        err.write("pxe ", UPDATE_HOOK, ": ", why, "\n")
        return 2
    if not params:
        err.write("pxe ", UPDATE_HOOK, ": the step needs --params <file>\n")
        return 2
    return run_hook(host, invocation, params.value(), artifact, out, err)


def _asks_help(args: List[String]) -> Bool:
    """Whether the hook's arguments open with the parser's own `--help`."""
    return len(args) > 1 and (args[1] == "--help" or args[1] == "-h")


def _print(error: CliError, mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """What the parser refused, where it is printed; the exit status."""
    if error.to_stdout():
        out.write(error.text)
    else:
        err.write(error.text)
    return error.exit_status


def run[V: Serve, S: Systemctl, F: BootFetch](
    args: List[String], serve: V, host: Host[S, F], mut out: Some[Writer], mut err: Some[Writer]
) -> Int:
    """Parses `args` (the words after the program's name) and runs the verb: `serve` through `serve`, a step through `host`;
    returns the exit status."""
    var expanded: List[String]
    try:
        expanded = with_settings(args, host.owner)
    except why:
        err.write("pxe serve: ", why, "\n")
        return 1
    if len(expanded) > 0 and expanded[0] == UPDATE_HOOK and not _asks_help(expanded):
        return update_hook(List[String](Span(expanded)[1:]), host, out, err)
    var parsed: Parsed
    try:
        parsed = program().parse(expanded)
    except e:
        return _print(e, out, err)
    var verb = parsed.subcommand_name()
    if verb == "serve":
        var flags: ServeFlags
        try:
            flags = ServeFlags.from_parsed(parsed.subcommand())
        except e:
            return _print(e, out, err)
        try:
            serve.serve(flags)
        except why:
            err.write("pxe serve: ", why, "\n")
            return 1
        return 0
    var image: SeedImageFlags
    try:
        image = SeedImageFlags.from_parsed(parsed.subcommand())
    except e:
        return _print(e, out, err)
    try:
        var line = seed_image(image, host.owner)
        out.write(line, "\n")
    except why:
        err.write("pxe seed-image: ", why, "\n")
        return 1
    return 0


def main_with(
    args: List[String], var notify_socket: Optional[String], mut out: Some[Writer], mut err: Some[Writer]
) -> Int:
    """The program: `run` over the host's ports, with root as the owner of the settings file, the daemon config, `gh` and the
    trusted root, and `/usr/bin/systemctl` as the service manager; `serve` logs to standard error, by the host's clock, until
    SIGINT or SIGTERM. `args` are the words after the program's name; `notify_socket` is the address systemd set, if it did."""
    var host = Host[HostSystemctl, HostFetch](ROOT, HostSystemctl.host(), HostFetch())
    return run(args, HostServe(ROOT, notify_socket^), host, out, err)


def systemd_notify_socket() -> Optional[String]:
    """The address of the notify socket systemd set for this process, if it did. NOTIFY_SOCKET is the platform-set marker of a
    `Type=notify` unit, which AGENTS.md S2 allows; the flag `--notify-systemd` decides whether it is used."""
    var value = getenv(NOTIFY_SOCKET)
    if value.byte_length() == 0:
        return None
    return Optional[String](value^)


def main_process(args: List[String]) -> Int:
    """`main_with` over this process's standard output and error and its environment's `NOTIFY_SOCKET`: what the program's
    `main` forwards to."""
    var out = RawFileDescriptor(Int32(1))
    var err = RawFileDescriptor(Int32(2))
    return main_with(args, systemd_notify_socket(), out, err)


struct ServeLine(Copyable, Equatable, Movable, Writable):
    """What a unit's `ExecStart` gives `serve`, as `parse_serve_line` reads it."""

    var settings: Optional[String]
    """The settings file the line names."""
    var dir: String
    """The sealed directory the line names."""
    var notify_systemd: Bool
    """Whether the line asks for the readiness notice."""

    def __init__(out self, var settings: Optional[String], dir: String, notify_systemd: Bool):
        self.settings = settings^
        self.dir = dir.copy()
        self.notify_systemd = notify_systemd

    def __eq__(self, other: Self) -> Bool:
        return self.settings == other.settings and self.dir == other.dir and self.notify_systemd == other.notify_systemd

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("ServeLine { ", self.dir, " }")


def parse_serve_line(args: List[String], settings_serve: List[String]) raises Why -> ServeLine:
    """Reads `args`, the words of a `serve` command line after the program's name (`serve --settings ...`), with the parser
    `pxe` itself uses, over `settings_serve`, the flags the settings file's `[serve]` table would add after them. It exists so
    the unit the .deb ships can be checked against the program, as a test of this package does. Raises the parser's message on
    one line, or that the line is not a `serve` line."""
    if len(args) > 0 and args[0] == UPDATE_HOOK:
        raise Why("not a serve line")
    var all = args.copy()
    all.extend(settings_serve.copy())
    var parsed: Parsed
    try:
        parsed = program().parse(all)
    except e:
        raise Why(one_line(e.text))
    if parsed.subcommand_name() != "serve":
        raise Why("not a serve line")
    try:
        var flags = ServeFlags.from_parsed(parsed.subcommand())
        return ServeLine(flags.settings.copy(), flags.dir, flags.notify_systemd)
    except e:
        raise Why(one_line(e.text))
