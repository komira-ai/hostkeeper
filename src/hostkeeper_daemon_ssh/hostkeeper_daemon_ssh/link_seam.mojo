# =============================================================================
# link_seam.mojo -- the daemon's stand-ins for the ssh and operator-keys values and sinks of the Links row (step H18).
# =============================================================================
#
# The port of crates/hostkeeper-link/src/host_ssh.rs (`PASSWORD_KEEP`, `PASSWORD_OFF`, `PushedSsh`, `SshReport`) and of
# crates/hostkeeper-link/src/operator_keys.rs (`MAX_KEYS_REASON`, `PushedKeys`, `KeysRefusal`, `KeysReport`), with the two sinks
# of the link that the daemon implements (`SshSink`, `OperatorKeysSink`). They stand in until H18 (komira-ai/hostkeeper#709)
# lands the link's own; the constructors take their fields positionally, as the H18 types will, so that replacing these with H18's is mechanical.
#
# Deviations from the Rust:
#   * The sinks are traits whose `report` and `apply` are the Rust's methods, with `apply` taking `mut self`; the Rust traits are
#     `Send + Sync` and take `&self` over interior mutability, which a handle-less Mojo value does not need.
#   * the `report` of `SshSink` is `Optional[SshReport]` for the Rust `Option<SshReport>`.
#   * The Rust `Default` of each value is not ported: nothing constructs one by default.
#   * `with_login_user` is new: a copy of a `PushedSsh` with another login user (the Rust tests write `PushedSsh { login_user, ..x }`).
# =============================================================================

comptime PASSWORD_KEEP = "keep"
"""How sshd treats passwords as the coordinator wants it: unchanged."""
comptime PASSWORD_OFF = "off"
"""Passwords off: only where every account with a password has a key path as well."""
comptime MAX_KEYS_REASON: Int = 256
"""The longest reason of a refusal, and the longest failure, in bytes, that the coordinator reads."""


