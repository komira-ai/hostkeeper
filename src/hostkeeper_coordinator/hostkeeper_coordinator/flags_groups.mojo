# =============================================================================
# flags_groups.mojo -- the declaration of the flags of `serve`, group by group, and the readers of their values.
# =============================================================================
#
# The port of the `#[arg]` attributes of `Serve` (crates/hostkeeper-coordinator/src/config.rs) and of the groups it flattens:
# `ProxyFlags`, `LanFlags` and `HealthFlags` (config_listen.rs), `DatabaseFlags` (config_database.rs), `XcodeFlags`
# (config_xcode.rs), `JobServerFlags` (config_job_server.rs), `MaintenanceFlags` (config_maintenance.rs), `LoginFlags`
# (initial_admin.rs), `SshFlags` (config_ssh.rs), `ConsoleFlags` (console/flags.rs), `AlertFlags` (alerts_thresholds.rs) and
# `RetiredFlags` (config_retired.rs), over komira's `cli_flags`. `flags_serve.mojo` puts the groups into the command `serve` and
# reads the values into `ServeFlags`. Each `declare_*` function adds its flags to `command`, in the order the Rust declares them,
# with the Rust names, value names, defaults and repeatable ones, and the first sentence of the Rust doc comment as the help.
#
# What is here besides the declarations: `SocketAddr` and `parse_socket_addr` (Rust's `SocketAddr::from_str` and its `Display`),
# and the readers of the values that `cli_flags` does not read itself (a range, a non-zero count, a number of 32 bits), which
# word a refusal as `clap`'s `value_parser!(..).range(..)` words it (`invalid value '0' for '--tls-reload-secs
# <TLS_RELOAD_SECS>': 0 is not in 1..18446744073709551615`).
#
# Differences from the Rust, stated:
# - The ranges are checked when `ServeFlags.from_parsed` reads the value, after the whole command line was read, so a command line
#   with both an unknown flag and a bad value is refused for the first, where clap refuses for whichever it meets first.
# - A range of a 32-bit type written `value_parser!(u32).range(1..)` ends at `i64::MAX` in clap's text (`1..9223372036854775807`)
#   and one written for a 64-bit type at `u64::MAX`; both are worded so.
# - The flags of the file store, of the Xcode store and of the alerts are declared so that the parser knows them: they are refused
#   by name when given (flags_serve.mojo), as this build does not serve them.
# - `--private-listen` is not `.required()`: its hidden alias `--control-listen` is a flag of its own that conflicts with it, and
#   `ServeFlags.from_parsed` refuses a command line with neither, in clap's words for a missing required flag.
# =============================================================================

from cli_flags import CliError, CliErrorKind, Command, EXIT_USAGE, Flag, Parsed

from hostkeeper_config import IpAddr

comptime U64_MAX: UInt64 = 18446744073709551615
comptime U32_MAX: UInt64 = 4294967295
comptime I64_MAX: UInt64 = 9223372036854775807
comptime U64_MAX_TEXT = "18446744073709551615"
comptime I64_MAX_TEXT = "9223372036854775807"

comptime DEFAULT_ROLE_URI_PREFIX = "urn:hostkeeper:role:"
"""The default of `--role-uri-prefix` (hostkeeper_wire.identity's)."""
comptime DEFAULT_HOST_ROLE_URI_PREFIX = "urn:hostkeeper:host-role:"
"""The default of `--host-role-uri-prefix` (hostkeeper_wire.identity's)."""
comptime DEFAULT_UI_DIR = "/usr/share/hostkeeper-coordinator/ui"
"""The directory served under `/ui/` when `--ui-dir` is absent and this path is a directory."""
comptime HOST_VALIDITY_SECS: UInt64 = 604800
"""The default and the largest of `--host-cert-validity-secs`: 7 days."""
comptime HOST_CERT_VALIDITY_FLOOR_SECS: UInt64 = 60
"""The smallest `--host-cert-validity-secs`."""
comptime DEFAULT_IPMITOOL = "/usr/bin/ipmitool"
"""The default of `--console-ipmitool`."""
comptime XCODE_MAX_BYTES_DEFAULT = "21474836480"
"""The default of `--xcode-max-bytes`: 20 GiB."""
comptime QUIET_START_SECS: UInt64 = 30
"""The default of `--quiet-secs`, and its floor at start: two heartbeat intervals."""
comptime CLOCK_SKEW_AFTER_SECS: UInt64 = 120
"""The default of `--clock-skew-secs`."""
comptime DISCOVER_SECS: UInt64 = 20
"""The default of `--repository-discover-secs`."""
comptime DESCRIPTOR_MAX_BYTES: UInt64 = 65536
"""The default and the largest of `--repository-descriptor-max-bytes`."""
comptime DOWN_AFTER_SECS: UInt64 = 45
"""The seconds of silence after which a host is down: `--beat-reorder-secs` stays below it."""


