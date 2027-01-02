# =============================================================================
# ssh_ledger.mojo -- the ledger of the SSH user certificates the coordinator signs: the `Ledger` port, the audit chain, its details.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_ledger.rs (docs/design/ssh-through-coordinator.md, section 5), without its test
# memory ledger (`ssh_ledger_memory.mojo`).
#
# The ledger keeps the row of each certificate, the revocations, and the audit of the SSH calls, whose rows are chained by hash: each
# row carries the SHA-256 of the row before it and its own content (`chain_hash`), so a row that is deleted or edited breaks every row
# after it. The hash, the detail JSON and the action words are bytes that a Rust coordinator and this one both read and write
# (decision B8): they are the Rust's exactly, held by the pinned values of `tests/test_ssh_ledger.mojo`.
#
# Differences from the Rust code:
# - `Ledger` is a trait the memory ledger and the Postgres ledger implement (one suite, `ssh_ledger_conformance.mojo`, runs on both);
#   the Rust trait has the one real implementation and a test one.
# - `Issue` owns its strings, `Revocation` is a kind and a value, `LedgerError` is a kind and a text, raised as a typed error.
# - The detail JSON is written by hand, in the order the Rust structs declare their keys, with serde_json's string escapes.
# =============================================================================

from crypto import sha256

comptime CERT_SIGNED: StaticString = "ssh_cert_signed"
"""The `action` of the line a certificate's row is written with."""
comptime REVOKE: StaticString = "ssh_revoke"
"""The `action` of a revocation's line."""
comptime DENIED: StaticString = "ssh_denied"
"""The `action` of a refusal's line, for a caller the coordinator knew."""

comptime GENESIS_BYTES: Int = 32


def genesis() -> List[UInt8]:
    """The `prev_hash` of the first row of the chain: 32 zero bytes."""
    return List[UInt8](length=GENESIS_BYTES, fill=0)


struct Line(Copyable, Equatable, Movable, Writable):
    """One row of the audit, as the chain hashes it."""

    var at_unix: UInt64
    var by: String
    var action: String
    var subject: Optional[String]
    """The host the line concerns, or the operator a revocation names."""
    var detail: String
    """A JSON object of the rest: the serial, the key's fingerprint, the expiry, the reason."""

    def __init__(
        out self, at_unix: UInt64, var by: String, var action: String, var subject: Optional[String], var detail: String
    ):
        self.at_unix = at_unix
        self.by = by^
        self.action = action^
        self.subject = subject^
        self.detail = detail^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.at_unix == other.at_unix
            and self.by == other.by
            and self.action == other.action
            and self.subject == other.subject
            and self.detail == other.detail
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.at_unix, " ", self.by, " ", self.action, " ", self.subject.or_else("-"), " ", self.detail)


def _put_field(mut buffer: List[UInt8], field: String):
    """Appends `field` with its length in front: eight bytes, big-endian."""
    var bytes = field.as_bytes()
    var n = UInt64(len(bytes))
    for shift in range(7, -1, -1):
        buffer.append(UInt8((n >> UInt64(8 * shift)) & 0xFF))
    for i in range(len(bytes)):
        buffer.append(bytes[i])


def chain_hash(prev: List[UInt8], line: Line) -> List[UInt8]:
    """The hash of `line` after the row whose hash is `prev`: SHA-256 of `prev` and each field of the line (the time in decimal text,
    the operator, the action, the subject, the detail) with its length in front (eight bytes, big-endian), so no two lines hash alike
    by where one field ends and the next begins. A line with no subject hashes as one with an empty subject."""
    var buffer = List[UInt8]()
    for i in range(len(prev)):
        buffer.append(prev[i])
    _put_field(buffer, String(line.at_unix))
    _put_field(buffer, line.by)
    _put_field(buffer, line.action)
    _put_field(buffer, line.subject.or_else(String()))
    _put_field(buffer, line.detail)
    var digest = sha256(Span(buffer))
    return List[UInt8](Span(digest))


