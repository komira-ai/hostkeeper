# =============================================================================
# flags_serve.mojo -- the command `serve`: its flags and the values they hold.
# =============================================================================
#
# The port of `Serve` (crates/hostkeeper-coordinator/src/config.rs) and of the groups it flattens, over komira's `cli_flags`
# where the Rust has clap. `serve_command` declares every flag (flags_groups.mojo has the declarations, group by group);
# `ServeFlags.from_parsed` makes the struct from what the parser read, checking each value as its Rust type reads it (a range, a
# non-zero count, a socket address, a time); `serve_flags` parses a list of arguments with the two. The `requires` relations of the
# Rust are the parser's (`.requires(..)` on the flags), with its messages.
#
# Parts this build does not serve are refused BY NAME, with the exit status of a bad flag (2), after every value was checked (so a
# bad value keeps clap's words): `hostkeeper-coordinator: --<flag> is not served by this build: <why>`:
#   * `--state-file`, `--ops-file`, `--enrollment-dir`, `--audit-max-bytes`, `--audit-retained-segments`: the file store;
#   * `--xcode-dir`, a non-empty `--xcode-feed-url`, `--xcode-max-bytes`: the Xcode store is not routed in this build;
#   * a non-empty `--job-server-metrics-url`, `--alert-refuses-jobs-secs` and every `--alert-*` threshold: the alerts are not
#     observed in this build;
#   * `--job-every alerts=..` and `--job-every xcode-feed=..`: the job is not run by this build.
# So `--database-dsn-file` and `--halt-marker-file` are required. The refusals are values of `CliError` (kind INVALID_VALUE), whose
# text ends in a line end, as `cli_flags`' do.
#
# Differences from the Rust, stated:
# - A socket address is kept as the text Rust's `SocketAddr` `Display` writes (`192.0.2.4:5`, `[::1]:5`), a `--lan-address` as
#   `IpAddr`'s; `--heartbeat-proxy-protocol-from` values are checked by `ProxySource.parse` and kept as given.
# - `--private-listen` or its hidden alias `--control-listen`: the second is a flag of its own that conflicts with the first, so
#   giving both is `cannot be used with` (clap says `cannot be used multiple times` of one flag with an alias), and a command line
#   with neither is refused as clap refuses a missing required flag.
# - The flags of the file store, the Xcode store and the alerts have no field: they are refused when given. `job_every` keeps the
#   texts of the values (every one was checked: `NAME=SECS`, a known name, a period of at least 1), the jobs that are run being
#   `request-expiry` and `prune`.
# - `--xcode-feed-url` and `--job-server-metrics-url` are not parsed as URLs: a non-empty one is refused as not served.
# - `--macos-update-via` is a string that must be `daemon` (the only way there is), refused with the words of `update_via`.
# - `--console-ipmi-privilege` is kept as its word (`user`, `operator`, `administrator`).
# - The SSH flags are an `SshFlags` of hostkeeper_coordinator_ssh.config_ssh (the value `ssh_signing` takes), read here with
#   `SshFlags.ranges()`.
# =============================================================================

from cli_flags import CliError, CliErrorKind, Command, EXIT_USAGE, Parsed
from cli_flags.values import joined, read_uint64

from hostkeeper_config import IpAddr, debug_str

from hostkeeper_coordinator_api.proxy_protocol import ProxySource, ProxySourceError
from hostkeeper_coordinator_ssh.config_ssh import SigningKey, SshFlags
from hostkeeper_coordinator_ssh.ssh_sign import PasswordAuth

from hostkeeper_coordinator.flags_groups import (
    I64_MAX,
    U32_MAX,
    U64_MAX,
    at_least,
    at_least_u32,
    below,
    bounded,
    declare_console,
    declare_listen,
    declare_maintenance,
    declare_operators,
    declare_policy,
    declare_retired,
    declare_ssh,
    declare_store,
    declare_unserved,
    DOWN_AFTER_SECS,
    HOST_CERT_VALIDITY_FLOOR_SECS,
    HOST_VALIDITY_SECS,
    DESCRIPTOR_MAX_BYTES,
    fail,
    fits,
    non_zero,
    not_served,
    optional_socket_addr,
    optional_string,
    refused_value,
    retired_names,
    socket_addr,
)
from hostkeeper_coordinator.secs import record_window_secs, request_ttl_secs