# =============================================================================
# Socket addresses.
# =============================================================================


def _mapped(ip: IpAddr) -> Bool:
    """Whether `ip` is an IPv4 address written as IPv6 (`::ffff:a.b.c.d`)."""
    if ip.is_v4():
        return False
    var octets = ip.octets()
    for i in range(10):
        if octets[i] != 0:
            return False
    return octets[10] == 255 and octets[11] == 255


def canonical(ip: IpAddr) -> IpAddr:
    """`ip` as Rust's `IpAddr::to_canonical` gives it: an IPv4 address written as IPv6 is the IPv4 address it is."""
    if not _mapped(ip):
        return ip.copy()
    var octets = ip.octets()
    return IpAddr.v4(octets[12], octets[13], octets[14], octets[15])


def is_unspecified(ip: IpAddr) -> Bool:
    """Whether `ip` is `0.0.0.0` or `::`, after the canonical form (`::ffff:0.0.0.0` is one)."""
    var octets = canonical(ip).octets()
    for i in range(len(octets)):
        if octets[i] != 0:
            return False
    return True


struct SocketAddr(Copyable, Equatable, Movable, Writable):
    """A socket address as Rust's `SocketAddr` is: an IP address and a port. It writes `192.0.2.4:5` or `[::1]:5`, as Rust's `Display`
    does."""

    var ip: IpAddr
    var port: UInt16

    def __init__(out self, var ip: IpAddr, port: UInt16):
        self.ip = ip^
        self.port = port

    def __eq__(self, other: Self) -> Bool:
        return self.ip == other.ip and self.port == other.port

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.ip.is_v4():
            writer.write(self.ip, ":", self.port)
        else:
            writer.write("[", self.ip, "]:", self.port)


def _port(text: String) -> Optional[UInt16]:
    """The port `text` spells: decimal digits only (leading zeros taken), at most 65535."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return None
    var value = 0
    for i in range(len(bytes)):
        if bytes[i] < 48 or bytes[i] > 57:
            return None
        value = value * 10 + Int(bytes[i]) - 48
        if value > 65535:
            return None
    return Optional[UInt16](UInt16(value))


def parse_socket_addr(text: String) -> Optional[SocketAddr]:
    """The socket address `text` writes, as Rust's `SocketAddr::from_str` reads it: `<IPv4>:<port>` or `[<IPv6>]:<port>`. None for
    any other text (no scope id is read)."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    if n == 0:
        return None
    var ip: Optional[IpAddr]
    var port_text: String
    if bytes[0] == 91:
        var close = text.find("]").or_else(-1)
        if close < 0 or close + 1 >= n or bytes[close + 1] != 58:
            return None
        var inner = String(text[byte=1:close])
        var after = close + 2
        ip = IpAddr.parse_v6(inner)
        port_text = String(text[byte=after:])
    else:
        var colon = -1
        for i in range(n):
            if bytes[i] == 58:
                colon = i
        if colon <= 0:
            return None
        var host = String(text[byte=:colon])
        var after = colon + 1
        ip = IpAddr.parse_v4(host)
        port_text = String(text[byte=after:])
    if not ip:
        return None
    var port = _port(port_text)
    if not port:
        return None
    return Optional[SocketAddr](SocketAddr(ip.take(), port.value()))


# =============================================================================
# Refusals.
# =============================================================================


def fail(parsed: Parsed, name: String, reason: String) raises CliError:
    """Raises the refusal of the value of `--<name>` with `reason`, as the parser words one of its own."""
    var error = parsed.value_error(name, reason)
    raise error^


def refused_value(flag_spec: String, value: String, reason: String) -> CliError:
    """The refusal of one value `value` of the repeatable flag `flag_spec` (`--name <NAME>`), written as the parser writes it."""
    var name = String(flag_spec.split(" ")[0])
    return CliError(
        CliErrorKind.INVALID_VALUE,
        name^,
        String("error: invalid value '", value, "' for '", flag_spec, "': ", reason, "\n\nFor more information, try '--help'.\n"),
        EXIT_USAGE,
    )


def not_served(what: String, why: String) -> CliError:
    """A flag (or a value of a flag, `what`: `--job-every alerts=5`) this build does not serve, refused with the exit status of a
    bad flag: `hostkeeper-coordinator: <what> is not served by this build: <why>`."""
    return CliError(
        CliErrorKind.INVALID_VALUE,
        String(what.split(" ")[0]),
        String("hostkeeper-coordinator: ", what, " is not served by this build: ", why, "\n"),
        EXIT_USAGE,
    )


