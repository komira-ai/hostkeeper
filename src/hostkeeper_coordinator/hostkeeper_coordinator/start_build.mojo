# =============================================================================
# start_build.mojo -- from the flags of `serve` to the parts the coordinator runs on.
# =============================================================================
#
# The port of `build_on` of crates/hostkeeper-coordinator/src/config.rs (and of config_state.rs's database arm, config_ssh.rs's `attach` and console/flags.rs's
# `console`). `build(flags, io)` keeps the Rust order, so a refusal that needs no database is given before the database is opened:
#
#    1. `--rollout-file` is refused.            2. the retired flags are warned about.       3. `check_listen`.
#    4. the quiet floor (`--quiet-secs` under 30).   5. `RecordWindow`.                          6. the token flags.
#    7. the operator keys, the host prerequisites and the console files.   8. the OIDC allow-list, each entry's host groups and services.   9. the issuer's key source.
#   10. the store (the database of `--database-dsn-file`, the halt marker).  11. the verifier over the spent ids the store holds.   12. the stores over it.
#   13. the UI directory.   14. the coordinator's `with_*`.   15. the initial admin.   16. the login.   17. the SSH signing and the tunnels.   18. the enrollment and the TLS sources.
#
# Differences from the Rust, stated:
#   * The state is the database's and always there: `--database-dsn-file` and `--halt-marker-file` are required (flags.mojo), and there is no lock of state files.
#   * The Api is ONE concrete type (`ProdApi`): its `E` is `MaybeEnrolling[EnrollmentPort[..]]`, so a coordinator with no `--ca-key-file` has `NoEnrolling`'s answers.
#   * The Xcode, alerts, job-server and side stores are not wired (flags.mojo refuses their flags by name); the hardware log, baselines and unhealthy stores are not routed.
#   * The sessions and the failed logins are held in memory by the Api (step H11), not in rows; the jobs' periods are seeded by `PgJobs.start`.
#   * `HttpsKeys` reads nothing at start (the Rust `HttpsKeys::new` does not either): a key source that cannot be made is `StartError.keys`.
#   * `_n`, `_u`, `_text` and `_opt` read the numbers and texts of the flags, so a change of a field's type (Int, UInt64, UInt32; String or an address) is a change of one
#     helper.
#   * The Rust `UiDir::new` check is `UiDir(path)` of hostkeeper_coordinator_api.ui; the directory `/usr/share/hostkeeper-coordinator/ui` is served when `--ui-dir` is not
#     given and it is a directory.
# =============================================================================

from std.memory import ArcPointer
from std.os.path import isdir

from log import ArgStr, Field, warn
from sync import SpinMutex

