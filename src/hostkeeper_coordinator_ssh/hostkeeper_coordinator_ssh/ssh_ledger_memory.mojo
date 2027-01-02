# =============================================================================
# ssh_ledger_memory.mojo -- the ledger in memory, for tests that do not need a database.
# =============================================================================
#
# The port of the `#[cfg(test)] mod memory` of crates/hostkeeper-coordinator/src/ssh_ledger.rs: a clock a test sets, the certificate
# rows, the revocations, the audit chain, and writes a test makes fail. The Postgres ledger (`ssh_ledger_pg.mojo`) passes the same
# suite (`ssh_ledger_conformance.mojo`).
#
# Differences from the Rust code: the state is behind an `ArcPointer`, so that the copy the signing holds and the copy a test reads
# see the same rows (Rust shares an `Arc<Memory>`); there is no lock, for there are no threads. The write the memory ledger makes
# after the refusals are used up is the same whether it is called from a test or from the signing.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_ssh.ssh_ledger import (
    Issue,
    Issued,
    Ledger,
    LedgerError,
    Line,
    Revocation,
    chain_hash,
    denied_line,
    genesis,
    revoke_line,
    signed_line,
)

comptime _DOWN: StaticString = "the ledger is down"


struct Cert(Copyable, Equatable, Movable, Writable):
    """A certificate's row."""

    var serial: UInt64
    var operator: String
    var host_id: String
    var fingerprint: String
    var issued_unix: UInt64
    var expires_unix: UInt64
    var reason: String

    def __init__(
        out self,
        serial: UInt64,
        var operator: String,
        var host_id: String,
        var fingerprint: String,
        issued_unix: UInt64,
        expires_unix: UInt64,
        var reason: String,
    ):
        self.serial = serial
        self.operator = operator^
        self.host_id = host_id^
        self.fingerprint = fingerprint^
        self.issued_unix = issued_unix
        self.expires_unix = expires_unix
        self.reason = reason^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.serial == other.serial
            and self.operator == other.operator
            and self.host_id == other.host_id
            and self.fingerprint == other.fingerprint
            and self.issued_unix == other.issued_unix
            and self.expires_unix == other.expires_unix
            and self.reason == other.reason
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.serial, " ", self.operator, " ", self.host_id, " ", self.fingerprint)


struct Row(Copyable, Equatable, Movable, Writable):
    """A row of the audit chain."""

    var line: Line
    var prev_hash: List[UInt8]
    var hash: List[UInt8]

    def __init__(out self, var line: Line, var prev_hash: List[UInt8], var hash: List[UInt8]):
        self.line = line^
        self.prev_hash = prev_hash^
        self.hash = hash^

    def __eq__(self, other: Self) -> Bool:
        return self.line == other.line and self.prev_hash == other.prev_hash and self.hash == other.hash

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.line)


struct Revoked(Copyable, Movable):
    """A revocation's row: the serial and who revoked it."""

    var serial: UInt64
    var by: String

    def __init__(out self, serial: UInt64, var by: String):
        self.serial = serial
        self.by = by^


struct _State(Movable):
    var now: UInt64
    var serial: UInt64
    var certs: List[Cert]
    var revoked: List[Revoked]
    var audit: List[Row]
    var refuse: Int
    """Writes still to refuse."""

    def __init__(out self, now: UInt64):
        self.now = now
        self.serial = 0
        self.certs = List[Cert]()
        self.revoked = List[Revoked]()
        self.audit = List[Row]()
        self.refuse = 0

    def write(mut self) raises LedgerError:
        """Takes one write: refused while `refuse` is not used up."""
        if self.refuse > 0:
            self.refuse -= 1
            raise LedgerError.unwritten(String(_DOWN))

    def append(mut self, var line: Line):
        var prev = genesis()
        if len(self.audit) > 0:
            prev = self.audit[len(self.audit) - 1].hash.copy()
        var hash = chain_hash(prev, line)
        self.audit.append(Row(line^, prev^, hash^))

    def is_revoked(self, serial: UInt64) -> Bool:
        for i in range(len(self.revoked)):
            if self.revoked[i].serial == serial:
                return True
        return False


def _saturating_add(a: UInt64, b: UInt64) -> UInt64:
    if a > UInt64.max - b:
        return UInt64.max
    return a + b


