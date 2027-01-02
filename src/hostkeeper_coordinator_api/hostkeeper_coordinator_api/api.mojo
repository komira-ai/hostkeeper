# =============================================================================
# api.mojo -- the coordinator as the routes see it: the state every route reads and changes.
# =============================================================================
#
# The Rust `Coordinator` of crates/hostkeeper-coordinator/src/coordinator.rs holds the stores, the fleet, the enrollment, the
# accounts, the tokens, the CI verifier and the login state in one `Arc`. In Mojo the first part is `Coordinator[B]` of
# hostkeeper_coordinator_groups (the fleet's `Core`, the layout, the outbound reads), and `Api` adds what the routes of this
# package stand on: the enrollment, the CI verifier, the operator's tokens and keys, the accounts, the sessions and the
# limiter of logins. Every route function takes `mut api: Api[...]`: one call at a time (the listener serializes the calls
# through one lock; the lanes of step H14 size what waits for it).
#
# Generic over the backend `B`, the enrollment `E` and the CI verifier's key source `K`, spent-jti memory `S` and clock `C`: Mojo
# has no trait object. A program fixes them once (`Api[PgBackend, EnrollmentPort[...], TlsKeys, PgSpent, WallClock]`); a test
# fixes them to the fakes (`TestApi` in testing.mojo).
#
# Differences from the Rust:
#   * The routes share one `Api` by `mut`; the Rust shares an `Arc<Coordinator>` and each store locks itself. The listener's lock
#     is the only one of this package.
#   * Two clocks: `now()` is the coordinator's seconds since it started (`Core.now()`, monotonic: the fleet's), `unix_now()` is the unix
#     second of the stores' wall clock, which the sessions, the limiter, the accounts' stamps and a temporary password's validity read, as
#     the Rust's `Login` and `Sessions` read their `UnixClock`; the CI verifier reads its own clock `C`, as the Rust's `Verifier` does.
# =============================================================================

from hostkeeper_console.ipmi import Settings
from hostkeeper_console.scripted import Scripted
from hostkeeper_console.session import Sessions as ConsoleSessions
from hostkeeper_coordinator_console.console import Console, default_bounds
from hostkeeper_coordinator_console.files import ConsoleFiles
from hostkeeper_coordinator_console.tool import AnyTool
from hostkeeper_coordinator_ssh.ssh_heartbeat import SshReports
from hostkeeper_coordinator_ssh.ssh_ledger_any import AnyLedger
from hostkeeper_coordinator_ssh.ssh_sign import Signing
from hostkeeper_coordinator_ssh.ssh_tunnel import Tunnels
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis, Verifier

from hostkeeper_coordinator_groups.coordinator import Coordinator

from hostkeeper_coordinator_api.account_store import AccountStore
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.health import Serving
from hostkeeper_coordinator_api.initial_admin import InitialAdmin
from hostkeeper_coordinator_api.login_limiter import LoginLimiter
from hostkeeper_coordinator_api.operator_keys import OperatorKeys
from hostkeeper_coordinator_groups.prerequisites import HostPrerequisites
from hostkeeper_coordinator_api.passwords import HashSlots, Passwords
from hostkeeper_coordinator_api.random import ApiRandom
from hostkeeper_coordinator_api.sessions import Sessions
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.upgrades import Upgrades


struct ApiConfig(Copyable, Movable):
    """What a program says of this coordinator beyond its stores."""

    var version: String
    """The version `GET /v1/version` answers (the Rust `CARGO_PKG_VERSION`)."""
    var ui_dir: Optional[String]
    """The directory of the web app (`--ui-dir`); none: no app is served."""
    var has_ci: Bool
    """Whether CI's OIDC check is configured (`--oidc-config`); false: CI's calls are refused as the Rust refuses them."""
    var temporary_secs: UInt64
    """How long a temporary password (`Users.Create`, `Users.ResetPassword`) is valid: the Rust `LoginSettings.temporary_secs`,
    `MAX_VALID_SECS` (3600) by default. The other `LoginSettings` field, `max_hashes`, is the size of `Api.slots`."""

    def __init__(
        out self,
        version: String = "0.0.0",
        var ui_dir: Optional[String] = Optional[String](),
        has_ci: Bool = True,
        temporary_secs: UInt64 = 3600,
    ):
        self.version = version.copy()
        self.ui_dir = ui_dir^
        self.has_ci = has_ci
        self.temporary_secs = temporary_secs


