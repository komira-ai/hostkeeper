# =============================================================================
# approve_parts.mojo -- what an approval and an approval by an inventory record share: the refusals, the claims quoted in
# the audit, the audit entry of an approval, and the checks of an operator's text.
# =============================================================================
#
# The port of the free functions and types of crates/hostkeeper-coordinator/src/enrollment/approve.rs that by_record.rs
# uses as well (`token_of`, `role_of`, `refusal_of`, `quoted`, `claims_summary`, `approval_entry`, `Checked`,
# `Enrollment::recorded`) and of `optional_reason` (crates/hostkeeper-coordinator/src/operator.rs, with `operate::reason`).
# They live in a module of their own, which does not name `Enrollment`, so that the core of the enrollment can call
# approval by a record without a cycle of imports between modules; approve.mojo re-exports what the tests name from it.
#
# Differences from the Rust:
# - `RecordedApproval` (what the store lists) is not named: `ApprovalLine` holds the same fields for the audit entry.
# - `optional_reason` raises `invalid_request` for a reason that is not one, the only refusal both its callers (approve and
#   reject) give it; it answers none for a reason empty once trimmed.
# - `refusal_of` is `approve_refusal_of`; the log line is komira `log`'s, with the Rust message.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_enrollment.names import HostId, KeyHash, Role, ServiceName
from hostkeeper_enrollment.record_key import MacNonceHash
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.store_approve import ApprovalRecord, Decision
from hostkeeper_enrollment.store_errors import ApproveError
from hostkeeper_enrollment_store.store import Claims
from hostkeeper_proto.enrollment import EnrollmentRefusal
from hostkeeper_wire.names import RoleName

from hostkeeper_coordinator_enrollment.ops import (
    ACTION_AUTO_APPROVED,
    ACTION_ENROLL_APPROVE,
    ACTION_ENROLL_REPLACE,
    INVENTORY_APPROVER,
    UNGROUPED_ROLE,
)

comptime _MODULE = "hostkeeper_coordinator_enrollment.approve"

comptime CLAIM_BYTES = 64
"""The most characters of one claim an audit entry quotes (the Rust `CLAIM_BYTES`, which counts characters)."""

comptime MAX_REASON_BYTES = 256
"""The longest reason an operator gives, in bytes (`operate::MAX_REASON_BYTES`)."""

comptime _REFUSAL_PREFIX = "ENROLLMENT_REFUSAL_"


def token_of(refusal: EnrollmentRefusal) -> String:
    """The token of `refusal`: its name without the prefix, in lower case."""
    var name = refusal.json_name()
    if name.startswith(_REFUSAL_PREFIX):
        var rest = String(name[byte = _REFUSAL_PREFIX.byte_length() :])
        name = rest^
    return name.lower()


struct Refused(Copyable, Movable, Writable):
    """An operator call refused: the proto `EnrollmentRefusal` it carries (a proto enum is no `Writable`, so it cannot be an
    untyped error by itself; this wrapper can, and its text is the refusal's token)."""

    var refusal: EnrollmentRefusal

    def __init__(out self, refusal: EnrollmentRefusal):
        self.refusal = refusal

    def write_to[W: Writer](self, mut writer: W):
        writer.write(token_of(self.refusal))


def token_of(refusal: Refused) -> String:
    """The token of the refusal `refusal` carries."""
    return token_of(refusal.refusal)


def _role_both(role: String) raises -> Role:
    _ = RoleName.parse(role)
    return Role.parse(role)


def role_of(role: String) -> Optional[Role]:
    """`role` if it is one both by the operator API's rule (a letter first) and the store's."""
    try:
        return Optional[Role](_role_both(role))
    except:
        return Optional[Role]()


def _has_control(text: String) -> Bool:
    for c in text.codepoints():
        var cp = Int(c.to_u32())
        if cp < 0x20 or (cp >= 0x7F and cp <= 0x9F):
            return True
    return False


def optional_reason(text: String) raises EnrollmentRefusal -> Optional[String]:
    """The reason of a call whose reason may be left out: none for `text` empty once trimmed, else the text trimmed: 1 to 256
    bytes with no control character. Raises `invalid_request` for a reason that is not one."""
    var trimmed = String(text.strip())
    if trimmed == "":
        return Optional[String]()
    if trimmed.byte_length() > MAX_REASON_BYTES or _has_control(trimmed):
        raise EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_REQUEST)
    return Optional[String](trimmed^)