comptime JOB_ALERTS = "alerts"
comptime JOB_REQUEST_EXPIRY = "request-expiry"
comptime JOB_PRUNE = "prune"
comptime JOB_XCODE_FEED = "xcode-feed"

comptime _UNSERVED_FILES = "it names a file of the file store, and this build keeps its state in the database of --database-dsn-file"
comptime _UNSERVED_XCODE = "the Xcode store is not routed in this build"
comptime _UNSERVED_ALERTS = "the alerts are not observed in this build"


def serve_command() -> Command:
    """The command `serve`, with every flag of the Rust `Serve`."""
    var command = Command(
        "serve",
        (
            "Serve the heartbeat and private listeners, the LAN listener when `--lan-listen` is given and the health listener when"
            " `--health-listen` is, until SIGTERM or SIGINT."
        ),
    )
    declare_listen(command)
    declare_store(command)
    declare_unserved(command)
    declare_maintenance(command)
    declare_operators(command)
    declare_ssh(command)
    declare_console(command)
    declare_retired(command)
    declare_policy(command)
    return command^


def job_names() -> List[String]:
    """The names a `--job-every` takes, in the order of `JOBS` of the Rust."""
    var names = List[String]()
    names.append(JOB_ALERTS)
    names.append(JOB_REQUEST_EXPIRY)
    names.append(JOB_PRUNE)
    names.append(JOB_XCODE_FEED)
    return names^


def _job_every_name(text: String) -> String:
    """The part of a `--job-every` value before its first `=` (the whole text when there is none)."""
    var eq = text.find("=").or_else(-1)
    if eq < 0:
        return text.copy()
    return String(text[byte=:eq])


def job_every_refusal(text: String) -> Optional[String]:
    """Why `text` is no `NAME=SECS` of `--job-every`, in the words of the Rust's `job_every`; none when it is."""
    var eq = text.find("=").or_else(-1)
    if eq < 0:
        return Optional[String](String(debug_str(text), " is not NAME=SECS"))
    var name = String(text[byte=:eq])
    var from_secs = eq + 1
    var secs = String(text[byte=from_secs:])
    var known = False
    var names = job_names()
    for i in range(len(names)):
        if names[i] == name:
            known = True
    if not known:
        return Optional[String](String("no job is named ", debug_str(name), ": one of ", joined(names, ", ")))
    var reason = String()
    var n = read_uint64(secs, reason)
    if reason.byte_length() > 0 or n == 0:
        return Optional[String](String(debug_str(secs), " is not a number of seconds of at least 1"))
    return Optional[String]()


def _clamp(n: UInt64) -> Int:
    """`n` as an `Int`, at most the largest `Int`."""
    if n > I64_MAX:
        return Int(I64_MAX)
    return Int(n)