struct Api[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Movable):
    """The coordinator and everything its routes read and change."""

    var coordinator: Coordinator[Self.B]
    var enrolled: Self.E
    var ci: Verifier[Self.K, Self.S, Self.C]
    var config: ApiConfig
    var tokens: OperatorTokens
    var keys: OperatorKeys
    var prerequisites: HostPrerequisites
    var accounts: AccountStore[Self.B]
    var passwords: Passwords
    var slots: HashSlots
    """The cap on the password hashes at once; the lane that runs them is step H14's."""
    var sessions: Sessions
    var limiter: LoginLimiter
    var serving: Serving
    var random: ApiRandom
    """The source of the session ids, CSRF tokens, API tokens and temporary passwords (the Rust `Login`'s `Random`); a test gives it a
    counting or failing one and keeps a copy to read its draws."""
    var initial_admin: Optional[InitialAdmin]
    """`--initial-admin-file`, when given: what `delete_if_adopted` reads after a password change or reset."""
    var ssh: Optional[Signing[AnyLedger, ApiRandom]]
    """What the coordinator signs SSH certificates with (`--ssh-ca-secret-file`); none: it holds no SSH user CA and answers `not_configured`."""
    var tunnels: Optional[Tunnels]
    """The SSH tunnels the coordinator relays (`--ssh-tunnel-*`); none: it relays none. A program sets both together (ssh_signing, ssh_tunnels)."""
    var ssh_reports: SshReports
    """The last SSH report of each host's daemon, in memory (copies share the table)."""
    var console: Console
    """The console's files, tool, sessions and dial. A coordinator started without console files holds the default: its operators file
    names nobody, so every call of the console is refused `no_console_access` before the tool is reached."""
    var upgrades: Upgrades
    """What the routes of the WebSockets made ready for the connections they upgrade."""

    def __init__(
        out self,
        var coordinator: Coordinator[Self.B],
        var enrolled: Self.E,
        var ci: Verifier[Self.K, Self.S, Self.C],
        var config: ApiConfig,
        var tokens: OperatorTokens,
        var keys: OperatorKeys,
        var accounts: AccountStore[Self.B],
        var passwords: Passwords,
        var slots: HashSlots,
        var sessions: Sessions,
        var limiter: LoginLimiter,
        var serving: Serving,
        var random: ApiRandom,
        var initial_admin: Optional[InitialAdmin] = Optional[InitialAdmin](),
    ):
        self.coordinator = coordinator^
        self.enrolled = enrolled^
        self.ci = ci^
        self.config = config^
        self.tokens = tokens^
        self.keys = keys^
        self.prerequisites = HostPrerequisites()
        self.accounts = accounts^
        self.passwords = passwords^
        self.slots = slots^
        self.sessions = sessions^
        self.limiter = limiter^
        self.serving = serving^
        self.random = random^
        self.initial_admin = initial_admin^
        self.ssh = Optional[Signing[AnyLedger, ApiRandom]]()
        self.tunnels = Optional[Tunnels]()
        self.ssh_reports = SshReports()
        self.console = Console(ConsoleFiles(), AnyTool(Scripted()), Settings.default(), ConsoleSessions(default_bounds()))
        self.upgrades = Upgrades()

    def now(self) -> UInt64:
        """The coordinator's seconds since it started (`Core.now()`, monotonic): what the heartbeat path and the fleet read. Sessions, the
        limiter of logins, `must_change_until`, account stamps and a temporary password's validity do NOT read it: they read `unix_now`."""
        return UInt64(self.coordinator.core.now())

    def unix_now(self) -> UInt64:
        """The unix second the stores' wall clock reads (`Core.ops.unix_now`: the `UnixClock` the Rust `Login`, `Sessions` and the audit
        read). A test moves it both ways (`rig.unix.set(...)`); sessions and the limiter saturate an elapsed time that went back to 0."""
        return self.coordinator.core.ops.unix_now()