struct Issue(Copyable, Movable):
    """A certificate to be signed, as the ledger records it before it exists."""

    var operator: String
    var api_token: Optional[String]
    """The API token the operator called with, if any: the line's detail names it."""
    var host_id: String
    var fingerprint: String
    var ttl_secs: UInt64
    var reason: String

    def __init__(
        out self,
        var operator: String,
        var api_token: Optional[String],
        var host_id: String,
        var fingerprint: String,
        ttl_secs: UInt64,
        var reason: String,
    ):
        self.operator = operator^
        self.api_token = api_token^
        self.host_id = host_id^
        self.fingerprint = fingerprint^
        self.ttl_secs = ttl_secs
        self.reason = reason^


struct Issued(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What the ledger gives for the certificate: its serial and the time it was recorded at, the database's, from which the
    certificate's validity is counted."""

    var serial: UInt64
    var issued_unix: UInt64

    def __init__(out self, serial: UInt64, issued_unix: UInt64):
        self.serial = serial
        self.issued_unix = issued_unix

    def __eq__(self, other: Self) -> Bool:
        return self.serial == other.serial and self.issued_unix == other.issued_unix

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.serial, "@", self.issued_unix)


struct Revocation(Copyable, Equatable, Movable, Writable):
    """What a revocation names: every certificate of an operator that has not expired, or one certificate."""

    var by_serial: Bool
    var operator: String
    var serial: UInt64

    def __init__(out self, by_serial: Bool, var operator: String, serial: UInt64):
        self.by_serial = by_serial
        self.operator = operator^
        self.serial = serial

    @staticmethod
    def of_operator(name: String) -> Revocation:
        return Revocation(False, name.copy(), 0)

    @staticmethod
    def of_serial(serial: UInt64) -> Revocation:
        return Revocation(True, String(), serial)

    def __eq__(self, other: Self) -> Bool:
        return self.by_serial == other.by_serial and self.operator == other.operator and self.serial == other.serial

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.by_serial:
            writer.write("serial ", self.serial)
        else:
            writer.write("operator ", self.operator)