def bounded(parsed: Parsed, name: String, low: UInt64, high: UInt64) raises CliError -> UInt64:
    """The value of the unsigned flag `--<name>`, refused unless it is in `low..=high` (`value_parser!(..).range(low..=high)`)."""
    var n = parsed.unsigned(name)
    if n < low or n > high:
        fail(parsed, name, String(n, " is not in ", low, "..=", high))
    return n


def at_least(parsed: Parsed, name: String, low: UInt64) raises CliError -> UInt64:
    """The value of the unsigned flag `--<name>` of a 64-bit type, refused below `low` (`value_parser!(u64).range(low..)`)."""
    var n = parsed.unsigned(name)
    if n < low:
        fail(parsed, name, String(n, " is not in ", low, "..", U64_MAX_TEXT))
    return n


def at_least_u32(parsed: Parsed, name: String, low: UInt64) raises CliError -> UInt64:
    """The value of the unsigned flag `--<name>` of a 32-bit type, refused below `low` (`value_parser!(u32).range(low..)`, whose
    range clap ends at `i64::MAX`) and past what 32 bits hold."""
    var n = parsed.unsigned(name)
    if n < low or n > I64_MAX:
        fail(parsed, name, String(n, " is not in ", low, "..", I64_MAX_TEXT))
    if n > U32_MAX:
        fail(parsed, name, String("out of range integral type conversion attempted"))
    return n


def below(parsed: Parsed, name: String, low: UInt64, end: UInt64) raises CliError -> UInt64:
    """The value of the unsigned flag `--<name>`, refused unless it is in `low..end`, `end` excluded (`range(low..end)`)."""
    var n = parsed.unsigned(name)
    if n < low or n >= end:
        fail(parsed, name, String(n, " is not in ", low, "..", end))
    return n


def non_zero(parsed: Parsed, name: String, largest: UInt64) raises CliError -> UInt64:
    """The value of the unsigned flag `--<name>` of a `NonZero` type that holds up to `largest`: refused as Rust's parse of a
    `NonZero` refuses a zero and a number too large."""
    var n = parsed.unsigned(name)
    if n == 0:
        fail(parsed, name, String("number would be zero for non-zero type"))
    if n > largest:
        fail(parsed, name, String("number too large to fit in target type"))
    return n


def fits(parsed: Parsed, name: String, largest: UInt64) raises CliError -> UInt64:
    """The value of the unsigned flag `--<name>` of a type that holds up to `largest`, refused as Rust refuses a number too large."""
    var n = parsed.unsigned(name)
    if n > largest:
        fail(parsed, name, String("number too large to fit in target type"))
    return n


def optional_string(parsed: Parsed, name: String) raises CliError -> Optional[String]:
    """The value of the string flag `--<name>`, none when it was not given and has no default."""
    if parsed.has(name):
        return Optional[String](parsed.string(name))
    return Optional[String]()


def socket_addr(parsed: Parsed, name: String) raises CliError -> String:
    """The socket address `--<name>` holds, written as Rust's `Display` writes it; refused as `SocketAddr::from_str` refuses."""
    var found = parse_socket_addr(parsed.string(name))
    if not found:
        fail(parsed, name, String("invalid socket address syntax"))
    return String(found.value())


def optional_socket_addr(parsed: Parsed, name: String) raises CliError -> Optional[String]:
    """`socket_addr` of a flag that may be absent."""
    if not parsed.has(name):
        return Optional[String]()
    return Optional[String](socket_addr(parsed, name))


# =============================================================================
# The declarations.
# =============================================================================