struct MemoryLedger(Copyable, Ledger, Movable):
    """The memory ledger: a clock a test sets and the rows. Copies share one state."""

    var _state: ArcPointer[_State]

    def __init__(out self, now: UInt64):
        """An empty ledger whose clock reads `now`."""
        self._state = ArcPointer[_State](_State(now))

    @staticmethod
    def at(now: UInt64) -> MemoryLedger:
        return MemoryLedger(now)

    def set_clock(self, now: UInt64):
        self._state[].now = now

    def now(self) -> UInt64:
        """What the clock reads."""
        return self._state[].now

    def refuse_next(self, n: Int):
        """Refuses the next `n` writes, as a database that is down does (a read of the revoked serials counts as one)."""
        self._state[].refuse = n

    def certs(self) -> List[Cert]:
        """The certificates by serial."""
        return self._state[].certs.copy()

    def revoked(self) -> List[Revoked]:
        """The serials revoked, in the order of their serials, with who revoked each."""
        var out = List[Revoked]()
        for i in range(len(self._state[].certs)):
            var serial = self._state[].certs[i].serial
            for j in range(len(self._state[].revoked)):
                if self._state[].revoked[j].serial == serial:
                    out.append(Revoked(serial, self._state[].revoked[j].by.copy()))
        return out^

    def audit(self) -> List[Row]:
        """The audit rows in order."""
        return self._state[].audit.copy()

    def append_line(self, var line: Line) raises LedgerError:
        """Appends `line` to the chain as one write: refused as any write is, and then nothing is appended."""
        var lines = List[Line]()
        lines.append(line^)
        self.append_lines(lines^)

    def append_lines(self, var lines: List[Line]) raises LedgerError:
        """Appends `lines` to the chain as one write."""
        self._state[].write()
        for i in range(len(lines)):
            self._state[].append(lines[i].copy())

    def expire(self, serial: UInt64):
        """Makes the certificate `serial` one second older: its `expires_unix` is one less (a test's way to a certificate past its
        `valid_before`)."""
        for i in range(len(self._state[].certs)):
            if self._state[].certs[i].serial == serial:
                self._state[].certs[i].expires_unix -= 1

    def issue(self, issue: Issue) raises LedgerError -> Issued:
        var now = self._state[].now
        self._state[].write()
        self._state[].serial += 1
        var serial = self._state[].serial
        var expires = _saturating_add(now, issue.ttl_secs)
        self._state[].certs.append(
            Cert(
                serial,
                issue.operator.copy(),
                issue.host_id.copy(),
                issue.fingerprint.copy(),
                now,
                expires,
                issue.reason.copy(),
            )
        )
        self._state[].append(signed_line(now, serial, issue, expires))
        return Issued(serial, now)

    def revoke(self, by: String, target: Revocation) raises LedgerError -> UInt64:
        var now = self._state[].now
        self._state[].write()
        var named = List[UInt64]()
        var expiries = List[UInt64]()
        for i in range(len(self._state[].certs)):
            ref cert = self._state[].certs[i]
            var matches = cert.serial == target.serial if target.by_serial else cert.operator == target.operator
            if matches:
                named.append(cert.serial)
                expiries.append(cert.expires_unix)
        if len(named) == 0:
            raise LedgerError.unknown_cert()
        var revoked = UInt64(0)
        for i in range(len(named)):
            if _saturating_add(expiries[i], 1) > now and not self._state[].is_revoked(named[i]):
                self._state[].revoked.append(Revoked(named[i], by.copy()))
                revoked += 1
        self._state[].append(revoke_line(now, by, target, revoked))
        return revoked

    def denied(self, by: String, host_id: String, why: String) raises LedgerError:
        var now = self._state[].now
        self._state[].write()
        self._state[].append(denied_line(now, by, host_id, why))

    def revoked_serials(self, host_id: String) raises LedgerError -> List[UInt64]:
        var now = self._state[].now
        if self._state[].refuse > 0:
            self._state[].refuse -= 1
            raise LedgerError.unread(String(_DOWN))
        var out = List[UInt64]()
        for i in range(len(self._state[].certs)):
            ref cert = self._state[].certs[i]
            if (
                cert.host_id == host_id
                and _saturating_add(cert.expires_unix, 1) > now
                and self._state[].is_revoked(cert.serial)
            ):
                out.append(cert.serial)
        return out^