from hostkeeper_config.ip import IpAddr
from hostkeeper_console.ipmi import Privilege, Settings
from hostkeeper_console.session import Bounds, Sessions as ConsoleSessions
from hostkeeper_coordinator_api.account_store import AccountStore
from hostkeeper_coordinator_api.api import Api, ApiConfig
from hostkeeper_coordinator_api.health import Serving
from hostkeeper_coordinator_api.initial_admin import InitialAdmin, adopt_initial_admin
from hostkeeper_coordinator_api.enrollment_port import EnrollmentPort
from hostkeeper_coordinator_api.login_limiter import LoginLimiter
from hostkeeper_coordinator_api.operator_keys import OperatorKeys
from hostkeeper_coordinator_api.passwords import HashSlots, PasswordSettings, Passwords
from hostkeeper_coordinator_api.proxy_protocol import Proxies, ProxySource
from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.sessions import Sessions
from hostkeeper_coordinator_api.tls_source import TlsSource
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.ui import UiDir
from hostkeeper_coordinator_console.console import Console
from hostkeeper_coordinator_console.dial import Dial, SCREEN_SHARING_PORT
from hostkeeper_coordinator_console.files import ConsoleFiles, Paths
from hostkeeper_coordinator_console.ipmitool import Ipmitool
from hostkeeper_coordinator_console.tool import AnyTool
from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.layout_store import LayoutStore
from hostkeeper_coordinator_groups.prerequisites import HostPrerequisites
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_coordinator_ssh.config_ssh import ssh_signing
from hostkeeper_coordinator_ssh.ssh_book_any import AnyBook
from hostkeeper_coordinator_ssh.ssh_book_pg import PgBook
from hostkeeper_coordinator_ssh.ssh_host_port import Dialer
from hostkeeper_coordinator_ssh.ssh_ledger_any import AnyLedger
from hostkeeper_coordinator_ssh.ssh_ledger_pg import PgLedger
from hostkeeper_coordinator_ssh.ssh_sign import Signing
from hostkeeper_coordinator_ssh.ssh_tunnel import Limits, Tunnels, instance_id
from hostkeeper_coordinator_store.backend import Spent
from hostkeeper_coordinator_enrollment.random import OsRandom
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.inventory_window import RecordWindow
from hostkeeper_coordinator_store.ops_store import OpsStore
from hostkeeper_coordinator_store.pg_records import PgRecords
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_store.verdict_store import VerdictFile
from hostkeeper_oidc import AllowList, Verifier
from hostkeeper_oidc.https import HttpsKeys, Roots
from hostkeeper_enrollment.validity import SystemClock
from hostkeeper_oidc.tls_getter import TlsDocumentGetter
from hostkeeper_steps._sys import read_text
from hostkeeper_wire.identity import SanPrefixes
from hostkeeper_wire.secret import read_token

from hostkeeper_coordinator.enrollment_ops import CoreOps, core_ops
from hostkeeper_coordinator.flags import ServeFlags
from hostkeeper_coordinator.jobs import JobEvery, PgJobs, job_every, job_periods
from hostkeeper_coordinator.listen_check import check_listen, server_dns_names, server_ips
from hostkeeper_coordinator.program_enrolling import MaybeEnrolling
from hostkeeper_coordinator.shared_api import SharedApi
from hostkeeper_coordinator.start_enroll import ProdEnrollment, Store, clients_path, make_enrollment
from hostkeeper_coordinator.start_error import StartError
from hostkeeper_coordinator.store_open import WallClock, holder_of, listen_text, open_database, store_options
from hostkeeper_coordinator.ticks import Stop
from hostkeeper_coordinator.version import COMMIT, VERSION

comptime _MODULE = "hostkeeper_coordinator.start_build"

comptime QUIET_FLOOR_SECS: UInt64 = 30
"""The least `--quiet-secs`: two heartbeat intervals (`QUIET_START`)."""
comptime DEFAULT_UI_DIR: StaticString = "/usr/share/hostkeeper-coordinator/ui"
"""The directory served under `/ui/` when `--ui-dir` is not given and this is a directory."""
comptime KEY_FETCH_TIMEOUT_SECS: UInt64 = 10
"""How long the issuer's key document may take (`KEY_FETCH_TIMEOUT`)."""
comptime KEY_REFETCH_SECS: UInt64 = 30
"""How seldom an unknown `kid` makes the keys be fetched again (`KEY_REFETCH`)."""
comptime SSH_PORT: UInt16 = 22
"""The port a tunnel dials on a host."""
comptime NANOS: Int = 1_000_000_000

comptime ProdPort = EnrollmentPort[PgRecords[WallClock], SystemClock, CoreOps[Store], OsRandom]
"""The port of the production enrollment."""
comptime ProdEnrolled = MaybeEnrolling[ProdPort]
"""The Api's enrollment: the port of the production enrollment, or none."""
comptime ProdKeys = HttpsKeys[TlsDocumentGetter]
"""The Api's key source."""
comptime ProdSpent = Spent[Store, WallClock]
"""The Api's spent ids."""
comptime ProdApi = Api[Store, ProdEnrolled, ProdKeys, ProdSpent, WallClock]
"""The one type of `Api` the program runs."""
comptime ProdShared = SharedApi[Store, ProdEnrolled, ProdKeys, ProdSpent, WallClock]
"""The one type of shared `Api` the program runs."""