struct ServeFlags(Copyable, Movable):
    """The values of the flags of `serve`: one field per flag, named as the Rust names it, with the type the Rust reads it as
    (`u64` flags are `UInt64`; `usize`, `u32` and `u8` flags are `Int`, and so is `--console-max-sessions`). A socket address is the text of its `Display`."""

    var config: Optional[String]
    """`--config`: always none once the file was expanded (flags_file.mojo)."""
    var heartbeat_listen: String
    var heartbeat_proxy_protocol_from: List[String]
    var private_listen: String
    """`--private-listen`, or `--control-listen`, whichever was given."""
    var private_listen_wildcard: Bool
    var lan_listen: Optional[String]
    var lan_listen_wildcard: Bool
    var lan_address: Optional[String]
    var lan_names: List[String]
    """`--lan-name`, repeatable."""
    var health_listen: Optional[String]
    var health_listen_wildcard: Bool
    var drain_delay_secs: UInt64
    var tls_cert: String
    var tls_key: String
    var client_ca: String
    var database_dsn_file: String
    var halt_marker_file: String
    var database_pool: Int
    var instance_beat_secs: UInt64
    var migrate_ddl_lock_timeout_ms: UInt64
    var migrate_retry_secs: UInt64
    var migrate_attempts: Int
    var operator_gate_wait_ms: UInt64
    var session_touch_secs: UInt64
    var job_tick_secs: UInt64
    var job_every: List[String]
    """`--job-every`: each `NAME=SECS` as given, in order; only jobs this build runs (`request-expiry`, `prune`)."""
    var beat_reorder_secs: UInt64
    var macos_update_via: String
    var oidc_config: String
    var tokens_file: Optional[String]
    var operator_keys_file: Optional[String]
    var host_prerequisites_file: Optional[String]
    var operator_token_file: Optional[String]
    var initial_admin_file: Optional[String]
    var initial_password_secs: UInt64
    var password_memory_kib: Int
    var password_iterations: Int
    var password_parallelism: Int
    var password_min_length: Int
    var session_idle_secs: UInt64
    var session_max_secs: UInt64
    var session_max_count: Int
    var login_max_failures: Int
    var login_lockout_secs: UInt64
    var login_max_hashes: Int
    var login_max_tracked: Int
    var ssh: SshFlags
    """The SSH flags, as `ssh_signing` takes them."""
    var ssh_ca_secret_file: Optional[String]
    """`--ssh-ca-secret-file`, as `ssh.ssh_ca_secret_file` holds it (the SSH CA is on when it is given)."""
    var ssh_max_tunnels: Int
    """`--ssh-max-tunnels`, as `ssh.ssh_max_tunnels` holds it."""
    var console_operators_file: Optional[String]
    var console_targets_file: Optional[String]
    var console_bmc_credential_file: Optional[String]
    var console_ipmitool: String
    var console_ipmi_cipher: Int
    var console_ipmi_privilege: String
    """`user`, `operator` or `administrator`."""
    var console_ipmi_timeout_s: Int
    var console_ipmi_retries: Int
    var console_attach_s: UInt64
    var console_max_sessions: Int
    var console_idle_s: UInt64
    var console_total_s: UInt64
    var console_connect_timeout_s: UInt64
    var console_quiet_s: UInt64
    var rollout_file: Optional[String]
    """`--rollout-file`: accepted by the parser, refused at start."""
    var legacy_service: Optional[String]
    var role_uri_prefix: String
    var host_role_uri_prefix: String
    var tls_reload_secs: UInt64
    var ca_key_file: Optional[String]
    var ca_init: Bool
    var server_cert_file: Optional[String]
    var server_names: List[String]
    """`--server-name`, repeatable."""
    var max_pending_enrollments: Optional[UInt64]
    var host_cert_validity_secs: UInt64
    var enrollment_request_ttl: UInt64
    """Seconds: `--enrollment-request-ttl` read as `72h`, `90m`."""
    var record_approve_for: UInt64
    """Seconds."""
    var record_approve_max: UInt64
    """Seconds."""
    var ui_dir: Optional[String]
    var quiet_secs: UInt64
    var clock_skew_secs: UInt64
    var live_rollouts: Int
    var repository_discover_secs: UInt64
    var repository_descriptor_max_bytes: Int
    var given: List[String]
    """The flags given on the command line, each as `--name`, in the order they are declared."""
    var retired: List[String]
    """The retired flags given, each as `--name`, in the order of `RetiredFlags::given`."""

    def __init__(out self):
        """No flag given and no value read: the text empty, the numbers 0, the options none. `from_parsed` fills in every field
        (the defaults are the parser's)."""
        self.config = None
        self.heartbeat_listen = String()
        self.heartbeat_proxy_protocol_from = List[String]()
        self.private_listen = String()
        self.private_listen_wildcard = False
        self.lan_listen = None
        self.lan_listen_wildcard = False
        self.lan_address = None
        self.lan_names = List[String]()
        self.health_listen = None
        self.health_listen_wildcard = False
        self.drain_delay_secs = 0
        self.tls_cert = String()
        self.tls_key = String()
        self.client_ca = String()
        self.database_dsn_file = String()
        self.halt_marker_file = String()
        self.database_pool = 0
        self.instance_beat_secs = 0
        self.migrate_ddl_lock_timeout_ms = 0
        self.migrate_retry_secs = 0
        self.migrate_attempts = 0
        self.operator_gate_wait_ms = 0
        self.session_touch_secs = 0
        self.job_tick_secs = 0
        self.job_every = List[String]()
        self.beat_reorder_secs = 0
        self.macos_update_via = String()
        self.oidc_config = String()
        self.tokens_file = None
        self.operator_keys_file = None
        self.host_prerequisites_file = None
        self.operator_token_file = None
        self.initial_admin_file = None
        self.initial_password_secs = 0
        self.password_memory_kib = 0
        self.password_iterations = 0
        self.password_parallelism = 0
        self.password_min_length = 0
        self.session_idle_secs = 0
        self.session_max_secs = 0
        self.session_max_count = 0
        self.login_max_failures = 0
        self.login_lockout_secs = 0
        self.login_max_hashes = 0
        self.login_max_tracked = 0
        self.ssh = SshFlags()
        self.ssh_ca_secret_file = None
        self.ssh_max_tunnels = 0
        self.console_operators_file = None
        self.console_targets_file = None
        self.console_bmc_credential_file = None
        self.console_ipmitool = String()
        self.console_ipmi_cipher = 0
        self.console_ipmi_privilege = String()
        self.console_ipmi_timeout_s = 0
        self.console_ipmi_retries = 0
        self.console_attach_s = 0
        self.console_max_sessions = 0
        self.console_idle_s = 0
        self.console_total_s = 0
        self.console_connect_timeout_s = 0
        self.console_quiet_s = 0
        self.rollout_file = None
        self.legacy_service = None
        self.role_uri_prefix = String()
        self.host_role_uri_prefix = String()
        self.tls_reload_secs = 0
        self.ca_key_file = None
        self.ca_init = False
        self.server_cert_file = None
        self.server_names = List[String]()
        self.max_pending_enrollments = None
        self.host_cert_validity_secs = 0
        self.enrollment_request_ttl = 0
        self.record_approve_for = 0
        self.record_approve_max = 0
        self.ui_dir = None
        self.quiet_secs = 0
        self.clock_skew_secs = 0
        self.live_rollouts = 0
        self.repository_discover_secs = 0
        self.repository_descriptor_max_bytes = 0
        self.given = List[String]()
        self.retired = List[String]()

    def retired_given(self) -> List[String]:
        """The retired flags that were given, each as `--name`, in the order of the Rust's `RetiredFlags::given`: the start logs
        `warn` `retired, ignored` with `flag=<name>` for each."""
        return self.retired.copy()

    def was_given(self, flag: String) -> Bool:
        """Whether `flag`, written with its `--` (`--lan-listen`), was given on the command line."""
        for i in range(len(self.given)):
            if self.given[i] == flag:
                return True
        return False

    @staticmethod
    def from_parsed(parsed: Parsed) raises CliError -> ServeFlags:
        """The flags `parsed` (read with `serve_command`) holds, each value checked as its Rust type reads it. Raises the refusal of
        the first value that is not one, or else of the first flag this build does not serve."""
        var flags = ServeFlags()
        _read_listen(parsed, flags)
        _read_store(parsed, flags)
        _read_operators(parsed, flags)
        _read_ssh(parsed, flags.ssh)
        flags.ssh_ca_secret_file = flags.ssh.ssh_ca_secret_file.copy()
        flags.ssh_max_tunnels = _clamp(flags.ssh.ssh_max_tunnels)
        _read_console(parsed, flags)
        _read_policy(parsed, flags)
        var declared = serve_command().flags.copy()
        for i in range(len(declared)):
            if parsed.given(declared[i].name):
                flags.given.append(String("--", declared[i].name))
        var retired = retired_names()
        for i in range(len(retired)):
            if parsed.given(retired[i]):
                flags.retired.append(String("--", retired[i]))
        _refuse_unserved(parsed, flags)
        return flags^


