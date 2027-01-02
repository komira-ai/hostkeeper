# =============================================================================
# ssh_heartbeat.mojo -- what a host is sent of the SSH access, and what its daemon reported of it (feature `ssh-v1`).
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_heartbeat.rs (docs/design/ssh-through-coordinator.md, sections 9 and 10), as free
# functions the api's heartbeat calls: `hear_ssh_report` before the answer is built, `ssh_access_for` after it, as `operator_keys` does.
#
# What a host is sent. The answer to a heartbeat over gRPC from a daemon that announces the feature carries an `SshAccess`
# (`ssh_access_for`) when this coordinator advertises the feature and holds an SSH user CA, the host is enrolled, and the ledger could be
# read. It holds the CA public keys of the host's class only (a fleet host the keys of the CA secret, the current one and, while a
# rotation runs, the next; a control-plane host the key of `--ssh-cp-ca-public-file`, or, without it, the public half of
# `--ssh-cp-ca-secret-file`; a control-plane host the coordinator holds neither for is sent `enabled = false` and no key, which makes its
# daemon revert what it set up), the principal `hk-host-<host id>`, the account that takes certificates (the Linux or the Mac one, by the
# host's enrollment), `--ssh-password-auth`, and the serials of the host's revoked certificates that have not expired.
#
# Its `generation` is a number made from every other field (`generation`), so it changes at any change of them and is the same on every
# instance of the coordinator and after a restart: a stored format (B8), held by a value made outside this code. It is sent in every
# answer until the host's last report says it applied or refused that generation (`SshReport.applied_generation`). A heartbeat that
# arrives while the ledger cannot be read is answered with nothing for the access: the daemon keeps what it has and the next heartbeat
# tries again.
#
# What a host reported. The last `SshReport` of each daemon that announces the feature is kept (`SshReports`), in memory only: after a
# restart the coordinator holds none until the next heartbeat of each host, which carries it again. A report whose `state` is over 32
# bytes, that lists more than 8 host key fingerprints or one that is not `SHA256:` and 43 base64 characters is dropped, counted and
# logged as a dropped fact, and the report read before is kept; a `state` outside the closed set is kept as `other` and a `detail` over
# 128 bytes is cut at a character boundary.
#
# Differences from the Rust code: the report table is behind an `ArcPointer` (copies share it) and has no lock of its own (the listener
# serializes calls); the ledger's read is a plain call; `show_ssh_report`, which puts the report in the operator's view of a host, is
# the api's (it is its `Hosts.List` and `Hosts.Get`).
# =============================================================================

from std.memory import ArcPointer

from crypto import sha256
from log import ArgStr, Field, warn

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.consts import SSH_FEATURE
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.repository_report import cut
from hostkeeper_coordinator_groups.seams import EnrolledHost, EnrolledHosts
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_proto.agent import HeartbeatRequest, SshAccess, SshReport
from hostkeeper_wire import HostId, Identity

from hostkeeper_coordinator_ssh.ssh_access import fingerprint_ok
from hostkeeper_coordinator_ssh.ssh_ledger import Ledger
from hostkeeper_coordinator_ssh.ssh_operators import Class
from hostkeeper_coordinator_ssh.ssh_sign import Signing, principal

comptime FEATURE: StaticString = SSH_FEATURE
"""The feature a daemon announces and a coordinator advertises when it speaks of SSH."""

comptime FACT: StaticString = "ssh"
"""The name a bad report is counted under."""

comptime MAX_STATE: Int = 32
comptime MAX_DETAIL: Int = 128
comptime MAX_FINGERPRINTS: Int = 8


def states() -> List[String]:
    """The closed set of the states a daemon reports: any other is kept as `other`."""
    var out = List[String]()
    out.append("applied")
    out.append("disabled")
    out.append("needs_full_disk_access")
    out.append("blocked_by_allow_list")
    out.append("sshd_missing")
    out.append("no_include")
    out.append("config_invalid")
    out.append("reload_failed")
    out.append("would_lock_out")
    out.append("no_login_user")
    out.append("cert_login_not_possible")
    out.append("shadowed_by_stock")
    out.append("blocked_by_access_group")
    out.append("unsupported")
    return out^