# ---- the reads of the flags --------------------------------------------------------------------------------------------------------------


def _n(x: Int) -> Int:
    return x


def _n(x: UInt64) -> Int:
    if x > UInt64(Int.MAX):
        return Int.MAX
    return Int(x)


def _n(x: UInt32) -> Int:
    return Int(x)


def _u(x: UInt64) -> UInt64:
    return x


def _u(x: Int) -> UInt64:
    if x < 0:
        return 0
    return UInt64(x)


def _u(x: UInt32) -> UInt64:
    return UInt64(x)


def _text[T: Writable](x: T) -> String:
    """A flag's value as text: a path or an address as it was given."""
    return String(x)


def _opt[T: Copyable & Writable](x: Optional[T]) -> Optional[String]:
    """An optional flag's value as text."""
    if x:
        return Optional[String](String(x.value()))
    return Optional[String]()


def _privilege(x: Privilege) -> Privilege:
    return x


def _privilege(x: String) -> Privilege:
    if x == "user":
        return Privilege.USER
    if x == "operator":
        return Privilege.OPERATOR
    return Privilege.ADMINISTRATOR


# ---- the start's io and parts ------------------------------------------------------------------------------------------------------------


struct _OutCell(Movable):
    var mutex: SpinMutex
    var lines: List[String]
    var to_stdout: Bool

    def __init__(out self, to_stdout: Bool):
        self.mutex = SpinMutex()
        self.lines = List[String]()
        self.to_stdout = to_stdout


struct StartIo(Copyable, Movable):
    """Where the start writes, how it waits and what time it reads: the program's (`StartIo.program()`: stdout, the SIGTERM flag, the system's clocks, the
    listeners' addresses as flags give them) or a test's (`StartIo.test(...)`: a buffer, a `Stop` the test requests, a manual clock the test advances, port 0)."""

    var time: Time
    """The coordinator's clock: the system's, or a manual one a test advances (the drain's delay and the quiet period are counted on it)."""
    var stop: Stop
    """The stop a test requests; the program's is also the SIGTERM flag (`signals`)."""
    var signals: Bool
    """Whether the SIGTERM and SIGINT flag (`shutdown_requested()`) is polled besides `stop`."""
    var _out: ArcPointer[_OutCell]

    def __init__(out self, var time: Time, var stop: Stop, signals: Bool, to_stdout: Bool):
        self.time = time^
        self.stop = stop^
        self.signals = signals
        self._out = ArcPointer[_OutCell](_OutCell(to_stdout))

    @staticmethod
    def program() -> Self:
        """The program's io: the start line on stdout, the system's clocks, the signal flag polled."""
        return Self(Time.system(), Stop(), True, True)

    @staticmethod
    def test(var time: Time, var stop: Stop) -> Self:
        """A test's io: the start line is kept (`lines()`), `stop` is the stop, `time` the clock."""
        return Self(time^, stop^, False, False)

    def line(self, text: String):
        """Writes one line: to stdout in the program, to the buffer in a test."""
        self._out[].mutex.lock()
        if self._out[].to_stdout:
            print(text)
        else:
            self._out[].lines.append(text.copy())
        self._out[].mutex.unlock()

    def lines(self) -> List[String]:
        """The lines a test's io was given, in order."""
        self._out[].mutex.lock()
        var out = self._out[].lines.copy()
        self._out[].mutex.unlock()
        return out^


struct TlsFiles(Copyable, Movable):
    """The files a listener's TLS configuration is read from."""

    var cert: String
    var key: String
    var client_ca: Optional[String]

    def __init__(out self, var cert: String, var key: String, var client_ca: Optional[String]):
        self.cert = cert^
        self.key = key^
        self.client_ca = client_ca^