def services_of(names: List[String]) -> Optional[List[ServiceName]]:
    """The services named, each by its rule, without repeats, in name order; none when one breaks its rule."""
    var unique = List[String]()
    for i in range(len(names)):
        if not (names[i] in unique):
            unique.append(names[i].copy())
    for i in range(1, len(unique)):
        var j = i
        while j > 0 and unique[j] < unique[j - 1]:
            var held = unique[j].copy()
            unique[j] = unique[j - 1].copy()
            unique[j - 1] = held^
            j -= 1
    var out = List[ServiceName]()
    for i in range(len(unique)):
        try:
            out.append(ServiceName.parse(unique[i]))
        except:
            return Optional[List[ServiceName]]()
    return Optional[List[ServiceName]](out^)


def approve_refusal_of(e: ApproveError) -> EnrollmentRefusal:
    """The refusal an error of the store's approval is; a failure of the store is logged."""
    if e.kind == ApproveError.UNKNOWN_REQUEST:
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_UNKNOWN_REQUEST)
    if e.kind == ApproveError.KEY_MISMATCH:
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_KEY_MISMATCH)
    if e.kind == ApproveError.NOT_PENDING:
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_NOT_PENDING)
    if e.kind == ApproveError.HOST_ID_TAKEN:
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_HOST_ID_TAKEN)
    if e.kind == ApproveError.DENIED:
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_DENIED)
    if e.kind == ApproveError.RENEWAL_OF_OTHER_HOST:
        # A renewal is approved under the host id it renews, and no other.
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_HOST_ID)
    if e.kind == ApproveError.DUPLICATE_CLAIM:
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_DUPLICATE_CLAIM)
    if e.kind == ApproveError.HOST_GROUP_DIFFERS:
        return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_HOST_GROUP_DIFFERS)
    # Only the Mac path names a nonce, and it declines on a nonce refusal before it asks this; what remains is a failure of
    # the store.
    error["an approval could not be written: nothing changed", _MODULE](Field("why", ArgStr(String(e))))
    return EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_STORE_FAILED)


def quoted(text: String) -> String:
    """`text`, a host's claim, as an audit entry quotes it: at most `CLAIM_BYTES` characters, every character that is not
    printable ASCII written `?`."""
    var out = String()
    var taken = 0
    for c in text.codepoints():
        if taken >= CLAIM_BYTES:
            break
        var cp = Int(c.to_u32())
        if cp >= 0x21 and cp <= 0x7E:
            out += chr(cp)
        else:
            out += "?"
        taken += 1
    return out^


def claims_summary(claims: Claims) -> String:
    """The claims of a request, as an audit entry summarises them: the ones it made."""
    var addresses = List[String]()
    for i in range(len(claims.addresses)):
        addresses.append(quoted(claims.addresses[i]))
    var names = List[String]()
    var values = List[String]()
    names.append("machine_id")
    values.append(quoted(claims.machine_id))
    names.append("dmi_serial")
    values.append(quoted(claims.dmi_serial))
    names.append("product_uuid")
    values.append(quoted(claims.dmi_product_uuid))
    names.append("mac_serial")
    values.append(quoted(claims.mac_serial))
    names.append("platform_uuid")
    values.append(quoted(claims.mac_platform_uuid))
    names.append("addresses")
    values.append(String(",").join(addresses))
    var parts = List[String]()
    for i in range(len(names)):
        if values[i] != "":
            parts.append(names[i] + "=" + values[i])
    return String(" ").join(parts)


struct Approved(Copyable, Movable):
    """An approval made."""

    var request: RequestView
    """The request as it was pending, when the approval was made."""
    var host_id: HostId
    """The host id the certificate will name."""
    var role: Role
    """The role the store recorded: the group's name for a host placed in a group."""
    var group: String
    """The host group the host was placed in; empty for none."""
    var replaced: Bool
    """Whether the approval took the host id over (`replace`)."""
    var entry: Optional[AuditEntry]
    """The audit entry of the approval as numbered, which the operator's answer carries; none for an approval by a record, and when
    the entry could not be written (logged)."""

    def __init__(
        out self,
        var request: RequestView,
        var host_id: HostId,
        var role: Role,
        var group: String,
        replaced: Bool,
        var entry: Optional[AuditEntry] = Optional[AuditEntry](),
    ):
        self.request = request^
        self.host_id = host_id^
        self.role = role^
        self.group = group^
        self.replaced = replaced
        self.entry = entry^