def declare_listen(mut command: Command):
    """`--config`, the three listeners and the drain: `Serve` up to `--client-ca`, with `ProxyFlags`, `LanFlags` and
    `HealthFlags`."""
    command.flags.append(
        Flag.string(
            "config",
            (
                "A TOML file of flags of `serve`, each key a flag's name without `--`, put in place of this flag before the"
                " others are parsed."
            ),
        ).value("FILE")
    )
    command.flags.append(Flag.string("heartbeat-listen", "Where updaters dial (mutual TLS).").required())
    command.flags.append(
        Flag.string(
            "heartbeat-proxy-protocol-from",
            "A source of the heartbeat listener's connections that sends a PROXY protocol header (version 1 or 2) before the TLS handshake.",
        ).value("ADDRESS[/BITS]").repeatable()
    )
    command.flags.append(
        Flag.string(
            "private-listen",
            (
                "The private listener (TLS): where CI sets the desired state and reads the convergence with its OIDC token, and"
                " where an operator reads the status and acts with a token."
            ),
        ).conflicts_with("control-listen")
    )
    command.flags.append(Flag.string("control-listen", "").conflicts_with("private-listen").hidden())
    command.flags.append(
        Flag.switch(
            "private-listen-wildcard",
            "Take a wildcard --private-listen (`0.0.0.0` or `[::]`): the private listener then listens on every interface of the coordinator's network namespace.",
        )
    )
    command.flags.append(
        Flag.string(
            "lan-listen",
            "A third listener, on the farm LAN, for network-installed hosts, which have no tailnet.",
        ).requires("ca-key-file")
    )
    command.flags.append(
        Flag.switch(
            "lan-listen-wildcard",
            "Take a wildcard --lan-listen (`0.0.0.0` or `[::]`): the LAN listener then listens on every interface of the coordinator's network namespace.",
        ).requires("lan-listen").requires("lan-address")
    )
    command.flags.append(
        Flag.string(
            "lan-address",
            "The address daemons dial the LAN listener at, the host's LAN address (an IPv4 address written as IPv6 is named as IPv4).",
        ).requires("lan-listen-wildcard")
    )
    command.flags.append(
        Flag.string(
            "lan-name",
            "A DNS name daemons dial the LAN listener by, such as `coordinator.internal.example.com`: the server certificate names each one given as a DNS name.",
        ).requires("lan-listen").repeatable()
    )
    command.flags.append(
        Flag.string(
            "health-listen",
            "A health listener, plain HTTP with no TLS and no token, for a probe on this machine or the edge's check.",
        )
    )
    command.flags.append(
        Flag.switch(
            "health-listen-wildcard",
            "Take a wildcard --health-listen (`0.0.0.0` or `[::]`): the health listener then listens on every interface of the coordinator's network namespace.",
        ).requires("health-listen")
    )
    command.flags.append(
        Flag.unsigned(
            "drain-delay-secs",
            "How long, from SIGTERM or SIGINT, the coordinator answers `503 draining` on `/readyz` and keeps accepting and serving on every listener before it stops.",
        ).default("15")
    )
    command.flags.append(
        Flag.string("tls-cert", "The coordinator's certificate chain (PEM), issued by the farm CA with the role `coordinator`.").required()
    )
    command.flags.append(Flag.string("tls-key", "The coordinator's private key (PEM).").required())
    command.flags.append(
        Flag.string("client-ca", "The farm CA certificate or bundle (PEM) an updater's certificate must chain to.").required()
    )


def declare_store(mut command: Command):
    """The store of the database (`--database-dsn-file`, `--halt-marker-file`, `DatabaseFlags`), and the flags of the file store
    that this build refuses by name."""
    command.flags.append(
        Flag.string(
            "state-file", "The desired-state file of the file store: written by the coordinator, read back at start."
        )
    )
    command.flags.append(
        Flag.string(
            "database-dsn-file",
            (
                "The Postgres store: a file holding one libpq connection string in keyword form, a regular file owned by the"
                " coordinator's user, mode 0600 or 0400, at most 4 KiB."
            ),
        ).required()
    )
    command.flags.append(
        Flag.string(
            "halt-marker-file",
            (
                "With --database-dsn-file: the file, on a local disk that stays writable when the database is not, that lists"
                " the changes that stand in memory and are not yet committed."
            ),
        ).required()
    )
    command.flags.append(
        Flag.unsigned(
            "database-pool",
            "With --database-dsn-file: how many writing sessions this coordinator holds on the database, each holding the coordinator's lock shared.",
        ).value("SESSIONS").default("4")
    )
    command.flags.append(
        Flag.unsigned(
            "instance-beat-secs",
            "With --database-dsn-file: how often, in seconds, this coordinator moves on its row of the `instances` table (`seen_unix`).",
        ).value("SECS").default("5")
    )
    command.flags.append(
        Flag.unsigned(
            "migrate-ddl-lock-timeout-ms",
            "With --database-dsn-file: how long, in milliseconds, a statement of a migration at start waits for a lock before the whole migration is rolled back.",
        ).value("MS").default("3000")
    )
    command.flags.append(
        Flag.unsigned(
            "migrate-retry-secs",
            "With --database-dsn-file: how long, in seconds, a start waits after a migration was rolled back for want of a lock before it tries again.",
        ).value("SECS").default("5")
    )
    command.flags.append(
        Flag.unsigned(
            "migrate-attempts",
            "With --database-dsn-file: how many times in all a start tries a migration that is rolled back for want of a lock before it gives up and exits.",
        ).value("N").default("6")
    )
    command.flags.append(
        Flag.unsigned(
            "operator-gate-wait-ms",
            "With --database-dsn-file: how long, in milliseconds, an edit of the state waits for the rollout gate, which one decision or edit holds at a time.",
        ).value("MS").default("30000")
    )
    command.flags.append(
        Flag.unsigned(
            "session-touch-secs",
            "With --database-dsn-file: the fewest seconds between two writes of a browser session's last use.",
        ).value("SECS").default("30")
    )
    command.flags.append(
        Flag.unsigned(
            "job-tick-secs", "With --database-dsn-file: how often, in seconds, this coordinator claims the periodic jobs that are due."
        ).value("SECS").default("5")
    )
    command.flags.append(
        Flag.string(
            "job-every",
            "With --database-dsn-file: the period of a periodic job, NAME=SECS, one of `alerts`, `request-expiry`, `prune` and `xcode-feed`; SECS at least 1.",
        ).value("NAME=SECS").repeatable()
    )
    command.flags.append(
        Flag.unsigned(
            "beat-reorder-secs",
            "With --database-dsn-file: how old, in seconds, the stored heartbeat of a host must be before a heartbeat that its host's clock says is older replaces it.",
        ).value("SECS").default("30")
    )