struct ServerCert(Copyable, Movable):
    """What the reload tick needs to look at the server certificate file again: the files and the names it is made for."""

    var path: String
    var ca_key: String
    var clients: String
    var client_ca: String
    var names: List[String]
    var ips: List[IpAddr]

    def __init__(
        out self,
        var path: String,
        var ca_key: String,
        var clients: String,
        var client_ca: String,
        var names: List[String],
        var ips: List[IpAddr],
    ):
        self.path = path^
        self.ca_key = ca_key^
        self.clients = clients^
        self.client_ca = client_ca^
        self.names = names^
        self.ips = ips^


struct Parts(Movable):
    """What `build` gives `run`: the shared Api, the TLS sources and files of the two TLS listeners, the proxies of the heartbeat listener, the store, the jobs and
    the flags the run reads."""

    var api: ProdShared
    var heartbeat_tls: TlsSource
    var control_tls: TlsSource
    var heartbeat_files: TlsFiles
    var control_files: TlsFiles
    var proxies: Proxies
    var store: Store
    var jobs: PgJobs[WallClock]
    var server_cert: Optional[ServerCert]
    var serving: Serving
    var flags: ServeFlags

    def __init__(
        out self,
        var api: ProdShared,
        var heartbeat_tls: TlsSource,
        var control_tls: TlsSource,
        var heartbeat_files: TlsFiles,
        var control_files: TlsFiles,
        var proxies: Proxies,
        var store: Store,
        var jobs: PgJobs[WallClock],
        var server_cert: Optional[ServerCert],
        var serving: Serving,
        var flags: ServeFlags,
    ):
        self.api = api^
        self.heartbeat_tls = heartbeat_tls^
        self.control_tls = control_tls^
        self.heartbeat_files = heartbeat_files^
        self.control_files = control_files^
        self.proxies = proxies^
        self.store = store^
        self.jobs = jobs^
        self.server_cert = server_cert^
        self.serving = serving^
        self.flags = flags^


# ---- the steps of build ------------------------------------------------------------------------------------------------------------------


def _tokens(flags: ServeFlags) raises StartError -> OperatorTokens:
    """The operator's tokens: `--tokens-file`, or the one token of `--operator-token-file`; both is refused, neither is refused unless `--initial-admin-file` is given."""
    var tokens_file = _opt(flags.tokens_file)
    var token_file = _opt(flags.operator_token_file)
    var initial = Bool(_opt(flags.initial_admin_file))
    if tokens_file and token_file:
        raise StartError.token_flags()
    if tokens_file:
        try:
            return OperatorTokens.from_file(tokens_file.value())
        except e:
            raise StartError.tokens(String(e))
    if token_file:
        try:
            return OperatorTokens.single(read_token(token_file.value()))
        except e:
            raise StartError.operator_token(String(e))
    if initial:
        return OperatorTokens()
    raise StartError.no_token_flag()


def _console(flags: ServeFlags) raises StartError -> Console:
    """The console: its files when both the operators file and the BMC credential file are given, the ipmitool, the settings, the sessions' bounds, the dial and the quiet period."""
    var operators = _opt(flags.console_operators_file)
    var credential = _opt(flags.console_bmc_credential_file)
    var files = ConsoleFiles()
    if operators and credential:
        try:
            files = ConsoleFiles.read(Paths(operators.value(), _opt(flags.console_targets_file), credential.value()))
        except e:
            raise StartError.console(String(e))
    var settings = Settings(
        UInt8(_n(flags.console_ipmi_cipher)),
        _privilege(flags.console_ipmi_privilege),
        UInt32(_n(flags.console_ipmi_timeout_s)),
        UInt32(_n(flags.console_ipmi_retries)),
    )
    var bounds = Bounds(
        _n(flags.console_max_sessions),
        _n(flags.console_attach_s) * NANOS,
        _n(flags.console_idle_s) * NANOS,
        _n(flags.console_total_s) * NANOS,
    )
    var console = Console(files^, AnyTool(Ipmitool.new(_text(flags.console_ipmitool), settings)), settings, ConsoleSessions(bounds))
    console.dial = Dial.tcp(SCREEN_SHARING_PORT, _n(flags.console_connect_timeout_s) * 1000)
    console.quiet_secs = _n(flags.console_quiet_s)
    return console^


