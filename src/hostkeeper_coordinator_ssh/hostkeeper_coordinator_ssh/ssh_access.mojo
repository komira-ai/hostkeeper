# =============================================================================
# ssh_access.mojo -- `Ssh.HostKeys`, `Ssh.PinHostKeys` and `Ssh.Tunnel`, and what a heartbeat tells the book.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_access.rs (docs/design/ssh-through-coordinator.md, sections 7 and 8). The Rust `impl
# Coordinator` block is functions over the parts they touch (the design page's step H9 pattern): they take the signing and the tunnels
# the coordinator holds (none when it is not configured), the caller and the generated request, and answer the generated response or
# raise the refusal.
#
# The three calls check who may reach which host as `Ssh.SignUserCert` does (`ssh_sign.mojo`), in the same order, and each refusal after
# the caller is known is an audit line:
#
# 1. the caller is an operator, and the coordinator holds an SSH user CA and tunnels (else `not_configured`);
# 2. for a tunnel, the instance is not draining and the first frame is `open`;
# 3. the host id is one, the operators file lists the caller, the host is enrolled and the file permits the caller the host;
# 4. a tunnel then takes a place of the instance (`max_tunnels`), the book checks the certificate, the host's address and liveness and
#    the operator's tunnels and records the tunnel with its audit line in one write, and the instance dials the host: when it cannot,
#    the tunnel's row is closed (`error`) and the call refused `dial_failed`.
#
# `Ssh.Tunnel` is a function fed the client's first frame: `ssh_tunnel_open` answers the id of the tunnel, or raises the refusal before
# any frame is answered; the client's further frames are offered to the tunnel (`Tunnels.offer_frame`) and its answers taken from it
# (`Tunnels.take`), the first of which is `opened{login_user}`. The h2 serve that carries them is step H14's.
#
# Differences from the Rust code: no `spawn` (the book's calls and the dial are plain calls, so a caller cannot give up half way); the
# first frame is an argument, `None` for a stream that failed or ended before one; the address a heartbeat came from is text that
# `canonical_address` reads as Rust's `IpAddr` does and writes as `to_canonical().to_string()` does.
# =============================================================================

from log import ArgStr, Field, error, warn
from net.dns import IpAddr, parse_ip_literal

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_groups.seams import EnrolledHost, EnrolledHosts
from hostkeeper_enrollment.names import HostId
from hostkeeper_proto.ssh import HostKeysRequest, HostKeysResponse, PinHostKeysRequest, SshRefusal, TunnelFrame

from hostkeeper_coordinator_ssh.ssh_book import Book, HostKeys, OpenRefused, Opening, PinRefused
from hostkeeper_coordinator_ssh.ssh_ledger import Ledger
from hostkeeper_coordinator_ssh.ssh_operators import Target
from hostkeeper_coordinator_ssh.ssh_sign import Signing, SshRefused, refused_by
from hostkeeper_coordinator_ssh.ssh_tunnel import Dialed, Failed, NoSlot, Tunnels

comptime MAX_PINNED: Int = 8
"""The most fingerprints a pin holds."""


def fingerprint_ok(fingerprint: String) -> Bool:
    """Whether `fingerprint` is `SHA256:` and 43 base64 characters, with no padding: what `ssh-keygen -l` prints."""
    var bytes = fingerprint.as_bytes()
    if len(bytes) != 7 + 43 or not fingerprint.startswith("SHA256:"):
        return False
    for i in range(7, len(bytes)):
        var c = bytes[i]
        var alnum = (
            (c >= UInt8(ord("0")) and c <= UInt8(ord("9")))
            or (c >= UInt8(ord("a")) and c <= UInt8(ord("z")))
            or (c >= UInt8(ord("A")) and c <= UInt8(ord("Z")))
        )
        if not (alnum or c == UInt8(ord("+")) or c == UInt8(ord("/"))):
            return False
    return True


struct _Refused(Copyable, Movable):
    """A call refused: why, and the host whose audit line says so (none when the refusal is not written)."""

    var why: Int
    var audit_for: Optional[String]

    def __init__(out self, why: Int, var audit_for: Optional[String]):
        self.why = why
        self.audit_for = audit_for^

    @staticmethod
    def plain(why: Int) -> _Refused:
        return _Refused(why, Optional[String]())

    @staticmethod
    def audited(why: Int, host_id: String) -> _Refused:
        return _Refused(why, Optional[String](host_id.copy()))