def declare_unserved(mut command: Command):
    """The flags of the Xcode store, the job server's metrics and the alerts' thresholds (`XcodeFlags`, `JobServerFlags`,
    `AlertFlags`): declared so that the parser reads them, refused by name when given (see flags_serve.mojo)."""
    command.flags.append(
        Flag.string(
            "xcode-feed-url", "The `https://` address of the list of Xcode releases the coordinator reads once a day (the job `xcode-feed`)."
        ).value("URL").default("")
    )
    command.flags.append(Flag.string("xcode-dir", "The directory of the private Xcode store.").value("DIR"))
    command.flags.append(
        Flag.unsigned("xcode-max-bytes", "The most bytes of one archive the store takes (default 21474836480, 20 GiB); at least 1.")
        .value("BYTES")
        .default(XCODE_MAX_BYTES_DEFAULT)
    )
    command.flags.append(
        Flag.string(
            "job-server-metrics-url", "The `http://` address of the job server's metrics, which the coordinator reads every 60 seconds."
        ).value("URL").default("")
    )
    command.flags.append(
        Flag.unsigned(
            "alert-refuses-jobs-secs",
            "How long a host the coordinator has heard from may take no job while the job server refuses it jobs that wait for it before it is an alert.",
        ).value("SECS").default("900")
    )
    command.flags.append(
        Flag.unsigned(
            "alert-silent-host-secs",
            "How long a host the coordinator has heard from may go without a heartbeat before it is an alert (`silent_host`), in seconds.",
        ).default("300")
    )
    command.flags.append(
        Flag.unsigned(
            "alert-cert-window-secs",
            "How long before the certificate the coordinator serves its hosts expires it is an alert (`cert_near_expiry`), in seconds.",
        ).default("1209600")
    )
    command.flags.append(
        Flag.unsigned(
            "alert-unhealthy-secs",
            "How long a managed service of a host may be unhealthy before it is an alert (`service_unhealthy`), in seconds.",
        ).default("600")
    )
    command.flags.append(
        Flag.unsigned(
            "alert-restarts",
            "How many restarts of a managed service's units in 10 minutes a host may report before more are an alert (`service_crash_loop`).",
        ).default("5")
    )
    command.flags.append(
        Flag.unsigned(
            "alert-cause-window-secs",
            "How long before a host's boot a hardware record of the boot before may be and still be named the likely cause of an unhealthy or crash-looping service.",
        ).default("600")
    )


def declare_maintenance(mut command: Command):
    """`--macos-update-via` (`MaintenanceFlags`)."""
    command.flags.append(
        Flag.string(
            "macos-update-via", "How a Mac's macOS update is applied in a maintenance run: `daemon` (the default), the Mac's own daemon installing it."
        ).value("WAY").default("daemon")
    )


