# =============================================================================
# credentials.mojo -- whether the credential an operator began under still holds: the port of the tunnels and the consoles, over the
# tokens, the accounts and the sessions of the `Api`.
# =============================================================================
#
# The port of `credential_holds` of crates/hostkeeper-coordinator/src/ssh_tunnel.rs: for a token of the tokens file, that the file still
# names the operator; for an API token, that it is still stored and still acts as the operator (its owner is still an enabled user); for a
# session, that the session lives, asked without using it (`Sessions.is_live`).
#
# The tunnels' poll (hostkeeper_coordinator_ssh) and the console's sweep (hostkeeper_coordinator_console) ask through the port
# `CredentialCheck` of hostkeeper_coordinator_fleet, which this package implements: `ApiCredentials` is a view of the three tables at one
# moment (the accounts as they are, the keys of the sessions that live, a copy of the tokens that shares the file's current state), made
# by `credentials_of(api)` for one pass of the poll or of the sweep. The sweep also uses a session a stream moved bytes under
# (`touch_session`); the view keeps those keys and `apply_touches` pushes them out on the real table after the pass.
#
# `ApiTouch` is the port `TerminalSessions` of the terminal: it holds the session table for the length of a step of the terminal (the
# table is moved in and back, so the terminal's `touch` is the table's `touch` at the wall clock of its step).
#
# Differences from the Rust: the three tables are not read under their own locks but in one call of the `Api`, which the listener
# serializes; a view does not follow changes made after it was taken.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_console.sweep import Credentials
from hostkeeper_coordinator_fleet.credential import Credential, CredentialCheck
from hostkeeper_coordinator_ssh.ssh_terminal import TerminalSessions
from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.account_builders import acting_owner
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.sessions import Sessions
from hostkeeper_coordinator_api.tokens import OperatorTokens


struct ApiCredentials(Copyable, Credentials, Movable):
    """The tokens, the accounts and the sessions as they were when it was made."""

    var tokens: OperatorTokens
    var held: Accounts
    var live: List[String]
    """The keys of the sessions that lived."""
    var _touched: ArcPointer[List[String]]

    def __init__(out self, var tokens: OperatorTokens, var held: Accounts, var live: List[String]):
        self.tokens = tokens^
        self.held = held^
        self.live = live^
        self._touched = ArcPointer[List[String]](List[String]())

    def credential_holds(self, operator: String, credential: Credential) -> Bool:
        if credential.kind == Credential.TOKEN:
            return self.tokens.has_name(operator)
        if credential.kind == Credential.API_TOKEN:
            var owner = acting_owner(self.held, credential.name)
            return Bool(owner) and owner.value().name == operator
        for i in range(len(self.live)):
            if self.live[i] == credential.key:
                return True
        return False

    def touch_session(self, key: String):
        self._touched[].append(key.copy())

    def touched(self) -> List[String]:
        """The keys of the sessions a pass used, in order."""
        return self._touched[].copy()


def credentials_of[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C]) -> ApiCredentials:
    """The view of the tokens, the accounts and the sessions now (the wall clock)."""
    return ApiCredentials(api.tokens.copy(), api.accounts.snapshot(), api.sessions.live_keys(api.unix_now()))


def apply_touches[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], credentials: ApiCredentials):
    """Pushes out the idle deadline of each session a pass of the sweep used."""
    var keys = credentials.touched()
    var now = api.unix_now()
    for i in range(len(keys)):
        _ = api.sessions.touch(keys[i], now)


struct ApiTouch(Movable, TerminalSessions):
    """The session table of an `Api` for the length of a step of a terminal, at the wall clock `now`."""

    var sessions: Sessions
    var now: UInt64

    def __init__(out self, var sessions: Sessions, now: UInt64):
        self.sessions = sessions^
        self.now = now

    def touch(mut self, session: String) -> Bool:
        return self.sessions.touch(session, self.now)
