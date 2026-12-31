# =============================================================================
# serve_flags.mojo -- the flags of `pxe serve`: their one declaration, the checks of their values, and the struct `serve_with`
# takes. The command line, the settings file's `[serve]` table and the unit's `ExecStart` are all read by this one parser.
# =============================================================================
#
# The port of `ServeFlags`, `serve_flags` and the serve half of `ModeFlag` of crates/hostkeeper-pxe/src/cli.rs, over komira's
# `cli_flags` where the Rust has clap:
#
#   * `serve_command(name)` declares every flag, in the order the Rust struct has them, with the Rust's names, kinds,
#     defaults and repeatable ones. The program's own command line has it as the subcommand `serve` (`cli.mojo`), and
#     `serve_flags` and `ServeFlags.parse` read with it as the command `pxe serve`, so that a key the settings file's table
#     holds is refused by the same parser as the flag of that name.
#   * `ServeFlags.from_parsed` makes the struct from what the parser read, checking each value as its Rust type reads it: the
#     mode, the IPv4 address, the four socket addresses and the reply address, the 32-bit ids, the timeout's range, and the
#     seeds' own readers of the disk, the console, the partitions, the kernel parameters and the host ids. A value that is
#     refused is `invalid value '<value>' for '<flag> <NAME>': <why>`, as clap writes it.
#   * `serve_flags` is the Rust function of that name: the settings file's `[serve]` table and `--dir` read as the flags of
#     `serve`; `ServeFlags.parse` reads a list of arguments the same way, with the one-line refusal `serve_with`'s callers
#     print.
#
# Deviations from the Rust: the value checks that clap makes as it reads a flag are made after the whole command line has been
# read, so a command line with both an unknown flag (or a missing one) and a bad value is refused for the first of those,
# where clap refuses for whichever it meets first; an error is the text of komira's `cli_flags` (which writes clap's text,
# minus its `tip:` line), or its `one_line` where the Rust makes one; `--tftp-timeout-ms` is kept as an `Int`, so a value
# above 2^62 is read as 2^62; `--settings` is kept as given.
# =============================================================================

from cli_flags import CliError, CliErrorKind, Command, EXIT_USAGE, Flag, Parsed

from hostkeeper_config.ip import IpAddr
from hostkeeper_pxe_packets.dhcp import Mode
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_seed.inputs import InstallDisk, SerialConsole, SocketAddrV4
from hostkeeper_pxe_seed.kernel import KernelParameter
from hostkeeper_pxe_seed.partitions import ExtraPartition
from hostkeeper_wire import HostId

from hostkeeper_pxe.hook_flags import one_line
from hostkeeper_pxe.serve_text import Why, find_last_byte, slice, tail

comptime _U32_MAX: UInt64 = 4294967295
comptime _TIMEOUT_MAX: UInt64 = 1 << 62
comptime _U64_MAX_TEXT = "18446744073709551615"


def socket_v4(text: String) -> Optional[SocketAddrV4]:
    """`<IPv4 address>:<port>` as Rust's `SocketAddrV4::from_str` reads it."""
    var cut = find_last_byte(text, 58)
    if cut <= 0:
        return None
    var ip = IpAddr.parse_v4(slice(text, 0, cut))
    if not ip:
        return None
    var port = tail(text, cut + 1)
    if port.byte_length() == 0 or port.byte_length() > 5:
        return None
    var value = 0
    for b in port.as_bytes():
        if b < 48 or b > 57:
            return None
        value = value * 10 + Int(b) - 48
    if value > 65535:
        return None
    return SocketAddrV4.from_ip(ip.value(), UInt16(value))