def declare_operators(mut command: Command):
    """The operator credentials: `--oidc-config`, the token files and `LoginFlags`."""
    command.flags.append(
        Flag.string("oidc-config", "The allow-list of CI's OIDC token: a TOML file with a `[remote_operator]` table.").required()
    )
    command.flags.append(Flag.string("tokens-file", "The operator's tokens: a TOML file with a `[[token]]` table for each."))
    command.flags.append(
        Flag.string("operator-keys-file", "The operator's SSH public keys for each host group: a TOML file with a `[host-groups.<name>]` table.")
    )
    command.flags.append(
        Flag.string("host-prerequisites-file", "The host prerequisites of each host group: a TOML file with a `[host-groups.<name>]` table.")
    )
    command.flags.append(
        Flag.string("operator-token-file", "A file holding one operator token, mode 0600, owned by the coordinator's user: the one token, named `operator`.")
    )
    command.flags.append(
        Flag.string(
            "initial-admin-file", "The initial-admin file: TOML with `id`, `user`, `password` and `valid_until` (Unix seconds), mode 0600 or 0400."
        ).value("FILE")
    )
    command.flags.append(
        Flag.unsigned(
            "initial-password-secs", "How long an initial password is good, in seconds, 1 to 3600."
        ).default("3600")
    )
    command.flags.append(
        Flag.unsigned("password-memory-kib", "The Argon2id memory of a password hash, in KiB (the least of OWASP's guidance by default).")
        .default("19456")
    )
    command.flags.append(Flag.unsigned("password-iterations", "The Argon2id passes of a password hash.").default("2"))
    command.flags.append(Flag.unsigned("password-parallelism", "The Argon2id lanes of a password hash.").default("1"))
    command.flags.append(Flag.unsigned("password-min-length", "The fewest characters of a new password, 1 to 256.").default("12"))
    command.flags.append(
        Flag.unsigned("session-idle-secs", "Seconds of no use after which a browser session ends; each use pushes it out.").default("1800")
    )
    command.flags.append(
        Flag.unsigned("session-max-secs", "Seconds after sign-in at which a browser session ends however it is used.").default("43200")
    )
    command.flags.append(
        Flag.unsigned("session-max-count", "The most browser sessions held; a sign-in past it ends the session least recently used.")
        .default("256")
    )
    command.flags.append(Flag.unsigned("login-max-failures", "Consecutive failed logins of one user name that lock it.").default("5"))
    command.flags.append(
        Flag.unsigned(
            "login-lockout-secs", "Seconds a locked user name stays locked, and after which a run of failures is forgotten."
        ).default("900")
    )
    command.flags.append(Flag.unsigned("login-max-hashes", "The most password hashes that run at once.").default("2"))
    command.flags.append(
        Flag.unsigned("login-max-tracked", "The most user names the login limiter counts failures of at once.").default("4096")
    )


def declare_ssh(mut command: Command):
    """The SSH user CA's flags (`SshFlags`): every one but `--ssh-ca-secret-file` needs it, and it needs `--database-dsn-file` and
    `--ssh-operators-file`."""
    command.flags.append(
        Flag.string(
            "ssh-ca-secret-file", "The SSH user CA of the fleet: a file of one OpenSSH private key made by `ssh-ca init` (or two, `current` first and `next` second)."
        ).value("FILE").requires("database-dsn-file").requires("ssh-operators-file")
    )
    command.flags.append(
        Flag.string(
            "ssh-operators-file", "Who may have a certificate, and for which hosts: a TOML file of `[[operator]]` tables."
        ).value("FILE").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.string(
            "ssh-cp-ca-secret-file", "The private key of the control-plane CA, as --ssh-ca-secret-file takes it (one key)."
        ).value("FILE").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.string(
            "ssh-cp-ca-public-file", "The public key of the control-plane CA, one `ssh-ed25519 <base64> [comment]` line."
        ).value("FILE").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.string(
            "ssh-control-plane-host", "A host id of the control-plane class, which trusts the control-plane CA and not the fleet's."
        ).value("HOST_ID").requires("ssh-ca-secret-file").repeatable()
    )
    var keys = List[String]()
    keys.append("current")
    keys.append("next")
    command.flags.append(
        Flag.choice("ssh-signing-key", "Which key of --ssh-ca-secret-file signs: `current`, the first, or `next`, the second.", keys^)
        .default("current")
        .requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.unsigned("ssh-cert-ttl-s", "How long a certificate is valid, in seconds, 60 to 28800.").default("3600").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.string("ssh-login-user-linux", "The account a Linux host takes the certificate for.").default("root").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.string("ssh-login-user-macos", "The account a Mac takes the certificate for; empty, the Mac's daemon picks its one local administrator.")
        .default("")
        .requires("ssh-ca-secret-file")
    )
    var auth = List[String]()
    auth.append("keep")
    auth.append("off")
    command.flags.append(
        Flag.choice(
            "ssh-password-auth", "Whether each host's sshd keeps its password logins (`keep`) or has them turned off (`off`).", auth^
        ).default("keep").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.unsigned(
            "ssh-live-s", "How recent a host's last heartbeat must be for a tunnel to be opened to it, in seconds, 10 to 3600."
        ).default("120").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.unsigned(
            "ssh-idle-s", "How long a tunnel may carry no byte either way before it is closed `idle`, in seconds, 10 to 86400."
        ).default("900").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.unsigned(
            "ssh-max-session-s", "How long a tunnel may stay open before it is closed `max_session`, in seconds, 60 to 86400."
        ).default("28800").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.unsigned("ssh-dial-timeout-s", "How long the connection to a host's sshd may take, in seconds, 1 to 60.")
        .default("5")
        .requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.unsigned("ssh-max-tunnels", "The most tunnels this coordinator instance holds at once, 1 to 1024.")
        .default("16")
        .requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.unsigned("ssh-max-tunnels-per-operator", "The most tunnels one operator holds at once over every instance, 1 to 64.")
        .default("4")
        .requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.unsigned(
            "ssh-revoke-poll-s", "How often an instance looks for the tunnels that must close, in seconds, 1 to 300."
        ).default("10").requires("ssh-ca-secret-file")
    )
    command.flags.append(
        Flag.unsigned(
            "ssh-drain-s", "How long a stopping instance waits for its tunnels to end on their own, in seconds, 0 to 3600."
        ).default("600").requires("ssh-ca-secret-file")
    )