struct PushedSsh(Copyable, Equatable, Movable):
    """The host's SSH access, whole, as the coordinator sent it."""

    var generation: UInt64
    """Raised by the coordinator at each change of the rest; the daemon applies a record only when it differs from the one it last
    applied."""
    var enabled: Bool
    """False is the revert: the daemon removes what it wrote."""
    var ca_public_keys: List[String]
    """The CA public keys the host trusts, in `authorized_keys` syntax, one to two, of the host's class only."""
    var login_user: String
    """The account that takes certificates; empty: none."""
    var principal: String
    """The one principal a certificate for this host carries."""
    var revoked_serials: List[UInt64]
    """The certificate serials the coordinator has revoked."""
    var password_auth: String
    """`PASSWORD_KEEP` or `PASSWORD_OFF`; any other text is read as keep."""

    def __init__(
        out self,
        generation: UInt64,
        enabled: Bool,
        var ca_public_keys: List[String],
        login_user: String,
        principal: String,
        var revoked_serials: List[UInt64],
        password_auth: String,
    ):
        self.generation = generation
        self.enabled = enabled
        self.ca_public_keys = ca_public_keys^
        self.login_user = login_user.copy()
        self.principal = principal.copy()
        self.revoked_serials = revoked_serials^
        self.password_auth = password_auth.copy()

    def with_login_user(self, user: String) -> Self:
        """A copy of this record with the login user `user`."""
        return Self(
            self.generation,
            self.enabled,
            self.ca_public_keys.copy(),
            user,
            self.principal,
            self.revoked_serials.copy(),
            self.password_auth,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.generation == other.generation
            and self.enabled == other.enabled
            and self.ca_public_keys == other.ca_public_keys
            and self.login_user == other.login_user
            and self.principal == other.principal
            and self.revoked_serials == other.revoked_serials
            and self.password_auth == other.password_auth
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct SshReport(Copyable, Equatable, Movable, Writable):
    """What the daemon reports of its SSH setup: sent in every heartbeat of a daemon that has an `SshSink`."""

    var applied_generation: UInt64
    """The generation of the last record the daemon took up, whether or not it came to `applied`; 0 before any."""
    var state: String
    """One of the closed set of states of the design's section 9."""
    var host_key_fingerprints: List[String]
    """The `SHA256:` fingerprints of sshd's host keys."""
    var detail: String
    """The failing keyword or account class of the state; no secret, no account name."""

    def __init__(
        out self, applied_generation: UInt64, state: String, var host_key_fingerprints: List[String], detail: String
    ):
        self.applied_generation = applied_generation
        self.state = state.copy()
        self.host_key_fingerprints = host_key_fingerprints^
        self.detail = detail.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.applied_generation == other.applied_generation
            and self.state == other.state
            and self.host_key_fingerprints == other.host_key_fingerprints
            and self.detail == other.detail
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("SshReport { applied_generation: ", self.applied_generation, ", state: ", self.state)
        writer.write(", host_key_fingerprints: [")
        for i in range(len(self.host_key_fingerprints)):
            if i > 0:
                writer.write(", ")
            writer.write(self.host_key_fingerprints[i])
        writer.write("], detail: ", self.detail, " }")


struct PushedKeys(Copyable, Equatable, Movable):
    """The operator keys of the host's group, whole, as the coordinator sent them."""

    var digest: String
    """The SHA-256 of the keys (`hostkeeper_wire.operator_keys.digest`), 64 lower-case hex digits, as the coordinator says it."""
    var keys: List[String]
    """The keys, in order; none: take the managed block away."""

    def __init__(out self, digest: String, var keys: List[String]):
        self.digest = digest.copy()
        self.keys = keys^

    def __eq__(self, other: Self) -> Bool:
        return self.digest == other.digest and self.keys == other.keys

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct KeysRefusal(Copyable, Equatable, Movable, Writable):
    """A set of keys the daemon refused, and why."""

    var digest: String
    """The refused set's digest."""
    var reason: String
    """Why, at most `MAX_KEYS_REASON` bytes."""

    def __init__(out self, digest: String, reason: String):
        self.digest = digest.copy()
        self.reason = reason.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.digest == other.digest and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("KeysRefusal { digest: ", self.digest, ", reason: ", self.reason, " }")


struct KeysReport(Copyable, Equatable, Movable, Writable):
    """What the managed block holds, the last set refused, and why the last try failed."""

    var digest: String
    """The digest of the set in force as the file holds it now; empty while none the coordinator sent is."""
    var refused: Optional[KeysRefusal]
    """The last set refused, while it is the last one sent."""
    var failed: String
    """Why the last try to put a set in force failed, at most `MAX_KEYS_REASON` bytes; empty when it did not."""

    def __init__(out self, digest: String, var refused: Optional[KeysRefusal], failed: String):
        self.digest = digest.copy()
        self.refused = refused^
        self.failed = failed.copy()

    def __eq__(self, other: Self) -> Bool:
        if self.digest != other.digest or self.failed != other.failed:
            return False
        if Bool(self.refused) != Bool(other.refused):
            return False
        if self.refused:
            return self.refused.value() == other.refused.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("KeysReport { digest: ", self.digest, ", refused: ")
        if self.refused:
            writer.write("Some(", self.refused.value(), ")")
        else:
            writer.write("None")
        writer.write(", failed: ", self.failed, " }")


trait SshSink(Deinitable, Movable):
    """What takes the SSH access a coordinator pushed (`SshSink` of the link)."""

    def report(self) -> Optional[SshReport]:
        """What the host reports of its SSH setup; nothing before a record was taken up."""
        ...

    def apply(mut self, access: PushedSsh):
        """Takes the record up: applies it, or says in the report why it did not."""
        ...


trait OperatorKeysSink(Deinitable, Movable):
    """What takes the operator keys a coordinator pushed (`OperatorKeysSink` of the link)."""

    def report(self) -> KeysReport:
        """What the managed block holds, the last set refused, and why the last try failed."""
        ...

    def apply(mut self, pushed: PushedKeys):
        """Puts the set in force, or refuses it, and remembers which."""
        ...