struct LedgerError(Copyable, Equatable, Movable, Writable):
    """Why the ledger did not write."""

    var kind: UInt8
    var why: String

    comptime UNKNOWN_CERT: UInt8 = 0
    """A revocation names an operator or a serial no certificate was made for."""
    comptime UNWRITTEN: UInt8 = 1
    """The database could not take the write, or its outcome is not known: nothing changed as far as this call can tell."""
    comptime UNREAD: UInt8 = 2
    """The database could not be read."""

    def __init__(out self, kind: UInt8, var why: String):
        self.kind = kind
        self.why = why^

    @staticmethod
    def unknown_cert() -> LedgerError:
        return LedgerError(LedgerError.UNKNOWN_CERT, String())

    @staticmethod
    def unwritten(why: String) -> LedgerError:
        return LedgerError(LedgerError.UNWRITTEN, why.copy())

    @staticmethod
    def unread(why: String) -> LedgerError:
        return LedgerError(LedgerError.UNREAD, why.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == LedgerError.UNKNOWN_CERT:
            writer.write("no certificate was made for it")
        elif self.kind == LedgerError.UNWRITTEN:
            writer.write("the ledger could not be written: ", self.why)
        else:
            writer.write("the ledger could not be read: ", self.why)


# =============================================================================
# The details, as JSON text: their keys in the order the Rust structs declare them (the text is hashed into the chain).
# =============================================================================


def _hex_digit(n: Int) -> String:
    var digits = "0123456789abcdef"
    return String(digits[byte=n : n + 1])


def json_string(text: String) -> String:
    """`text` as a JSON string, escaped as serde_json does: the quote and the backslash, the short escapes of the controls that have
    one, `\\u00xx` (lower case) for the others below 0x20; nothing else (not DEL, not `/`, not a byte of UTF-8)."""
    var out = List[UInt8]()
    out.append(0x22)
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if b == 0x22 or b == 0x5C:
            out.append(0x5C)
            out.append(b)
        elif b == 0x0A:
            out.append(0x5C)
            out.append(UInt8(ord("n")))
        elif b == 0x0D:
            out.append(0x5C)
            out.append(UInt8(ord("r")))
        elif b == 0x09:
            out.append(0x5C)
            out.append(UInt8(ord("t")))
        elif b == 0x08:
            out.append(0x5C)
            out.append(UInt8(ord("b")))
        elif b == 0x0C:
            out.append(0x5C)
            out.append(UInt8(ord("f")))
        elif b < 0x20:
            var unicode = String("\\u00") + _hex_digit(Int(b >> 4)) + _hex_digit(Int(b & 0xF))
            var u = unicode.as_bytes()
            for j in range(len(u)):
                out.append(u[j])
        else:
            out.append(b)
    out.append(0x22)
    return String(unsafe_from_utf8=Span(out))


def signed_detail(serial: UInt64, issue: Issue, expires_unix: UInt64) -> String:
    """The detail of the line of a certificate."""
    var text = (
        String('{"serial":')
        + String(serial)
        + ',"key_fingerprint":'
        + json_string(issue.fingerprint)
        + ',"expires_unix":'
        + String(expires_unix)
        + ',"reason":'
        + json_string(issue.reason)
    )
    if issue.api_token:
        text += ',"api_token":' + json_string(issue.api_token.value())
    text += "}"
    return text^


def revoke_detail(target: Revocation, revoked: UInt64) -> String:
    """The detail of the line of a revocation."""
    if target.by_serial:
        return String('{"serial":') + String(target.serial) + ',"revoked":' + String(revoked) + "}"
    return String('{"operator":') + json_string(target.operator) + ',"revoked":' + String(revoked) + "}"


def revoke_subject(target: Revocation) -> String:
    """The subject of the line of a revocation: the operator's name, or the serial as decimal text."""
    if target.by_serial:
        return String(target.serial)
    return target.operator.copy()


def denied_detail(why: String) -> String:
    """The detail of a refusal's line."""
    return String('{"why":') + json_string(why) + "}"


def signed_line(now: UInt64, serial: UInt64, issue: Issue, expires_unix: UInt64) -> Line:
    """The line of a certificate made at `now`."""
    return Line(
        now,
        issue.operator.copy(),
        String(CERT_SIGNED),
        Optional[String](issue.host_id.copy()),
        signed_detail(serial, issue, expires_unix),
    )


def revoke_line(now: UInt64, by: String, target: Revocation, revoked: UInt64) -> Line:
    """The line of a revocation made at `now` by `by`."""
    return Line(
        now, by.copy(), String(REVOKE), Optional[String](revoke_subject(target)), revoke_detail(target, revoked)
    )


def denied_line(now: UInt64, by: String, host_id: String, why: String) -> Line:
    """The line of a refusal made at `now`."""
    return Line(now, by.copy(), String(DENIED), Optional[String](host_id.copy()), denied_detail(why))


trait Ledger(Copyable, Deinitable, Movable):
    """Where the certificates, revocations and the audit chain are kept: the database's tables (`PgLedger`), or, in a test, memory
    (`MemoryLedger`). The Postgres ledger passes the same suite the memory one does."""

    def issue(self, issue: Issue) raises LedgerError -> Issued:
        """Records the certificate and its audit line, in one write, and gives its serial and the time. Nothing is recorded when this
        fails, and then no certificate may be made. Raises `LedgerError.UNWRITTEN`."""
        ...

    def revoke(self, by: String, target: Revocation) raises LedgerError -> UInt64:
        """Revokes by `by`, and writes its audit line in the same write; how many certificates were newly revoked, none when every one
        the target names was revoked already or is past its `valid_before` (one second after its `expires_unix`). Raises
        `LedgerError.UNKNOWN_CERT` when no certificate was ever made for the target, and `UNWRITTEN`."""
        ...

    def denied(self, by: String, host_id: String, why: String) raises LedgerError:
        """Writes the audit line of a refusal of `by`: the host asked for and the reason token. Raises `LedgerError.UNWRITTEN`."""
        ...

    def revoked_serials(self, host_id: String) raises LedgerError -> List[UInt64]:
        """The serials, ascending, of the revoked certificates of the host `host_id` that sshd could still accept by the ledger's clock,
        through the second `expires_unix` itself (the certificate's `valid_before` is `expires_unix + 1`): the ones the host's sshd is
        told to refuse. Raises `LedgerError.UNREAD` when the ledger cannot be read."""
        ...