def declare_console(mut command: Command):
    """The console's flags (`ConsoleFlags`)."""
    command.flags.append(
        Flag.string(
            "console-operators-file", "Who may use the console: a TOML file with an `[[operator]]` table for each."
        ).value("FILE").requires("console-bmc-credential-file")
    )
    command.flags.append(
        Flag.string("console-targets-file", "An address for a BMC or a Mac: a TOML file with a `[[target]]` table for each.").value("FILE")
    )
    command.flags.append(
        Flag.string(
            "console-bmc-credential-file", "The one user and password of every BMC: a TOML file of `user` and `password`; mode 0600 or 0400."
        ).value("FILE")
    )
    command.flags.append(
        Flag.string("console-ipmitool", "The BMC tool, `ipmitool`, that the coordinator runs for each power and boot device call.")
        .value("PATH")
        .default(DEFAULT_IPMITOOL)
    )
    command.flags.append(Flag.unsigned("console-ipmi-cipher", "The RMCP+ cipher suite of a BMC session (`ipmitool -C`).").default("3"))
    var privileges = List[String]()
    privileges.append("user")
    privileges.append("operator")
    privileges.append("administrator")
    command.flags.append(
        Flag.choice("console-ipmi-privilege", "The privilege level of a BMC session (`ipmitool -L`).", privileges^).default("administrator")
    )
    command.flags.append(
        Flag.unsigned("console-ipmi-timeout-s", "How long the BMC tool waits for each answer, in seconds (`ipmitool -N`).").default("1")
    )
    command.flags.append(
        Flag.unsigned("console-ipmi-retries", "How often the BMC tool sends a request again that had no answer (`ipmitool -R`).").default("2")
    )
    command.flags.append(Flag.unsigned("console-attach-s", "How long a console session waits to be attached, in seconds.").default("30"))
    command.flags.append(
        Flag.unsigned("console-max-sessions", "The most console sessions at once, attached or not.").default("8")
    )
    command.flags.append(
        Flag.unsigned(
            "console-idle-s", "How long an attached console stream may carry no byte either way before it closes (`idle`, 4005), in seconds."
        ).default("1800")
    )
    command.flags.append(
        Flag.unsigned(
            "console-total-s", "How long a console stream may stay attached before it closes (`total_limit`, 4006), in seconds."
        ).default("28800")
    )
    command.flags.append(
        Flag.unsigned(
            "console-connect-timeout-s", "How long the connection to a Mac's Screen Sharing (TCP 5900) may take, in seconds."
        ).default("5")
    )
    command.flags.append(
        Flag.unsigned(
            "console-quiet-s", "How long the Console page waits for a serial console's first byte before it says that no output came yet, in seconds."
        ).default("10")
    )


def retired_names() -> List[String]:
    """The retired flags, without their `--`, in the order of `RetiredFlags::given` of the Rust: the eighteen that take a value, then
    `mdm-listen-wildcard`, which takes none."""
    var names = List[String]()
    names.append("mdm-listen")
    names.append("mdm-command-timeout-s")
    names.append("mdm-queue-sweep-s")
    names.append("mdm-pkg-dir")
    names.append("mdm-api-url")
    names.append("mdm-api-key-file")
    names.append("mdm-webhook-listen")
    names.append("mdm-profile-identifier")
    names.append("mdm-daemon-config")
    names.append("mdm-stores")
    names.append("mdm-macos-pkg")
    names.append("mdm-pkg-allowlist")
    names.append("mdm-host")
    names.append("mdm-baseline-file")
    names.append("mdm-baseline-check-s")
    names.append("mdm-secrets-key-file")
    names.append("mac-serial-allowlist")
    names.append("proxy-cache-dir")
    names.append("mdm-listen-wildcard")
    return names^


def declare_retired(mut command: Command):
    """`--rollout-file` and the retired flags (`RetiredFlags`), all hidden: accepted, and ignored or refused at start."""
    command.flags.append(Flag.string("rollout-file", "").hidden())
    var names = retired_names()
    for i in range(len(names)):
        if names[i] == "mdm-listen-wildcard":
            command.flags.append(Flag.switch(names[i], "").hidden())
        else:
            command.flags.append(Flag.string(names[i], "").value("VALUE").hidden())