def _empty_report() -> SshReport:
    return SshReport(0, String(), List[String](), String())


struct _Cell(Movable):
    var ids: List[String]
    var reports: List[SshReport]

    def __init__(out self):
        self.ids = List[String]()
        self.reports = List[SshReport]()


struct SshReports(Copyable, Movable):
    """The last report of each host, in memory. Copies share one table (a host's row is replaced, so the table holds one row a host)."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self):
        self._cell = ArcPointer[_Cell](_Cell())

    def report_of(self, id: HostId) -> Optional[SshReport]:
        """The last report of the host, if it sent one."""
        for i in range(len(self._cell[].ids)):
            if self._cell[].ids[i] == id.as_str():
                return Optional[SshReport](self._cell[].reports[i].copy())
        return Optional[SshReport]()

    def note(self, id: HostId, var report: SshReport):
        """Keeps `report` as the host's last."""
        for i in range(len(self._cell[].ids)):
            if self._cell[].ids[i] == id.as_str():
                self._cell[].reports[i] = report^
                return
        self._cell[].ids.append(id.as_str())
        self._cell[].reports.append(report^)

    def forget(self, id: HostId):
        """Forgets the host's report: a retired host has none."""
        for i in range(len(self._cell[].ids)):
            if self._cell[].ids[i] == id.as_str():
                _ = self._cell[].ids.pop(i)
                _ = self._cell[].reports.pop(i)
                return


def kept(said: SshReport) -> Optional[SshReport]:
    """The report `said` holds, or none when it breaks a rule: a `state` over 32 bytes, more than 8 fingerprints, or one that is not
    `SHA256:` and 43 base64 characters. A `state` outside the closed set is kept as `other`, a `detail` over 128 bytes cut at a
    character boundary."""
    if said.state.byte_length() > MAX_STATE or len(said.host_key_fingerprints) > MAX_FINGERPRINTS:
        return Optional[SshReport]()
    for i in range(len(said.host_key_fingerprints)):
        if not fingerprint_ok(said.host_key_fingerprints[i]):
            return Optional[SshReport]()
    var state = String("other")
    var known = states()
    for i in range(len(known)):
        if known[i] == said.state:
            state = said.state.copy()
    return Optional[SshReport](
        SshReport(said.applied_generation, state^, said.host_key_fingerprints.copy(), cut(said.detail, MAX_DETAIL))
    )


def announces(request: HeartbeatRequest) -> Bool:
    """Whether a heartbeat over gRPC announces the feature."""
    for i in range(len(request.features)):
        if request.features[i] == String(FEATURE):
            return True
    return False


def _put_u64(mut out: List[UInt8], n: UInt64):
    for shift in range(7, -1, -1):
        out.append(UInt8((n >> UInt64(8 * shift)) & 0xFF))


def _put(mut out: List[UInt8], text: String):
    _put_u64(out, UInt64(text.byte_length()))
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        out.append(bytes[i])


def generation(access: SshAccess) -> UInt64:
    """The generation of `access`: the first eight bytes, big-endian, of the SHA-256 of `enabled` (one byte), the number of keys, each
    key, the login user, the principal, the password policy (each text with its length in eight big-endian bytes in front), the number
    of serials and each serial (eight bytes); at least 1, for 0 means the host never saw one. The access's own `generation` is no input."""
    var bytes = List[UInt8]()
    if access.enabled:
        bytes.append(1)
    else:
        bytes.append(0)
    _put_u64(bytes, UInt64(len(access.ca_public_keys)))
    for i in range(len(access.ca_public_keys)):
        _put(bytes, access.ca_public_keys[i])
    _put(bytes, access.login_user)
    _put(bytes, access.principal)
    _put(bytes, access.password_auth)
    _put_u64(bytes, UInt64(len(access.revoked_serials)))
    for i in range(len(access.revoked_serials)):
        _put_u64(bytes, access.revoked_serials[i])
    var digest = sha256(Span(bytes))
    var first = UInt64(0)
    for i in range(8):
        first = (first << 8) | UInt64(digest[i])
    if first == 0:
        return 1
    return first