def serve_flags(args: List[String]) raises CliError -> ServeFlags:
    """The flags `args` give (the words after `serve`), read with `serve_command` and `ServeFlags.from_parsed`."""
    var parsed = serve_command().parse(args)
    return ServeFlags.from_parsed(parsed)


# -----------------------------------------------------------------------------
# Reading the groups.
# -----------------------------------------------------------------------------


def _missing_private_listen() -> CliError:
    """clap's refusal of a command line with neither `--private-listen` nor `--control-listen`."""
    var usage = String("hostkeeper-coordinator serve [OPTIONS]")
    var command = serve_command()
    for j in range(len(command.flags)):
        ref flag = command.flags[j]
        if (flag.is_required or flag.name == "private-listen") and not flag.is_hidden:
            usage += String(" ", flag.spec())
    return CliError(
        CliErrorKind.MISSING_REQUIRED,
        String("--private-listen"),
        String(
            "error: the following required arguments were not provided:\n  --private-listen <PRIVATE_LISTEN>\n\nUsage: ",
            usage,
            "\n\nFor more information, try '--help'.\n",
        ),
        EXIT_USAGE,
    )


def _read_listen(parsed: Parsed, mut flags: ServeFlags) raises CliError:
    if parsed.has("config"):
        flags.config = Optional[String](parsed.string("config"))
    flags.heartbeat_listen = socket_addr(parsed, "heartbeat-listen")
    flags.heartbeat_proxy_protocol_from = parsed.strings("heartbeat-proxy-protocol-from")
    for i in range(len(flags.heartbeat_proxy_protocol_from)):
        var value = flags.heartbeat_proxy_protocol_from[i].copy()
        try:
            _ = ProxySource.parse(value)
        except e:
            raise refused_value("--heartbeat-proxy-protocol-from <ADDRESS[/BITS]>", value, e.message())
    var private_name = String()
    if parsed.given("private-listen"):
        private_name = "private-listen"
    elif parsed.given("control-listen"):
        private_name = "control-listen"
    else:
        raise _missing_private_listen()
    flags.private_listen = socket_addr(parsed, private_name)
    flags.private_listen_wildcard = parsed.switch("private-listen-wildcard")
    flags.lan_listen = optional_socket_addr(parsed, "lan-listen")
    flags.lan_listen_wildcard = parsed.switch("lan-listen-wildcard")
    if parsed.has("lan-address"):
        var address = IpAddr.parse(parsed.string("lan-address"))
        if not address:
            fail(parsed, "lan-address", String("invalid IP address syntax"))
        flags.lan_address = Optional[String](String(address.value()))
    flags.lan_names = parsed.strings("lan-name")
    flags.health_listen = optional_socket_addr(parsed, "health-listen")
    flags.health_listen_wildcard = parsed.switch("health-listen-wildcard")
    flags.drain_delay_secs = parsed.unsigned("drain-delay-secs")
    flags.tls_cert = parsed.string("tls-cert")
    flags.tls_key = parsed.string("tls-key")
    flags.client_ca = parsed.string("client-ca")


