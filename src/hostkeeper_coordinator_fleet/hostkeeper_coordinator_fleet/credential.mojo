# =============================================================================
# credential.mojo -- what an operator of a tunnel or a console is acting under, and the port that says whether it still holds.
# =============================================================================
#
# The port of `Credential` and `Credential::of_bearer` of crates/hostkeeper-coordinator/src/ssh_tunnel.rs, and the port of the
# `credential_holds` of that module: the check the tunnels and the consoles make again and again whether the credential an operator
# began under is still good. The Rust function reads the tokens file, the stored API tokens, the accounts and the sessions of the
# coordinator; those are the api package's, which sits above this one, so this package says what it asks as a trait
# (`CredentialCheck`) and the api package implements it over its tokens, accounts and sessions.
#
# Differences from the Rust: the enum is a struct with a kind (the repository's way for an enum with data); the session key is the
# session's digest text (the api package's `sessions.mojo`), which this package holds as a `String`.
# =============================================================================

from hostkeeper_coordinator_fleet.caller import Operator


struct Credential(Copyable, Equatable, Movable, Writable):
    """What the operator of a tunnel is acting under, which the poll holds the tunnel to: the tunnel ends `token_revoked` when
    this is gone."""

    comptime TOKEN: UInt8 = 0
    """A token of the tokens file (`hk ssh`): the operator must still have one."""
    comptime API_TOKEN: UInt8 = 1
    """An API token, by name (`hk ssh`): it must still be stored, and its owner, the operator, still an enabled user."""
    comptime SESSION: UInt8 = 2
    """A signed-in session (the UI's terminal): the session must still be live. The operator may hold no token at all."""

    var kind: UInt8
    var name: String
    """The API token's name (`API_TOKEN`); empty for the others."""
    var key: String
    """The session's key, its digest (`SESSION`); empty for the others."""

    def __init__(out self, kind: UInt8, name: String, key: String):
        self.kind = kind
        self.name = name.copy()
        self.key = key.copy()

    @staticmethod
    def token() -> Self:
        """A token of the tokens file."""
        return Self(Self.TOKEN, String(), String())

    @staticmethod
    def api_token(name: String) -> Self:
        """The API token named `name`."""
        return Self(Self.API_TOKEN, name, String())

    @staticmethod
    def session(key: String) -> Self:
        """The session whose key is `key`."""
        return Self(Self.SESSION, String(), key)

    @staticmethod
    def of_bearer(operator: Operator) -> Self:
        """What a bearer of `operator` calls under: its API token, or a token of the tokens file."""
        var named = operator.api_token()
        if named:
            return Self.api_token(named.value())
        return Self.token()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.name == other.name and self.key == other.key

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.API_TOKEN:
            writer.write("api token ", self.name)
        elif self.kind == Self.SESSION:
            writer.write("session")
        else:
            writer.write("token")


trait CredentialCheck:
    """Whether the credential an operator began under is still good (`credential_holds`): for a token of the tokens file, that the
    file still names the operator; for an API token, that it is still stored and its owner, the operator, is still an enabled
    user; for a session, that the session is still live. The api package implements it over its tokens, accounts and sessions."""

    def credential_holds(self, operator: String, credential: Credential) -> Bool:
        """Whether `credential` of the operator named `operator` still holds."""
        ...