def _ca_public_keys[L: Ledger, R: RandomSource](ssh: Signing[L, R], class_: Class) -> List[String]:
    var out = List[String]()
    if class_ == Class.FLEET:
        for i in range(len(ssh.fleet)):
            out.append(ssh.fleet[i].public_line())
    elif ssh.control_plane_public:
        out.append(ssh.control_plane_public.value().copy())
    elif ssh.control_plane:
        out.append(ssh.control_plane.value().public_line())
    return out^


def access_of[
    L: Ledger, R: RandomSource
](ssh: Signing[L, R], id: String, host: EnrolledHost, var revoked: List[UInt64]) -> SshAccess:
    """The access of the host `id`: its class's CA keys, its principal, login user and password policy and its revoked serials, and the
    generation of them."""
    var keys = _ca_public_keys(ssh, ssh.class_of(id))
    var access = SshAccess(
        0, len(keys) > 0, keys^, ssh.login_for(host), principal(id), ssh.password_auth.as_str(), revoked^
    )
    access.generation = generation(access)
    return access^


def hear_ssh_report[
    B: Backend
](reports: SshReports, c: Coordinator[B], who: Identity, request: HeartbeatRequest):
    """Notes what a heartbeat over gRPC from `who` said of the SSH access, when its daemon announced the feature: the report, or the
    empty one when it sent none; a report that breaks a rule is counted and logged as a dropped fact, and the one read before is kept."""
    if not announces(request):
        return
    var report = Optional[SshReport]()
    if request.ssh:
        report = kept(request.ssh.value())
    else:
        report = Optional[SshReport](_empty_report())
    if report:
        reports.note(who.host_id.copy(), report.take())
        return
    var facts = List[String]()
    facts.append(String(FACT))
    _ = c.core.note_extras_dropped(who, "the ssh report breaks a rule", facts)


def ssh_access_for[
    B: Backend, L: Ledger, R: RandomSource, E: EnrolledHosts
](
    c: Coordinator[B],
    reports: SshReports,
    ssh: Optional[Signing[L, R]],
    enrolled: E,
    who: Identity,
    request: HeartbeatRequest,
) -> Optional[SshAccess]:
    """The access the answer to a heartbeat over gRPC from `who` carries, if it carries it: when the daemon announced the feature, this
    coordinator advertises it and holds an SSH CA, the host is enrolled and its revocations could be read, and the host's last report
    does not hold the access's generation (so it is sent in every answer until the host reports it applied or refused)."""
    if not announces(request):
        return Optional[SshAccess]()
    var advertised = False
    for i in range(len(c.core.features)):
        if c.core.features[i] == String(FEATURE):
            advertised = True
    if not advertised or not ssh:
        return Optional[SshAccess]()
    var id = who.host_id.as_str()
    var found: Optional[EnrolledHost]
    try:
        found = enrolled.enrolled_host(id)
    except why:
        warn["the ssh access is not sent: the host cannot be read", "hostkeeper_coordinator_ssh"](
            Field("host_id", ArgStr(id.copy())), Field("why", ArgStr(String(why)))
        )
        return Optional[SshAccess]()
    if not found:
        warn["the ssh access is not sent: the host is not enrolled", "hostkeeper_coordinator_ssh"](
            Field("host_id", ArgStr(id.copy()))
        )
        return Optional[SshAccess]()
    var revoked: List[UInt64]
    try:
        revoked = ssh.value().ledger.revoked_serials(id)
    except why:
        warn["the ssh access is not sent: the revocations cannot be read", "hostkeeper_coordinator_ssh"](
            Field("host_id", ArgStr(id.copy())), Field("why", ArgStr(String(why)))
        )
        return Optional[SshAccess]()
    var access = access_of(ssh.value(), id, found.value(), revoked^)
    var held = reports.report_of(who.host_id.copy()).or_else(_empty_report())
    if held.applied_generation == access.generation:
        return Optional[SshAccess]()
    return Optional[SshAccess](access^)