def _read_store(parsed: Parsed, mut flags: ServeFlags) raises CliError:
    flags.database_dsn_file = parsed.string("database-dsn-file")
    flags.halt_marker_file = parsed.string("halt-marker-file")
    flags.database_pool = _clamp(non_zero(parsed, "database-pool", U64_MAX))
    flags.instance_beat_secs = non_zero(parsed, "instance-beat-secs", U64_MAX)
    flags.migrate_ddl_lock_timeout_ms = bounded(parsed, "migrate-ddl-lock-timeout-ms", 1, 4999)
    flags.migrate_retry_secs = parsed.unsigned("migrate-retry-secs")
    flags.migrate_attempts = _clamp(non_zero(parsed, "migrate-attempts", U32_MAX))
    flags.operator_gate_wait_ms = non_zero(parsed, "operator-gate-wait-ms", U64_MAX)
    flags.session_touch_secs = parsed.unsigned("session-touch-secs")
    flags.job_tick_secs = non_zero(parsed, "job-tick-secs", U64_MAX)
    var every = parsed.strings("job-every")
    for i in range(len(every)):
        var why = job_every_refusal(every[i])
        if why:
            raise refused_value("--job-every <NAME=SECS>", every[i], why.value())
        flags.job_every.append(every[i].copy())
    flags.beat_reorder_secs = below(parsed, "beat-reorder-secs", 1, DOWN_AFTER_SECS)
    var via = parsed.string("macos-update-via")
    if via == "apple-business":
        fail(
            parsed,
            "macos-update-via",
            String(
                "apple-business is not built: Apple Business offers no call that installs an update on one Mac; only daemon is taken"
            ),
        )
    elif via != "daemon":
        fail(parsed, "macos-update-via", String("only daemon is taken"))
    flags.macos_update_via = via^