def declare_policy(mut command: Command):
    """The identity and policy flags, the enrollment's, the UI's and the timing ones of `Serve`."""
    command.flags.append(
        Flag.string(
            "legacy-service", "The service whose heartbeat is the top level of a heartbeat, which a desired-state body without `service` sets."
        )
    )
    command.flags.append(
        Flag.string("role-uri-prefix", "The prefix of the certificate URI that names a caller's role (`<prefix>updater`).")
        .default(DEFAULT_ROLE_URI_PREFIX)
    )
    command.flags.append(
        Flag.string("host-role-uri-prefix", "The prefix of the certificate URI that names the role of the caller's host.")
        .default(DEFAULT_HOST_ROLE_URI_PREFIX)
    )
    command.flags.append(
        Flag.unsigned(
            "tls-reload-secs",
            "How often the TLS files, the tokens file, the operator keys file, the host prerequisites file and the console's files are looked at again, in seconds.",
        ).default("60")
    )
    command.flags.append(
        Flag.string("ops-file", "The ops file: what operators changed (exclusions, labels) and the audit ring.")
    )
    command.flags.append(
        Flag.unsigned("audit-max-bytes", "The most bytes the audit file `<ops-file>.audit` holds before it is rotated.")
    )
    command.flags.append(
        Flag.unsigned("audit-retained-segments", "How many sealed segments of the audit file are kept.")
    )
    command.flags.append(
        Flag.string(
            "enrollment-dir", "The enrollment store of the file store: a directory of the coordinator's own holding the pending requests."
        ).requires("ca-key-file").requires("server-cert-file").requires("server-name")
    )
    command.flags.append(
        Flag.string(
            "ca-key-file", "The CA's key: PKCS#8, mode 0600, owned by the coordinator's user; turns enrollment on."
        ).requires("server-cert-file").requires("server-name")
    )
    command.flags.append(Flag.switch("ca-init", "Make the CA when --ca-key-file does not exist.").requires("ca-key-file"))
    command.flags.append(
        Flag.string(
            "server-cert-file",
            "The coordinator's server certificate, the CA certificate and its key, one PEM file (mode 0600) the coordinator writes.",
        ).requires("ca-key-file")
    )
    command.flags.append(
        Flag.string("server-name", "A DNS name of the coordinator, as daemons dial it: the server certificate names each one given.")
        .requires("ca-key-file")
        .repeatable()
    )
    command.flags.append(
        Flag.unsigned(
            "max-pending-enrollments", "How many enrollment requests may wait for an operator at once (default 256)."
        ).requires("ca-key-file")
    )
    command.flags.append(
        Flag.unsigned(
            "host-cert-validity-secs", "How long each host certificate the CA issues or renews is valid, in seconds: from 60 to 604800, the CA's cap of 7 days."
        ).default("604800").requires("ca-key-file")
    )
    command.flags.append(
        Flag.string(
            "enrollment-request-ttl",
            "How long an enrollment request waits for an operator before it expires: a whole number and a unit, `s`, `m`, `h` or `d` (`90m`, `72h`), at least one second.",
        ).default("72h").requires("ca-key-file")
    )
    command.flags.append(
        Flag.string(
            "record-approve-for",
            "How long the approval window of a new inventory record that names a role lasts when `Enrollment.AddRecord` names none.",
        ).default("24h")
    )
    command.flags.append(
        Flag.string("record-approve-max", "The longest approval window an inventory record may be given.").default("7d")
    )
    command.flags.append(
        Flag.string("ui-dir", "A directory of static files (the operator web app) that the private listener serves under `/ui/`, to `GET` and `HEAD` only.")
    )
    command.flags.append(
        Flag.unsigned(
            "quiet-secs", "How long after its start the coordinator orders nothing, in seconds, so that it hears the fleet first."
        ).default("30")
    )
    command.flags.append(
        Flag.unsigned(
            "clock-skew-secs", "How far, in seconds, the time a host's heartbeat says may be from the coordinator's wall clock before the heartbeat counts as skewed."
        ).default("120")
    )
    command.flags.append(
        Flag.unsigned("live-rollouts", "How many services may have a live rollout at once, 1 to 16.").default("1")
    )
    command.flags.append(
        Flag.unsigned(
            "repository-discover-secs", "How long each of the two reads of the `Discover` and `Add` calls of `Repositories` may take, in seconds."
        ).default("20")
    )
    command.flags.append(
        Flag.unsigned(
            "repository-descriptor-max-bytes", "The most bytes of a repository's descriptor the `Discover` and `Add` calls of `Repositories` read, 1 to 65536."
        ).default("65536")
    )
