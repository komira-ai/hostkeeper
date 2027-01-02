# =============================================================================
# ssh_sign.mojo -- `Ssh.SignUserCert` and `Ssh.Revoke`: what the coordinator holds to sign with, and the two calls.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_sign.rs (docs/design/ssh-through-coordinator.md, sections 5 and 6). The Rust
# `impl Coordinator` block is two functions over the parts they touch (the design page's step H9 pattern): they take the signing the
# coordinator holds (none when it is not configured), the caller and the generated request, and answer the generated response or raise
# the refusal.
#
# The order of `ssh_sign_user_cert` is the design's, each step refusing before the next: the caller is an operator (`unauthorized`,
# `forbidden`; no line); the coordinator holds a signing (`not_configured`); the host id parses (`invalid_request`; no line); the
# operators file, read again at this call, lists the operator (else `not_permitted`, a line); the host is enrolled (`unknown_host`, a
# line; a store that cannot be read is `store_failed`, no line); the file permits the host (`not_permitted`, a line); a key of the
# host's class is held (`not_configured`); a login user is named for the host (`not_configured`, before the ledger: no serial is spent
# on it); the reason is printable ASCII of at most 200 bytes (`bad_reason`, a line); the public key is one the CA signs (`bad_key`, a
# line); the ledger writes the certificate and its line (`audit_unavailable`); the key signs (`store_failed`). A refusal's line is
# `ssh_denied` with the refusal's token, and a line that cannot be written is logged and changes nothing.
#
# Differences from the Rust code:
# - `Signing` holds its ledger and its random source as type parameters (no trait object); `random` is the source of the certificate's
#   nonce.
# - The refusal is raised as `SshRefused` over the number of the generated `SshRefusal`, which the api package's `refusals.mojo` maps
#   to gRPC and HTTP.
# - The host is read through the `EnrolledHosts` port of the groups package, as the Rust `Coordinator::enrolled_host` reads it.
# =============================================================================

from log import ArgStr, Field, error, warn

from hostkeeper_coordinator_fleet.caller import Caller, Denied, Operator, TokenName
from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_groups.seams import EnrolledHost, EnrolledHosts
from hostkeeper_proto.ssh import RevokeRequest, RevokeResponse, SignUserCertRequest, SignUserCertResponse, SshRefusal
from hostkeeper_enrollment.names import HostId

from hostkeeper_coordinator_ssh.ssh_cert import CaKey, KeyError, Parsed, Spec, parse_user_key
from hostkeeper_coordinator_ssh.ssh_ledger import Issue, Issued, Ledger, LedgerError, Revocation
from hostkeeper_coordinator_ssh.ssh_operators import Class, Operators, OperatorsError, Target

comptime BACKDATE_SECS: UInt64 = 60
"""How long before a certificate is made it is already valid: the clocks of the host and the coordinator need not agree to the second."""

comptime MAX_REASON: Int = 200
"""The most bytes of a reason."""