def serve_command(name: String, about: String = String()) -> Command:
    """The flags of `serve`, in the order the Rust struct declares them, as the command `name`."""
    var modes = List[String]()
    modes.append("proxy")
    modes.append("router")
    return (
        Command(name, about)
        .flag(Flag.choice("mode", "proxy or router.", modes^).required())
        .flag(Flag.string("address", "This server's IPv4 address on the farm LAN, which its answers, menus and seeds name.").required())
        .flag(Flag.string("interface", "The one interface to answer on."))
        .flag(Flag.string("dhcp-listen", "Where the DHCP socket is bound.").default("0.0.0.0:67"))
        .flag(Flag.string("proxy-listen", "Where the proxyDHCP socket is bound (proxy mode).").default("0.0.0.0:4011"))
        .flag(Flag.string("tftp-listen", "Where the TFTP socket is bound.").default("0.0.0.0:69"))
        .flag(Flag.string("http-listen", "Where the HTTP listener is bound.").default("0.0.0.0:80"))
        .flag(Flag.string("dhcp-reply-to", "Where a proxy offer is sent.").default("255.255.255.255:68"))
        .flag(Flag.string("coordinator", "The coordinator's private listener, https://<host>[:<port>].").required())
        .flag(Flag.string("ca-file", "The PEM CA the private listener's certificate chains to.").required())
        .flag(Flag.string("token-file", "The operator token, in a file of the starting user's with mode 0600 or 0400.").required())
        .flag(Flag.string("dir", "A directory the prepare step sealed.").required())
        .flag(Flag.string("daemon-config", "The daemon config the seeds install.").required())
        .flag(Flag.string("ssh-authorized-keys", "The SSH public keys of the installed system's operator account.").required())
        .flag(
            Flag.string(
                "install-disk", "The disk to install on: serial=<glob>, model=<glob> or path=<glob>; the smallest SSD when not given."
            )
        )
        .flag(Flag.string("serial-console", "The installed system's serial console: ttyS<n> or ttyAMA<n>."))
        .flag(
            Flag.string(
                "extra-partition",
                (
                    "A partition of the install disk beside root (repeatable, in the disk's order):"
                    " <GPT label>:<size>:<file system>:<mount point>[:<mount options>], such as"
                    " tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime."
                ),
            ).repeatable()
        )
        .flag(
            Flag.string(
                "kernel-parameter", "A word added to the installed kernel's command line (repeatable), such as fuse.enable_uring=1."
            ).repeatable()
        )
        .flag(
            Flag.string(
                "repositories",
                (
                    "A directory of the installed hosts' repository entries (<name>.sources) and the keyrings they name, written to"
                    " /etc/hostkeeper/repositories/ by every seed."
                ),
            )
        )
        .flag(Flag.string("reinstall", "A host id to reinstall (repeatable).").repeatable())
        .flag(Flag.unsigned("user-id", "The user to drop to once the sockets are bound.").required())
        .flag(Flag.unsigned("group-id", "The group to drop to once the sockets are bound.").required())
        .flag(
            Flag.unsigned("tftp-timeout-ms", "How long a TFTP transfer waits for an ACK before it sends again, in milliseconds.")
            .default("1000")
        )
        .flag(
            Flag.string(
                "settings",
                (
                    "A settings file (root-owned, not writable by group or others) whose [serve] table gives flags of this command;"
                    " the command line's flags come first, and a flag may not be given in both."
                ),
            )
        )
        .flag(Flag.switch("notify-systemd", "Send READY=1 to systemd's notify socket once the start is complete (a Type=notify unit)."))
    )


def _refused(value: String, spec: String, reason: String) -> CliError:
    """The refusal of the value `value` of the flag `spec` (`--name <NAME>`), as clap writes it."""
    return CliError(
        CliErrorKind.INVALID_VALUE,
        String(spec.split(" ")[0]),
        String("error: invalid value '", value, "' for '", spec, "': ", reason, "\n\nFor more information, try '--help'.\n"),
        EXIT_USAGE,
    )


def _spec(name: String) -> String:
    """`--name <NAME>`, the way the parser names a flag that takes a value."""
    return String("--", name, " <", name.upper().replace("-", "_"), ">")


def _fail(parsed: Parsed, name: String, reason: String) raises CliError:
    """Raises the refusal of the value of `--<name>`, as the parser writes one."""
    var error = parsed.value_error(name, reason)
    raise error^