struct Checked(Copyable, Movable):
    """The fields of an approval, checked."""

    var request_id: KeyHash
    var key_sha256: KeyHash
    var decision: Decision
    var reason: String

    def __init__(out self, var request_id: KeyHash, var key_sha256: KeyHash, var decision: Decision, var reason: String):
        self.request_id = request_id^
        self.key_sha256 = key_sha256^
        self.decision = decision^
        self.reason = reason^


struct ApprovalLine(Copyable, Movable):
    """An approval as the store lists it (`RecordedApproval`), for the audit entry."""

    var request_id: KeyHash
    var host_id: String
    var role: String
    var host_group: String
    var services: List[String]
    var replace: Bool
    var approver: String
    var approved_unix: UInt64
    var reason: String
    var claims: Claims
    var mac_nonce: Bool

    def __init__(
        out self,
        var request_id: KeyHash,
        var host_id: String,
        var role: String,
        var host_group: String,
        var services: List[String],
        replace: Bool,
        var approver: String,
        approved_unix: UInt64,
        var reason: String,
        var claims: Claims,
        mac_nonce: Bool,
    ):
        self.request_id = request_id^
        self.host_id = host_id^
        self.role = role^
        self.host_group = host_group^
        self.services = services^
        self.replace = replace
        self.approver = approver^
        self.approved_unix = approved_unix
        self.reason = reason^
        self.claims = claims^
        self.mac_nonce = mac_nonce


def recorded_of(checked: Checked, record: ApprovalRecord, claims: Claims, host_group: String) -> ApprovalLine:
    """The approval the store just wrote for `checked` with `record`, for a request that claimed `claims`, putting its host in
    `host_group` (empty for none), as the store lists it."""
    var services = List[String]()
    for i in range(len(checked.decision.services)):
        services.append(checked.decision.services[i].as_str())
    return ApprovalLine(
        checked.request_id.copy(),
        checked.decision.host_id.as_str(),
        checked.decision.role.as_str(),
        host_group.copy(),
        services^,
        checked.decision.replace,
        record.approver.copy(),
        record.approved_unix,
        record.reason.copy(),
        claims.copy(),
        Bool(record.mac_nonce),
    )


def approval_entry(approval: ApprovalLine) -> AuditEntry:
    """The audit entry of `approval`: by its approver, about its host id; its reason starts with `request <id>;`. An approval
    by an inventory record is `enrollment.auto_approved` and names the record after the request. An approval that put its
    host in a group names the group (`group web`), in its reason and as the entry's `host_group`, in place of its role and
    services."""
    var action = String(ACTION_ENROLL_APPROVE)
    var record = String()
    if approval.approver == String(INVENTORY_APPROVER):
        action = String(ACTION_AUTO_APPROVED)
        record = String("record ") + approval.host_id + "; "
    elif approval.replace:
        action = String(ACTION_ENROLL_REPLACE)
    var services = String("none")
    if len(approval.services) > 0:
        services = String(",").join(approval.services)
    var placed: String
    if approval.host_group == "" and approval.role == String(UNGROUPED_ROLE):
        placed = String("no group")
    elif approval.host_group == "":
        placed = String("role ") + approval.role + "; services " + services
    else:
        placed = String("group ") + approval.host_group
    var entry = AuditEntry.new(approval.approver, action)
    entry.node_id = Optional[String](approval.host_id.copy())
    if approval.host_group != "":
        entry.host_group = Optional[String](approval.host_group.copy())
    var reason = (
        String("request ")
        + approval.request_id.to_hex()
        + "; "
        + record
        + placed
        + "; claims "
        + claims_summary(approval.claims)
    )
    if approval.reason != "":
        reason += "; " + approval.reason
    entry.reason = Optional[String](reason^)
    return entry^


def no_nonce() -> Optional[MacNonceHash]:
    """The nonce of an approval that consumes none."""
    return Optional[MacNonceHash]()