def _allow_list(flags: ServeFlags, legacy: Optional[String]) raises StartError -> AllowList:
    """The OIDC allow-list of `--oidc-config`, each entry's host groups and services checked (`--oidc-config: entry N ...`)."""
    var text: String
    try:
        text = read_text(_text(flags.oidc_config))
    except e:
        raise StartError.oidc(String(e))
    var allow: AllowList
    try:
        allow = AllowList.parse(text)
    except e:
        raise StartError.oidc(String(e))
    var entries = allow.entries()
    for n in range(len(entries)):
        if entries[n].host_groups:
            var names = entries[n].host_groups.value().copy()
            for i in range(len(names)):
                try:
                    _ = GroupName.parse(names[i])
                except:
                    raise StartError.oidc_entry_host_group(n + 1, names[i])
        if not entries[n].services and not legacy:
            raise StartError.oidc_entry_unnamed(n + 1)
    return allow^


def _checks_before_store(flags: ServeFlags) raises StartError -> RecordWindow:
    """Steps 1 to 5 of the Rust `build_on`: what is refused before anything is read or opened."""
    if _opt(flags.rollout_file):
        raise StartError.rollout_file_retired()
    var retired = flags.retired_given()
    for i in range(len(retired)):
        warn["retired, ignored", _MODULE](Field("flag", ArgStr(retired[i])))
    check_listen(flags)
    if _u(flags.quiet_secs) < QUIET_FLOOR_SECS:
        raise StartError.quiet_below_floor(_u(flags.quiet_secs), QUIET_FLOOR_SECS)
    try:
        return RecordWindow.new(_u(flags.record_approve_for), _u(flags.record_approve_max))
    except e:
        raise StartError.record_window(String(e))