def _listen(parsed: Parsed, name: String) raises CliError -> SocketAddrV4:
    """The socket address `--<name>` holds."""
    var found = socket_v4(parsed.string(name))
    if not found:
        _fail(parsed, name, "invalid IPv4 socket address syntax")
    return found.value()


def _id(parsed: Parsed, name: String) raises CliError -> UInt32:
    """The 32-bit id `--<name>` holds."""
    var value = parsed.unsigned(name)
    if value > _U32_MAX:
        _fail(parsed, name, "number too large to fit in target type")
    return UInt32(value)


struct ServeFlags(Copyable, Movable):
    """The flags of `serve`, as the Rust struct has them."""

    var mode: Mode
    """`--mode`."""
    var address: Ipv4
    """`--address`."""
    var interface: Optional[String]
    """`--interface`."""
    var dhcp_listen: SocketAddrV4
    """`--dhcp-listen`, 0.0.0.0:67 by default."""
    var proxy_listen: SocketAddrV4
    """`--proxy-listen`, 0.0.0.0:4011."""
    var tftp_listen: SocketAddrV4
    """`--tftp-listen`, 0.0.0.0:69."""
    var http_listen: SocketAddrV4
    """`--http-listen`, 0.0.0.0:80."""
    var dhcp_reply_to: SocketAddrV4
    """`--dhcp-reply-to`, 255.255.255.255:68."""
    var coordinator: String
    """`--coordinator`."""
    var ca_file: String
    """`--ca-file`."""
    var token_file: String
    """`--token-file`."""
    var dir: String
    """`--dir`."""
    var daemon_config: String
    """`--daemon-config`."""
    var ssh_authorized_keys: String
    """`--ssh-authorized-keys`."""
    var install_disk: Optional[InstallDisk]
    """`--install-disk`."""
    var serial_console: Optional[SerialConsole]
    """`--serial-console`."""
    var extra_partition: List[ExtraPartition]
    """`--extra-partition`, repeatable."""
    var kernel_parameter: List[KernelParameter]
    """`--kernel-parameter`, repeatable."""
    var repositories: Optional[String]
    """`--repositories`."""
    var reinstall: List[HostId]
    """`--reinstall`, repeatable."""
    var user_id: UInt32
    """`--user-id`."""
    var group_id: UInt32
    """`--group-id`."""
    var tftp_timeout_ms: Int
    """`--tftp-timeout-ms`, 1000 by default."""
    var settings: Optional[String]
    """`--settings`: the settings file whose `[serve]` table gave flags; none when not given."""
    var notify_systemd: Bool
    """`--notify-systemd`."""

    def __init__(out self):
        self.mode = Mode.PROXY
        self.address = Ipv4.unspecified()
        self.interface = None
        self.dhcp_listen = SocketAddrV4(0, 0, 0, 0, 67)
        self.proxy_listen = SocketAddrV4(0, 0, 0, 0, 4011)
        self.tftp_listen = SocketAddrV4(0, 0, 0, 0, 69)
        self.http_listen = SocketAddrV4(0, 0, 0, 0, 80)
        self.dhcp_reply_to = SocketAddrV4(255, 255, 255, 255, 68)
        self.coordinator = String()
        self.ca_file = String()
        self.token_file = String()
        self.dir = String()
        self.daemon_config = String()
        self.ssh_authorized_keys = String()
        self.install_disk = None
        self.serial_console = None
        self.extra_partition = List[ExtraPartition]()
        self.kernel_parameter = List[KernelParameter]()
        self.repositories = None
        self.reinstall = List[HostId]()
        self.user_id = 0
        self.group_id = 0
        self.tftp_timeout_ms = 1000
        self.settings = None
        self.notify_systemd = False

    @staticmethod
    def from_parsed(parsed: Parsed) raises CliError -> ServeFlags:
        """The flags `parsed` (read with `serve_command`) holds, each value checked as its type reads it. Raises the refusal
        of the first value that is not one."""
        var flags = ServeFlags()
        if parsed.string("mode") == "router":
            flags.mode = Mode.ROUTER
        var address = IpAddr.parse_v4(parsed.string("address"))
        if not address:
            _fail(parsed, "address", "invalid IPv4 address syntax")
        var octets = address.value().octets()
        flags.address = Ipv4.of(Int(octets[0]), Int(octets[1]), Int(octets[2]), Int(octets[3]))
        if parsed.has("interface"):
            flags.interface = Optional[String](parsed.string("interface"))
        flags.dhcp_listen = _listen(parsed, "dhcp-listen")
        flags.proxy_listen = _listen(parsed, "proxy-listen")
        flags.tftp_listen = _listen(parsed, "tftp-listen")
        flags.http_listen = _listen(parsed, "http-listen")
        flags.dhcp_reply_to = _listen(parsed, "dhcp-reply-to")
        flags.coordinator = parsed.string("coordinator")
        flags.ca_file = parsed.string("ca-file")
        flags.token_file = parsed.string("token-file")
        flags.dir = parsed.string("dir")
        flags.daemon_config = parsed.string("daemon-config")
        flags.ssh_authorized_keys = parsed.string("ssh-authorized-keys")
        if parsed.has("install-disk"):
            var disk = parsed.string("install-disk")
            try:
                flags.install_disk = Optional[InstallDisk](InstallDisk.parse(disk))
            except e:
                _fail(parsed, "install-disk", String(e))
        if parsed.has("serial-console"):
            var console = parsed.string("serial-console")
            try:
                flags.serial_console = Optional[SerialConsole](SerialConsole.parse(console))
            except e:
                _fail(parsed, "serial-console", String(e))
        var partitions = parsed.strings("extra-partition")
        for value in partitions:
            try:
                flags.extra_partition.append(ExtraPartition.parse(value))
            except e:
                raise _refused(value, _spec("extra-partition"), String(e))
        var words = parsed.strings("kernel-parameter")
        for value in words:
            try:
                flags.kernel_parameter.append(KernelParameter.parse(value))
            except e:
                raise _refused(value, _spec("kernel-parameter"), String(e))
        if parsed.has("repositories"):
            flags.repositories = Optional[String](parsed.string("repositories"))
        var hosts = parsed.strings("reinstall")
        for value in hosts:
            try:
                flags.reinstall.append(HostId.parse(value))
            except e:
                raise _refused(value, _spec("reinstall"), String(e))
        flags.user_id = _id(parsed, "user-id")
        flags.group_id = _id(parsed, "group-id")
        var timeout = parsed.unsigned("tftp-timeout-ms")
        if timeout == 0:
            _fail(parsed, "tftp-timeout-ms", String("0 is not in 1..=", _U64_MAX_TEXT))
        if timeout > _TIMEOUT_MAX:
            timeout = _TIMEOUT_MAX
        flags.tftp_timeout_ms = Int(timeout)
        if parsed.has("settings"):
            flags.settings = Optional[String](parsed.string("settings"))
        flags.notify_systemd = parsed.switch("notify-systemd")
        return flags^

    @staticmethod
    def parse(args: List[String]) raises Why -> ServeFlags:
        """The flags `args` give (the program's name and the verb left out), as the one line that says why when they are
        refused: the parser's words up to its usage text."""
        try:
            var parsed = serve_command("pxe serve").parse(args)
            return ServeFlags.from_parsed(parsed)
        except e:
            raise Why(one_line(e.text))


def serve_flags(settings: String, serve: List[String], dir: String) raises Why -> ServeFlags:
    """The flags of `serve` as the settings file's `[serve]` table and `--dir` give them: the same parser as the command
    line's, so a key it does not know, a flag it needs and a bad value are refused as it refuses them. Raises the parser's
    message on one line."""
    var args = List[String]()
    args.append("--settings")
    args.append(settings)
    args.append("--dir")
    args.append(dir)
    args.extend(serve.copy())
    return ServeFlags.parse(args)