def _read_operators(parsed: Parsed, mut flags: ServeFlags) raises CliError:
    flags.oidc_config = parsed.string("oidc-config")
    flags.tokens_file = optional_string(parsed, "tokens-file")
    flags.operator_keys_file = optional_string(parsed, "operator-keys-file")
    flags.host_prerequisites_file = optional_string(parsed, "host-prerequisites-file")
    flags.operator_token_file = optional_string(parsed, "operator-token-file")
    flags.initial_admin_file = optional_string(parsed, "initial-admin-file")
    flags.initial_password_secs = bounded(parsed, "initial-password-secs", 1, 3600)
    flags.password_memory_kib = _clamp(fits(parsed, "password-memory-kib", U32_MAX))
    flags.password_iterations = _clamp(fits(parsed, "password-iterations", U32_MAX))
    flags.password_parallelism = _clamp(fits(parsed, "password-parallelism", U32_MAX))
    flags.password_min_length = _clamp(bounded(parsed, "password-min-length", 1, 256))
    flags.session_idle_secs = at_least(parsed, "session-idle-secs", 1)
    flags.session_max_secs = at_least(parsed, "session-max-secs", 1)
    flags.session_max_count = _clamp(at_least(parsed, "session-max-count", 1))
    flags.login_max_failures = _clamp(at_least_u32(parsed, "login-max-failures", 1))
    flags.login_lockout_secs = at_least(parsed, "login-lockout-secs", 1)
    flags.login_max_hashes = _clamp(at_least(parsed, "login-max-hashes", 1))
    flags.login_max_tracked = _clamp(at_least(parsed, "login-max-tracked", 1))


def _read_ssh(parsed: Parsed, mut ssh: SshFlags) raises CliError:
    var ranges = SshFlags.ranges()
    for i in range(len(ranges)):
        _ = bounded(parsed, String(ranges[i].flag[byte=2:]), ranges[i].low, ranges[i].high)
    ssh.ssh_ca_secret_file = optional_string(parsed, "ssh-ca-secret-file")
    ssh.ssh_operators_file = optional_string(parsed, "ssh-operators-file")
    ssh.ssh_cp_ca_secret_file = optional_string(parsed, "ssh-cp-ca-secret-file")
    ssh.ssh_cp_ca_public_file = optional_string(parsed, "ssh-cp-ca-public-file")
    ssh.ssh_control_plane_host = parsed.strings("ssh-control-plane-host")
    if parsed.string("ssh-signing-key") == "next":
        ssh.ssh_signing_key = SigningKey.NEXT
    else:
        ssh.ssh_signing_key = SigningKey.CURRENT
    ssh.ssh_cert_ttl_s = parsed.unsigned("ssh-cert-ttl-s")
    ssh.ssh_login_user_linux = parsed.string("ssh-login-user-linux")
    ssh.ssh_login_user_macos = parsed.string("ssh-login-user-macos")
    if parsed.string("ssh-password-auth") == "off":
        ssh.ssh_password_auth = PasswordAuth.OFF
    else:
        ssh.ssh_password_auth = PasswordAuth.KEEP
    ssh.ssh_live_s = parsed.unsigned("ssh-live-s")
    ssh.ssh_idle_s = parsed.unsigned("ssh-idle-s")
    ssh.ssh_max_session_s = parsed.unsigned("ssh-max-session-s")
    ssh.ssh_dial_timeout_s = parsed.unsigned("ssh-dial-timeout-s")
    ssh.ssh_max_tunnels = parsed.unsigned("ssh-max-tunnels")
    ssh.ssh_max_tunnels_per_operator = parsed.unsigned("ssh-max-tunnels-per-operator")
    ssh.ssh_revoke_poll_s = parsed.unsigned("ssh-revoke-poll-s")
    ssh.ssh_drain_s = parsed.unsigned("ssh-drain-s")