struct PasswordAuth(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether sshd keeps password login on a host that trusts the CA (`keep`, the default) or is told to turn it off (`off`)."""

    var _kind: Int

    comptime KEEP = PasswordAuth(0)
    comptime OFF = PasswordAuth(1)

    def __init__(out self, kind: Int):
        self._kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def as_str(self) -> String:
        """The word `SshAccess.password_auth` carries."""
        if self == PasswordAuth.OFF:
            return String("off")
        return String("keep")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct SshRefused(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A call of the SSH service refused: the number of the generated `SshRefusal` (`SshRefusal.SSH_REFUSAL_*`)."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def __eq__(self, other: Self) -> Bool:
        return self.number == other.number

    def __ne__(self, other: Self) -> Bool:
        return self.number != other.number

    def write_to(self, mut writer: Some[Writer]):
        writer.write(refusal_token(self.number))


def refusal_token(number: Int) -> String:
    """The refusal's name in lower case without its `SSH_REFUSAL_` prefix: the word an `ssh_denied` line and a client carry."""
    if number == SshRefusal.SSH_REFUSAL_UNAUTHORIZED:
        return String("unauthorized")
    if number == SshRefusal.SSH_REFUSAL_FORBIDDEN:
        return String("forbidden")
    if number == SshRefusal.SSH_REFUSAL_NOT_PERMITTED:
        return String("not_permitted")
    if number == SshRefusal.SSH_REFUSAL_INVALID_REQUEST:
        return String("invalid_request")
    if number == SshRefusal.SSH_REFUSAL_BAD_REASON:
        return String("bad_reason")
    if number == SshRefusal.SSH_REFUSAL_BAD_KEY:
        return String("bad_key")
    if number == SshRefusal.SSH_REFUSAL_UNKNOWN_HOST:
        return String("unknown_host")
    if number == SshRefusal.SSH_REFUSAL_NOT_CONFIGURED:
        return String("not_configured")
    if number == SshRefusal.SSH_REFUSAL_HOST_NOT_LIVE:
        return String("host_not_live")
    if number == SshRefusal.SSH_REFUSAL_NO_ADDRESS:
        return String("no_address")
    if number == SshRefusal.SSH_REFUSAL_BAD_SERIAL:
        return String("bad_serial")
    if number == SshRefusal.SSH_REFUSAL_UNKNOWN_CERT:
        return String("unknown_cert")
    if number == SshRefusal.SSH_REFUSAL_TOO_MANY_TUNNELS:
        return String("too_many_tunnels")
    if number == SshRefusal.SSH_REFUSAL_DRAINING:
        return String("draining")
    if number == SshRefusal.SSH_REFUSAL_DIAL_FAILED:
        return String("dial_failed")
    if number == SshRefusal.SSH_REFUSAL_STORE_FAILED:
        return String("store_failed")
    if number == SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE:
        return String("audit_unavailable")
    if number == SshRefusal.SSH_REFUSAL_NOT_REPORTED:
        return String("not_reported")
    return String("unspecified")


def refused_by(denied: Denied) -> SshRefused:
    """The refusal a caller that is no operator gets."""
    if denied.kind == Denied.FORBIDDEN:
        return SshRefused(SshRefusal.SSH_REFUSAL_FORBIDDEN)
    return SshRefused(SshRefusal.SSH_REFUSAL_UNAUTHORIZED)


def reason_ok(reason: String) -> Bool:
    """Whether `reason` is at most `MAX_REASON` bytes of printable ASCII."""
    var bytes = reason.as_bytes()
    if len(bytes) > MAX_REASON:
        return False
    for i in range(len(bytes)):
        if bytes[i] < 0x20 or bytes[i] >= 0x7F:
            return False
    return True


def principal(id: String) -> String:
    """The one principal of a certificate for the host `id`."""
    return String("hk-host-") + id


struct Signing[L: Ledger, R: RandomSource](Movable):
    """What the coordinator holds to sign certificates with: the CA keys, the files and flags' values, the ledger and the random source
    of the nonce. It is the coordinator's `ssh` state; a coordinator that signs not has none."""

    var fleet: List[CaKey]
    """The fleet CA's keys: `current`, and `next` while a rotation is under way."""
    var signing: Int
    """Which of `fleet` signs: 0 for `current`, 1 for `next`."""
    var control_plane: Optional[CaKey]
    var control_plane_public: Optional[String]
    var password_auth: PasswordAuth
    var control_plane_hosts: List[String]
    """The ids of the hosts of the control-plane class, as `HostId` spells them."""
    var operators: String
    """The path of the operators file."""
    var ttl_secs: UInt64
    var login_linux: String
    var login_macos: String
    var ledger: Self.L
    var random: Self.R

    def __init__(
        out self,
        var fleet: List[CaKey],
        signing: Int,
        var control_plane: Optional[CaKey],
        var control_plane_public: Optional[String],
        password_auth: PasswordAuth,
        var control_plane_hosts: List[String],
        var operators: String,
        ttl_secs: UInt64,
        var login_linux: String,
        var login_macos: String,
        var ledger: Self.L,
        var random: Self.R,
    ):
        self.fleet = fleet^
        self.signing = signing
        self.control_plane = control_plane^
        self.control_plane_public = control_plane_public^
        self.password_auth = password_auth
        self.control_plane_hosts = control_plane_hosts^
        self.operators = operators^
        self.ttl_secs = ttl_secs
        self.login_linux = login_linux^
        self.login_macos = login_macos^
        self.ledger = ledger^
        self.random = random^

    def write_text(self) -> String:
        """What the signing prints as: the fingerprints of the fleet's keys and which signs, and no secret."""
        var text = String("Signing { fleet: [")
        for i in range(len(self.fleet)):
            if i > 0:
                text += ", "
            text += self.fleet[i].write_text()
        text += String("], signing: ") + String(self.signing) + " }"
        return text^

    def class_of(self, id: String) -> Class:
        """The class of the host `id`: control-plane when it is named by `--ssh-control-plane-host`."""
        for i in range(len(self.control_plane_hosts)):
            if self.control_plane_hosts[i] == id:
                return Class.CONTROL_PLANE
        return Class.FLEET

    def has_key_for(self, class_: Class) -> Bool:
        """Whether a key of `class_` is held."""
        if class_ == Class.FLEET:
            return self.signing >= 0 and self.signing < len(self.fleet)
        return Bool(self.control_plane)

    def login_for(self, host: EnrolledHost) -> String:
        """The account to log in as on `host`: the Mac's while the host reports a Mac serial, else the Linux one."""
        if host.claims.mac_serial.byte_length() == 0:
            return self.login_linux.copy()
        return self.login_macos.copy()

    def read_operators(self) raises OperatorsError -> Operators:
        """The operators file as it is now."""
        return Operators.read(self.operators)

    def operators_now(self) -> Operators:
        """The operators file as it is now; one that cannot be read lists no one (and is logged)."""
        try:
            return Operators.read(self.operators)
        except why:
            error["the operators file cannot be read: no one is permitted", "hostkeeper_coordinator_ssh"](
                Field("why", ArgStr(String(why)))
            )
            return Operators()

    def refused(self, by: String, host_id: String, why: Int):
        """Writes the `ssh_denied` line of a refusal; a line that cannot be written is logged and changes nothing."""
        deny(self.ledger, by, host_id, why)


def deny[L: Ledger](ledger: L, by: String, host_id: String, why: Int):
    """Writes the `ssh_denied` line of the refusal `why` of `by`, for the host `host_id`; logs a line that cannot be written."""
    try:
        ledger.denied(by, host_id, refusal_token(why))
    except e:
        warn["the line of a refused SSH call could not be written", "hostkeeper_coordinator_ssh"](
            Field("error", ArgStr(String(e)))
        )


def ssh_sign_user_cert[
    L: Ledger, R: RandomSource, E: EnrolledHosts
](
    mut ssh: Optional[Signing[L, R]], caller: Caller, request: SignUserCertRequest, hosts: E
) raises SshRefused -> SignUserCertResponse:
    """Signs an OpenSSH user certificate for the caller's public key, good for one host and for the signing's ttl.

    Raises `SshRefused`: see the header for the order."""
    var acting: Operator
    try:
        acting = caller.operator()
    except denied:
        raise refused_by(denied)
    var operator = acting.name()
    if not ssh:
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    var host_id: String
    try:
        host_id = HostId.parse(request.host_id).as_str()
    except:
        raise SshRefused(SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    var operators = ssh.value().operators_now()
    if not operators.lists(operator):
        ssh.value().refused(operator, host_id, SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
    var found: Optional[EnrolledHost]
    try:
        found = hosts.enrolled_host(host_id)
    except why:
        error["the enrolled host could not be read", "hostkeeper_coordinator_ssh"](Field("why", ArgStr(String(why))))
        raise SshRefused(SshRefusal.SSH_REFUSAL_STORE_FAILED)
    if not found:
        ssh.value().refused(operator, host_id, SshRefusal.SSH_REFUSAL_UNKNOWN_HOST)
        raise SshRefused(SshRefusal.SSH_REFUSAL_UNKNOWN_HOST)
    var host = found.take()
    var class_ = ssh.value().class_of(host_id)
    if not operators.permits(operator, Target(host_id.copy(), host.host_group.copy(), class_)):
        ssh.value().refused(operator, host_id, SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
    if not ssh.value().has_key_for(class_):
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    # A certificate is useless to `hk ssh` without the account to log in as: a Mac's daemon picks its own administrator when
    # `--ssh-login-user-macos` is empty, and that pick never reaches the coordinator. Refused before the ledger, so no serial is
    # spent on it.
    var login_user = ssh.value().login_for(host)
    if login_user.byte_length() == 0:
        warn["no certificate is signed for a Mac while --ssh-login-user-macos is empty", "hostkeeper_coordinator_ssh"](
            Field("host_id", ArgStr(host_id))
        )
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    if not reason_ok(request.reason):
        ssh.value().refused(operator, host_id, SshRefusal.SSH_REFUSAL_BAD_REASON)
        raise SshRefused(SshRefusal.SSH_REFUSAL_BAD_REASON)
    var parsed: Parsed
    try:
        parsed = parse_user_key(request.public_key)
    except:
        ssh.value().refused(operator, host_id, SshRefusal.SSH_REFUSAL_BAD_KEY)
        raise SshRefused(SshRefusal.SSH_REFUSAL_BAD_KEY)
    var issued: Issued
    try:
        issued = ssh.value().ledger.issue(
            Issue(
                operator.copy(),
                acting.api_token(),
                host_id.copy(),
                parsed.fingerprint.copy(),
                ssh.value().ttl_secs,
                request.reason.copy(),
            )
        )
    except why:
        error["a certificate was not signed: the ledger did not write", "hostkeeper_coordinator_ssh"](
            Field("why", ArgStr(String(why)))
        )
        raise SshRefused(SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE)
    var ttl = ssh.value().ttl_secs
    var expires = _saturating_add(issued.issued_unix, ttl)
    var key_id = operator + "/" + String(issued.serial)
    # The last valid second is `expires`; the certificate's end is exclusive.
    var spec = Spec(
        parsed.key.copy(),
        issued.serial,
        key_id.copy(),
        principal(host_id),
        _saturating_sub(issued.issued_unix, BACKDATE_SECS),
        _saturating_add(expires, 1),
    )
    var nonce = List[UInt8](length=32, fill=0)
    var drawn = ssh.value().random.fill(nonce)
    var certificate: String
    try:
        if not drawn:
            raise KeyError.CRYPTO
        if class_ == Class.FLEET:
            certificate = ssh.value().fleet[ssh.value().signing].sign_user_with(spec, nonce)
        else:
            certificate = ssh.value().control_plane.value().sign_user_with(spec, nonce)
    except why:
        error["a certificate could not be made", "hostkeeper_coordinator_ssh"](Field("why", ArgStr(String(why))))
        raise SshRefused(SshRefusal.SSH_REFUSAL_STORE_FAILED)
    return SignUserCertResponse(certificate^, login_user^, expires, key_id^)


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    if a > UInt64.max - b:
        return UInt64.max
    return a + b


def _saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    if a < b:
        return 0
    return a - b


def ssh_revoke[
    L: Ledger, R: RandomSource
](mut ssh: Optional[Signing[L, R]], caller: Caller, request: RevokeRequest) raises SshRefused -> RevokeResponse:
    """Revokes the certificates of an operator, or one certificate by serial, by an operator the file lists.

    Raises `SshRefused`: `unauthorized` or `forbidden` for a caller that is no operator, `not_configured` without a signing,
    `not_permitted` (a line) for an operator the file does not list, `invalid_request` for a request that names both or neither, or a
    name that is no token name, `unknown_cert` for a target no certificate was made for and `audit_unavailable` when the ledger did not
    write."""
    var by: String
    try:
        by = caller.operator().name()
    except denied:
        raise refused_by(denied)
    if not ssh:
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    if not ssh.value().operators_now().lists(by):
        ssh.value().refused(by, String(), SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
    var target: Revocation
    if request.operator.byte_length() == 0 and request.serial != 0:
        target = Revocation.of_serial(request.serial)
    elif request.serial == 0 and _is_token_name(request.operator):
        target = Revocation.of_operator(request.operator)
    else:
        raise SshRefused(SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    try:
        return RevokeResponse(ssh.value().ledger.revoke(by, target))
    except why:
        if why.kind == LedgerError.UNKNOWN_CERT:
            raise SshRefused(SshRefusal.SSH_REFUSAL_UNKNOWN_CERT)
        error["a revocation was not written: nothing changed", "hostkeeper_coordinator_ssh"](
            Field("why", ArgStr(String(why)))
        )
        raise SshRefused(SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE)


def _is_token_name(text: String) -> Bool:
    try:
        _ = TokenName.parse(text)
        return True
    except:
        return False