struct _Reached(Movable):
    var host_id: String
    var host: EnrolledHost

    def __init__(out self, var host_id: String, var host: EnrolledHost):
        self.host_id = host_id^
        self.host = host^


def _written[L: Ledger, R: RandomSource](ssh: Optional[Signing[L, R]], by: String, refused: _Refused) -> SshRefused:
    """The refusal, after its audit line is written when it has one."""
    if refused.audit_for:
        ssh.value().refused(by, refused.audit_for.value(), refused.why)
    return SshRefused(refused.why)


def _reach[
    L: Ledger, R: RandomSource, E: EnrolledHosts
](ssh: Optional[Signing[L, R]], hosts: E, operator: String, host_id: String) raises _Refused -> _Reached:
    """The host an operator asks for, when it may have it: the first defect refuses, in the order of the header."""
    var parsed: String
    try:
        parsed = HostId.parse(host_id).as_str()
    except:
        raise _Refused.plain(SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    var operators = ssh.value().operators_now()
    if not operators.lists(operator):
        raise _Refused.audited(SshRefusal.SSH_REFUSAL_NOT_PERMITTED, parsed)
    var found: Optional[EnrolledHost]
    try:
        found = hosts.enrolled_host(parsed)
    except why:
        error["the enrolled host could not be read", "hostkeeper_coordinator_ssh"](Field("why", ArgStr(String(why))))
        raise _Refused.plain(SshRefusal.SSH_REFUSAL_STORE_FAILED)
    if not found:
        raise _Refused.audited(SshRefusal.SSH_REFUSAL_UNKNOWN_HOST, parsed)
    var host = found.take()
    var target = Target(parsed.copy(), host.host_group.copy(), ssh.value().class_of(parsed))
    if not operators.permits(operator, target):
        raise _Refused.audited(SshRefusal.SSH_REFUSAL_NOT_PERMITTED, parsed)
    return _Reached(parsed^, host^)


def _keys_of(tunnels: Optional[Tunnels], host_id: String) raises SshRefused -> HostKeysResponse:
    try:
        var keys = tunnels.value().book.host_keys(host_id)
        var pinned = List[String]()
        if keys.pinned:
            pinned = keys.pinned.value().copy()
        return HostKeysResponse(pinned^, keys.state())
    except why:
        error["the host keys could not be read", "hostkeeper_coordinator_ssh"](Field("why", ArgStr(String(why))))
        raise SshRefused(SshRefusal.SSH_REFUSAL_STORE_FAILED)


def ssh_host_keys[
    L: Ledger, R: RandomSource, E: EnrolledHosts
](
    ssh: Optional[Signing[L, R]], tunnels: Optional[Tunnels], caller: Caller, request: HostKeysRequest, hosts: E
) raises SshRefused -> HostKeysResponse:
    """The host keys an operator pinned for a host, and their state against what the host reports (`no_pin`, `pinned`, `changed`).

    Raises `SshRefused`: see the header for the order."""
    var operator: String
    try:
        operator = caller.operator().name()
    except denied:
        raise refused_by(denied)
    if not ssh or not tunnels:
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    var reached: _Reached
    try:
        reached = _reach(ssh, hosts, operator, request.host_id)
    except refused:
        raise _written(ssh, operator, refused)
    return _keys_of(tunnels, reached.host_id)


def ssh_pin_host_keys[
    L: Ledger, R: RandomSource, E: EnrolledHosts
](
    ssh: Optional[Signing[L, R]],
    tunnels: Optional[Tunnels],
    caller: Caller,
    request: PinHostKeysRequest,
    hosts: E,
) raises SshRefused -> HostKeysResponse:
    """Pins the host keys the host reports, an operator having looked at them; the state as `ssh_host_keys` gives it.

    Raises `SshRefused`: `invalid_request` for more than 8 fingerprints or one that is not `SHA256:` and 43 base64 characters (no line,
    before the host is looked at), the refusals of the header, `not_reported` (a line) for keys the host did not report as a set, and
    `audit_unavailable` when the book did not write."""
    var operator: String
    try:
        operator = caller.operator().name()
    except denied:
        raise refused_by(denied)
    if not ssh or not tunnels:
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    if len(request.fingerprints) > MAX_PINNED:
        raise SshRefused(SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    for i in range(len(request.fingerprints)):
        if not fingerprint_ok(request.fingerprints[i]):
            raise SshRefused(SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    var reached: _Reached
    try:
        reached = _reach(ssh, hosts, operator, request.host_id)
    except refused:
        raise _written(ssh, operator, refused)
    try:
        tunnels.value().book.pin(operator, reached.host_id, request.fingerprints)
    except why:
        if why.kind == PinRefused.NOT_REPORTED:
            ssh.value().refused(operator, reached.host_id, SshRefusal.SSH_REFUSAL_NOT_REPORTED)
            raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_REPORTED)
        error["host keys were not pinned: the book did not write", "hostkeeper_coordinator_ssh"](
            Field("why", ArgStr(String(why)))
        )
        raise SshRefused(SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE)
    return _keys_of(tunnels, reached.host_id)


def tunnel_credential(caller: Caller) -> Credential:
    """What a tunnel of `caller` runs under: its API token, or a token of the tokens file."""
    try:
        return Credential.of_bearer(caller.operator())
    except:
        return Credential.token()


def ssh_tunnel_open[
    L: Ledger, R: RandomSource, E: EnrolledHosts
](
    ssh: Optional[Signing[L, R]],
    mut tunnels: Optional[Tunnels],
    caller: Caller,
    first: Optional[TunnelFrame],
    hosts: E,
    now: UInt64,
) raises SshRefused -> UInt64:
    """`ssh_tunnel_open_as` under the credential of the caller's bearer."""
    return ssh_tunnel_open_as(ssh, tunnels, caller, tunnel_credential(caller), first, hosts, now)


def ssh_tunnel_open_as[
    L: Ledger, R: RandomSource, E: EnrolledHosts
](
    ssh: Optional[Signing[L, R]],
    mut tunnels: Optional[Tunnels],
    caller: Caller,
    credential: Credential,
    first: Optional[TunnelFrame],
    hosts: E,
    now: UInt64,
) raises SshRefused -> UInt64:
    """Opens the tunnel the client's first frame (`first`: none when its stream failed or ended before a frame) asks for, as the
    caller, whose `credential` the poll holds the tunnel to. The tunnel's id: its first answer, `opened{login_user}`, is queued, and
    the client's further frames are offered to the tunnel.

    Raises `SshRefused`: see the header for the order; before the answer is a refusal, nothing is recorded."""
    var operator: String
    try:
        operator = caller.operator().name()
    except denied:
        raise refused_by(denied)
    if not ssh or not tunnels:
        raise SshRefused(SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    if tunnels.value().draining:
        raise SshRefused(SshRefusal.SSH_REFUSAL_DRAINING)
    if not first or first.value()._oneof0_case != 1:
        raise SshRefused(SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    var open = first.value().open.value().copy()
    var reached: _Reached
    try:
        reached = _reach(ssh, hosts, operator, open.host_id)
    except refused:
        raise _written(ssh, operator, refused)
    try:
        tunnels.value().reserve()
    except no_slot:
        if no_slot.draining:
            raise SshRefused(SshRefusal.SSH_REFUSAL_DRAINING)
        raise SshRefused(SshRefusal.SSH_REFUSAL_TOO_MANY_TUNNELS)
    var opening = Opening(
        operator.copy(),
        reached.host_id.copy(),
        open.cert_serial,
        tunnels.value().instance.copy(),
        tunnels.value().limits.live_secs,
        tunnels.value().limits.per_operator,
    )
    var dialed: Dialed
    try:
        dialed = tunnels.value().open_and_dial(opening)
    except failed:
        var refused: _Refused
        if failed.dial:
            refused = _Refused.plain(SshRefusal.SSH_REFUSAL_DIAL_FAILED)
        elif failed.refused.kind == OpenRefused.BAD_SERIAL:
            refused = _Refused.audited(SshRefusal.SSH_REFUSAL_BAD_SERIAL, reached.host_id)
        elif failed.refused.kind == OpenRefused.NO_ADDRESS:
            refused = _Refused.audited(SshRefusal.SSH_REFUSAL_NO_ADDRESS, reached.host_id)
        elif failed.refused.kind == OpenRefused.HOST_NOT_LIVE:
            refused = _Refused.audited(SshRefusal.SSH_REFUSAL_HOST_NOT_LIVE, reached.host_id)
        elif failed.refused.kind == OpenRefused.TOO_MANY:
            refused = _Refused.audited(SshRefusal.SSH_REFUSAL_TOO_MANY_TUNNELS, reached.host_id)
        else:
            error["a tunnel was not opened: the book did not write", "hostkeeper_coordinator_ssh"](
                Field("why", ArgStr(failed.refused.why))
            )
            refused = _Refused.plain(SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE)
        raise _written(ssh, operator, refused)
    var login_user = ssh.value().login_for(reached.host)
    return tunnels.value().start(dialed.opened.id, dialed.host.take(), operator, reached.host_id, credential.copy(), login_user, now)


# =============================================================================
# What a heartbeat tells the book.
# =============================================================================


def _hex(n: Int) -> String:
    var digits = "0123456789abcdef"
    return String(digits[byte=n : n + 1])


def _group(value: Int) -> String:
    """A 16-bit group as Rust writes it: lower-case hexadecimal without leading zeros."""
    var text = String()
    var started = False
    for shift in range(12, -1, -4):
        var digit = (value >> shift) & 0xF
        if digit != 0 or started or shift == 0:
            text += _hex(digit)
            started = True
    return text^


def canonical_address(text: String) -> Optional[String]:
    """The IP address `text` names (a bare address, `a.b.c.d:port` or `[v6]:port`), written as Rust's `to_canonical().to_string()` does:
    an IPv4-mapped IPv6 address as the IPv4 one, IPv6 compressed at its first longest run of zero groups. None for text that is no IP
    address."""
    var bytes = text.as_bytes()
    var host = text.copy()
    if len(bytes) > 0 and bytes[0] == UInt8(ord("[")):
        var close = text.find("]")
        if not close:
            return Optional[String]()
        host = String(text[byte = 1 : close.value()])
    else:
        var colons = 0
        var first = 0
        for i in range(len(bytes)):
            if bytes[i] == UInt8(ord(":")):
                if colons == 0:
                    first = i
                colons += 1
        if colons == 1:
            host = String(text[byte=0:first])
    if host.byte_length() == 0 or host == "localhost":
        return Optional[String]()
    var found: Optional[IpAddr]
    try:
        found = parse_ip_literal(host)
    except:
        return Optional[String]()
    if not found:
        return Optional[String]()
    var ip = found.take()
    if ip.is_ipv4():
        return Optional[String](_v4(ip.v4_be))
    var groups = List[Int]()
    for i in range(8):
        groups.append((Int(ip.v6[2 * i]) << 8) | Int(ip.v6[2 * i + 1]))
    var mapped = True
    for i in range(5):
        if groups[i] != 0:
            mapped = False
    if mapped and groups[5] == 0xFFFF:
        return Optional[String](_v4(UInt32(ip.v6[12]) | (UInt32(ip.v6[13]) << 8) | (UInt32(ip.v6[14]) << 16) | (UInt32(ip.v6[15]) << 24)))
    var best = -1
    var best_len = 1
    var i = 0
    while i < 8:
        if groups[i] == 0:
            var j = i
            while j < 8 and groups[j] == 0:
                j += 1
            if j - i > best_len:
                best = i
                best_len = j - i
            i = j
        else:
            i += 1
    var out = String()
    var k = 0
    while k < 8:
        if k == best:
            out += "::"
            k += best_len
            continue
        if k > 0 and k != best + best_len:
            out += ":"
        out += _group(groups[k])
        k += 1
    return Optional[String](out^)


def _v4(be: UInt32) -> String:
    return String(Int(be & 0xFF)) + "." + String(Int((be >> 8) & 0xFF)) + "." + String(Int((be >> 16) & 0xFF)) + "." + String(Int(be >> 24))


def hear_ssh(tunnels: Optional[Tunnels], host_id: String, from_address: Optional[String], reported: List[String]):
    """Tells the book a heartbeat of `host_id` came from `from_address` (an IP address, as text) reporting the host keys `reported`.
    Nothing when the coordinator holds no tunnels or the heartbeat has no address; a book that cannot note it is logged, and the
    heartbeat is answered anyway."""
    if not tunnels or not from_address:
        return
    var address = canonical_address(from_address.value())
    if not address:
        return
    try:
        tunnels.value().book.heard(host_id, address.value(), reported)
    except why:
        warn["a heartbeat's address and host keys were not noted", "hostkeeper_coordinator_ssh"](
            Field("why", ArgStr(String(why)))
        )