def _read_console(parsed: Parsed, mut flags: ServeFlags) raises CliError:
    flags.console_operators_file = optional_string(parsed, "console-operators-file")
    flags.console_targets_file = optional_string(parsed, "console-targets-file")
    flags.console_bmc_credential_file = optional_string(parsed, "console-bmc-credential-file")
    flags.console_ipmitool = parsed.string("console-ipmitool")
    flags.console_ipmi_cipher = _clamp(bounded(parsed, "console-ipmi-cipher", 0, 20))
    flags.console_ipmi_privilege = parsed.string("console-ipmi-privilege")
    flags.console_ipmi_timeout_s = _clamp(bounded(parsed, "console-ipmi-timeout-s", 1, 60))
    flags.console_ipmi_retries = _clamp(bounded(parsed, "console-ipmi-retries", 0, 10))
    flags.console_attach_s = bounded(parsed, "console-attach-s", 1, 600)
    flags.console_max_sessions = _clamp(bounded(parsed, "console-max-sessions", 1, 256))
    flags.console_idle_s = bounded(parsed, "console-idle-s", 1, 86400)
    flags.console_total_s = bounded(parsed, "console-total-s", 1, 604800)
    flags.console_connect_timeout_s = bounded(parsed, "console-connect-timeout-s", 1, 60)
    flags.console_quiet_s = bounded(parsed, "console-quiet-s", 1, 3600)


def _seconds(parsed: Parsed, name: String, record_window: Bool) raises CliError -> UInt64:
    """The time `--<name>` holds (`90m`, `72h`), in seconds, refused with the words of `request_ttl_secs` or `record_window_secs`."""
    var text = parsed.string(name)
    var secs: UInt64 = 0
    var why = Optional[String]()
    try:
        if record_window:
            secs = record_window_secs(text)
        else:
            secs = request_ttl_secs(text)
    except e:
        why = Optional[String](String(e))
    if why:
        fail(parsed, name, why.value())
    return secs


def _read_policy(parsed: Parsed, mut flags: ServeFlags) raises CliError:
    flags.rollout_file = optional_string(parsed, "rollout-file")
    flags.legacy_service = optional_string(parsed, "legacy-service")
    flags.role_uri_prefix = parsed.string("role-uri-prefix")
    flags.host_role_uri_prefix = parsed.string("host-role-uri-prefix")
    flags.tls_reload_secs = at_least(parsed, "tls-reload-secs", 1)
    flags.ca_key_file = optional_string(parsed, "ca-key-file")
    flags.ca_init = parsed.switch("ca-init")
    flags.server_cert_file = optional_string(parsed, "server-cert-file")
    flags.server_names = parsed.strings("server-name")
    if parsed.has("max-pending-enrollments"):
        flags.max_pending_enrollments = Optional[UInt64](at_least(parsed, "max-pending-enrollments", 1))
    flags.host_cert_validity_secs = bounded(
        parsed, "host-cert-validity-secs", HOST_CERT_VALIDITY_FLOOR_SECS, HOST_VALIDITY_SECS
    )
    flags.enrollment_request_ttl = _seconds(parsed, "enrollment-request-ttl", False)
    flags.record_approve_for = _seconds(parsed, "record-approve-for", True)
    flags.record_approve_max = _seconds(parsed, "record-approve-max", True)
    flags.ui_dir = optional_string(parsed, "ui-dir")
    flags.quiet_secs = parsed.unsigned("quiet-secs")
    flags.clock_skew_secs = parsed.unsigned("clock-skew-secs")
    flags.live_rollouts = _clamp(bounded(parsed, "live-rollouts", 1, 16))
    flags.repository_discover_secs = at_least(parsed, "repository-discover-secs", 1)
    flags.repository_descriptor_max_bytes = _clamp(bounded(parsed, "repository-descriptor-max-bytes", 1, DESCRIPTOR_MAX_BYTES))