def build(flags: ServeFlags, io: StartIo) raises StartError -> Parts:
    """The parts the coordinator runs on, in the order of the Rust `build_on`.

    Raises `StartError`: a flag or file is refused (with the Rust text), the database cannot be opened, the CA or the server certificate cannot be made."""
    var window = _checks_before_store(flags)
    var tokens = _tokens(flags)
    var keys_file = _opt(flags.operator_keys_file)
    var operator_keys = OperatorKeys()
    if keys_file:
        try:
            operator_keys = OperatorKeys.from_file(keys_file.value())
        except e:
            raise StartError.operator_keys(String(e))
    var prerequisites_file = _opt(flags.host_prerequisites_file)
    var prerequisites = HostPrerequisites()
    if prerequisites_file:
        try:
            prerequisites = HostPrerequisites.from_file(prerequisites_file.value())
        except e:
            raise StartError.prerequisites(String(e))
    var console = _console(flags)
    var legacy = _opt(flags.legacy_service)
    var allow = _allow_list(flags, legacy)
    var prefixes: SanPrefixes
    try:
        prefixes = SanPrefixes.new(_text(flags.role_uri_prefix), _text(flags.host_role_uri_prefix))
    except e:
        raise StartError.prefixes(String(e))
    var issuer = allow.entries()[0].issuer.copy()
    var keys: ProdKeys
    try:
        keys = ProdKeys(issuer, TlsDocumentGetter.open(Roots.system(), KEY_FETCH_TIMEOUT_SECS))
    except e:
        raise StartError.keys(String(e))
    var password_settings = PasswordSettings(
        _n(flags.password_memory_kib), _n(flags.password_iterations), _n(flags.password_parallelism), _n(flags.password_min_length)
    )
    var passwords: Passwords
    try:
        passwords = Passwords.new(password_settings^)
    except e:
        raise StartError.password(String(e))
    var ui = _opt(flags.ui_dir)
    if not ui and isdir(String(DEFAULT_UI_DIR)):
        ui = Optional[String](String(DEFAULT_UI_DIR))
    if ui:
        try:
            _ = UiDir(ui.value())
        except e:
            raise StartError.ui_dir(String(e))

    # The store: the database of `--database-dsn-file`, the halt marker read as its state holds it.
    var marker = _text(flags.halt_marker_file)
    var listen = listen_text(flags.heartbeat_listen, flags.private_listen, flags.lan_listen)
    var options = store_options(
        _n(flags.database_pool),
        _n(flags.instance_beat_secs),
        _n(flags.migrate_retry_secs),
        _n(flags.migrate_attempts),
        _n(flags.migrate_ddl_lock_timeout_ms),
        _n(flags.operator_gate_wait_ms),
        _n(flags.beat_reorder_secs),
        _n(flags.quiet_secs),
        String(VERSION),
        listen,
    )
    var started = open_database(flags.database_dsn_file, marker, options^, holder_of(flags.server_names))
    var store = started.store.copy()
    var loaded = started.loaded.copy()
    var spent = ProdSpent(ArcPointer[Store](store.copy()), loaded.spent.copy(), WallClock())
    var verifier = Verifier[ProdKeys, ProdSpent, WallClock](allow.copy(), keys^, KEY_REFETCH_SECS, WallClock(), spent^)
    var ops = (
        OpsStore[Store].over(store.copy(), loaded.ops.copy())
        .with_facts(loaded.facts.copy())
        .with_marker(marker.copy())
        .with_record_window(window)
        .with_unix(UnixClock.system())
    )
    var desired = DesiredStore[Store].over(store.copy(), loaded.desired.copy())
    var verdicts = VerdictFile[Store].over(store.copy(), loaded.verdicts.copy())
    var accounts = AccountStore[Store](store.copy(), loaded.accounts.copy())
    var layout = LayoutStore[Store].over(store.copy(), loaded.layout.copy())

    # The coordinator: every `with_*` of the Rust that this build wires.
    var core = Core[Store](ops^, desired^, verdicts^, io.time.copy())
    core = core^.with_legacy_service(legacy.copy())
    core = core^.with_prefixes(prefixes^)
    core = core^.with_quiet(_n(flags.quiet_secs))
    core = core^.with_live_rollouts(_n(flags.live_rollouts))
    core = core^.with_skew_after(_n(flags.clock_skew_secs))
    if COMMIT != "":
        core = core^.with_commit(String(COMMIT))
    var coordinator = Coordinator[Store](core^, layout^).with_discovery(
        _n(flags.repository_discover_secs), _n(flags.repository_descriptor_max_bytes)
    )
    coordinator.listed_publishers = import_allow_list(allow.copy(), legacy.copy())

    # The SSH signing and the tunnels (step 17), then the enrollment (step 18): the coordinator is complete before the Api is.
    var random = ApiRandom.os()
    var signing: Optional[Signing[AnyLedger, ApiRandom]]
    try:
        signing = ssh_signing[AnyLedger, ApiRandom](
            flags.ssh, Optional[AnyLedger](AnyLedger(PgLedger.over(store))), ApiRandom.os()
        )
    except e:
        raise StartError.ssh(String(e))
    var tunnels = Optional[Tunnels]()
    if signing:
        coordinator.core = coordinator.core^.with_ssh_ca(True)
        var id = instance_id(random)
        if not id:
            raise StartError.io(String("the system's random bytes could not be read"))
        tunnels = Optional[Tunnels](
            Tunnels(AnyBook(PgBook.over(store)), id.value(), Limits.of_flags(flags.ssh, SSH_PORT), Dialer())
        )

    var server_cert = Optional[ServerCert]()
    var enrolled = ProdEnrolled()
    var ca_key = flags.ca_key_file.copy()
    var server_file = flags.server_cert_file.copy()
    var client_ca = _text(flags.client_ca)
    if ca_key and server_file:
        var dns = server_dns_names(flags.server_names, flags.lan_names)
        var ips = server_ips(_opt(flags.lan_address), _opt(flags.lan_listen))
        var max_pending = Optional[UInt64]()
        max_pending = flags.max_pending_enrollments.copy()
        var ops_port: CoreOps[Store]
        try:
            ops_port = core_ops(store)
        except e:
            raise StartError.enrollment(String(e))
        var enrollment = make_enrollment(
            store,
            ops_port^,
            ca_key.value(),
            flags.ca_init,
            server_file.value(),
            client_ca,
            dns,
            ips,
            max_pending,
            _u(flags.enrollment_request_ttl),
            _u(flags.host_cert_validity_secs),
            io.time.unix_now(),
        )
        enrolled = ProdEnrolled(ProdPort(enrollment^))
        server_cert = Optional[ServerCert](
            ServerCert(server_file.value(), ca_key.value(), clients_path(server_file.value()), client_ca, dns^, ips^)
        )

    # The Api.
    var serving = Serving()
    var config = ApiConfig(String(VERSION), ui^, True, _u(flags.initial_password_secs))
    var initial = Optional[InitialAdmin]()
    var admin_file = _opt(flags.initial_admin_file)
    if admin_file:
        initial = Optional[InitialAdmin](InitialAdmin(admin_file.value(), _u(flags.initial_password_secs)))
    var api = ProdApi(
        coordinator^,
        enrolled^,
        verifier^,
        config^,
        tokens^,
        operator_keys^,
        accounts^,
        passwords^,
        HashSlots(_n(flags.login_max_hashes)),
        Sessions(_n(flags.session_max_count), _u(flags.session_idle_secs), _u(flags.session_max_secs)),
        LoginLimiter(_n(flags.login_max_failures), _u(flags.login_lockout_secs), _n(flags.login_max_tracked)),
        serving.copy(),
        random^,
        initial^,
    )
    api.prerequisites = prerequisites^
    api.ssh = signing^
    api.tunnels = tunnels^
    api.console = console^
    # The initial admin is looked at once before the first call is served: the user a fresh file asks for exists by then.
    try:
        _ = adopt_initial_admin(api)
    except e:
        raise StartError.initial_admin(String(e))

    # The TLS sources: with enrollment the heartbeat listener serves the server certificate file (certificate and key in one file) and trusts `--client-ca` and the CA.
    var control_files = TlsFiles(_text(flags.tls_cert), _text(flags.tls_key), Optional[String]())
    var heartbeat_files = TlsFiles(_text(flags.tls_cert), _text(flags.tls_key), Optional[String](client_ca.copy()))
    if server_cert:
        heartbeat_files = TlsFiles(
            server_cert.value().path.copy(), server_cert.value().path.copy(), Optional[String](server_cert.value().clients.copy())
        )
    var heartbeat_tls: TlsSource
    var control_tls: TlsSource
    try:
        heartbeat_tls = TlsSource.files(
            "heartbeat", heartbeat_files.cert, heartbeat_files.key, heartbeat_files.client_ca.copy(), True
        )
        control_tls = TlsSource.files("control", control_files.cert, control_files.key, Optional[String](), True)
    except e:
        raise StartError.tls(String(e))
    var proxy_sources = List[ProxySource]()
    for i in range(len(flags.heartbeat_proxy_protocol_from)):
        try:
            proxy_sources.append(ProxySource.parse(flags.heartbeat_proxy_protocol_from[i]))
        except e:
            raise StartError.other(String(e))
    var proxies = Proxies(proxy_sources^)
    var jobs: PgJobs[WallClock]
    try:
        var every = List[JobEvery]()
        for i in range(len(flags.job_every)):
            every.append(job_every(flags.job_every[i]))
        jobs = PgJobs[WallClock].start(store, job_periods(every))
    except e:
        raise StartError.database(String(e))
    return Parts(
        ProdShared(api^),
        heartbeat_tls^,
        control_tls^,
        heartbeat_files^,
        control_files^,
        proxies^,
        store^,
        jobs^,
        server_cert^,
        serving^,
        flags.copy(),
    )