# -----------------------------------------------------------------------------
# What this build does not serve.
# -----------------------------------------------------------------------------


def _check_unserved_values(parsed: Parsed) raises CliError:
    """The values of the flags this build refuses, checked as the Rust's types check them, so that a bad value keeps clap's words."""
    if parsed.given("audit-max-bytes"):
        _ = non_zero(parsed, "audit-max-bytes", U64_MAX)
    if parsed.given("audit-retained-segments"):
        _ = non_zero(parsed, "audit-retained-segments", U64_MAX)
    if parsed.given("xcode-max-bytes"):
        _ = at_least(parsed, "xcode-max-bytes", 1)
    if parsed.given("alert-refuses-jobs-secs"):
        _ = at_least(parsed, "alert-refuses-jobs-secs", 1)
    if parsed.given("alert-silent-host-secs"):
        _ = at_least(parsed, "alert-silent-host-secs", 1)
    if parsed.given("alert-unhealthy-secs"):
        _ = at_least(parsed, "alert-unhealthy-secs", 1)
    if parsed.given("alert-restarts"):
        _ = fits(parsed, "alert-restarts", U32_MAX)


def _refuse_unserved(parsed: Parsed, flags: ServeFlags) raises CliError:
    """Refuses the first flag this build does not serve, by name."""
    _check_unserved_values(parsed)
    var files = List[String]()
    files.append("state-file")
    files.append("ops-file")
    files.append("enrollment-dir")
    files.append("audit-max-bytes")
    files.append("audit-retained-segments")
    for i in range(len(files)):
        if parsed.given(files[i]):
            raise not_served(String("--", files[i]), _UNSERVED_FILES)
    if parsed.given("xcode-dir"):
        raise not_served("--xcode-dir", _UNSERVED_XCODE)
    if parsed.given("xcode-feed-url") and parsed.string("xcode-feed-url").byte_length() > 0:
        raise not_served("--xcode-feed-url", _UNSERVED_XCODE)
    if parsed.given("xcode-max-bytes"):
        raise not_served("--xcode-max-bytes", _UNSERVED_XCODE)
    if parsed.given("job-server-metrics-url") and parsed.string("job-server-metrics-url").byte_length() > 0:
        raise not_served("--job-server-metrics-url", _UNSERVED_ALERTS)
    var alerts = List[String]()
    alerts.append("alert-refuses-jobs-secs")
    alerts.append("alert-silent-host-secs")
    alerts.append("alert-cert-window-secs")
    alerts.append("alert-unhealthy-secs")
    alerts.append("alert-restarts")
    alerts.append("alert-cause-window-secs")
    for i in range(len(alerts)):
        if parsed.given(alerts[i]):
            raise not_served(String("--", alerts[i]), _UNSERVED_ALERTS)
    for i in range(len(flags.job_every)):
        var name = _job_every_name(flags.job_every[i])
        if name == JOB_ALERTS or name == JOB_XCODE_FEED:
            raise not_served(
                String("--job-every ", flags.job_every[i]), String("the job ", name, " is not run by this build")
            )
