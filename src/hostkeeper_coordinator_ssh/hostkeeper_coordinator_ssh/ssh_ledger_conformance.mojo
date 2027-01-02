# =============================================================================
# ssh_ledger_conformance.mojo -- the one suite both ledgers pass.
# =============================================================================
#
# The Rust crate tests its memory ledger and its Postgres ledger with the same cases written twice; here each case is written once over
# `LedgerProbe` (a `Ledger` that also lets the suite read the audit, set the time a read is made at, and break and mend the ledger),
# and the test files of the two ledgers run every case. The suite is for the tests only.
# =============================================================================

from std.testing import assert_equal, assert_true

from hostkeeper_coordinator_ssh.ssh_ledger import (
    Issue,
    Issued,
    Ledger,
    LedgerError,
    Line,
    Revocation,
    chain_hash,
    denied_detail,
    genesis,
)
from hostkeeper_coordinator_ssh.ssh_ledger_any import AnyLedger
from hostkeeper_coordinator_ssh.ssh_ledger_memory import MemoryLedger, Row

comptime AT: UInt64 = 1_800_000_000


trait LedgerProbe(Ledger):
    """A ledger as the suite reads and breaks it."""

    def audit(self) raises LedgerError -> List[Row]:
        """The audit chain, oldest first."""
        ...

    def revoked_at(self, host_id: String, at: UInt64) raises LedgerError -> List[UInt64]:
        """`revoked_serials` as of the unix second `at`."""
        ...

    def break_it(self):
        """Makes every write and every read fail until `mend`."""
        ...

    def mend(self):
        """Ends `break_it`."""
        ...


def issue_of(operator: String, host_id: String, ttl_secs: UInt64) -> Issue:
    return Issue(operator.copy(), Optional[String](), host_id.copy(), String("SHA256:abc"), ttl_secs, String("a reason"))


def verify_chain(rows: List[Row]) raises:
    """Every row's hash is the chain hash of its line after the row before it, the first after the genesis."""
    var prev = genesis()
    for i in range(len(rows)):
        assert_equal(rows[i].prev_hash, prev)
        var want = chain_hash(prev, rows[i].line)
        assert_equal(rows[i].hash, want)
        prev = want^


def case_issue_records_the_certificate_and_chains_its_line[L: LedgerProbe](ledger: L) raises:
    """Proves: an issue gives serials that count up and the database's time, and writes one audit row per certificate, chained."""
    var first = ledger.issue(issue_of("alice", "node-07", 3600))
    var second = ledger.issue(issue_of("alice", "node-08", 60))
    assert_equal(second.serial, first.serial + 1)
    assert_true(first.issued_unix > 0)
    var rows = ledger.audit()
    assert_equal(len(rows), 2)
    verify_chain(rows)
    assert_equal(rows[0].line.by, "alice")
    assert_equal(rows[0].line.action, "ssh_cert_signed")
    assert_equal(rows[0].line.subject.value(), "node-07")
    assert_equal(rows[1].line.subject.value(), "node-08")
    assert_equal(rows[0].line.at_unix, first.issued_unix)


def case_a_revoke_counts_what_is_newly_revoked_and_says_so[L: LedgerProbe](ledger: L) raises:
    """Proves: a revocation by operator or serial counts only the certificates newly revoked, each call writes its audit line, and a
    name no certificate was made for is refused."""
    var a = ledger.issue(issue_of("alice", "node-07", 3600))
    var b = ledger.issue(issue_of("alice", "node-08", 3600))
    var c = ledger.issue(issue_of("bob", "node-07", 3600))
    assert_equal(ledger.revoke("root", Revocation.of_serial(a.serial)), 1)
    assert_equal(ledger.revoke("root", Revocation.of_serial(a.serial)), 0)
    assert_equal(ledger.revoke("root", Revocation.of_operator("alice")), 1)
    assert_equal(ledger.revoke("root", Revocation.of_operator("alice")), 0)
    assert_equal(ledger.revoke("root", Revocation.of_operator("bob")), 1)
    var refused = False
    try:
        _ = ledger.revoke("root", Revocation.of_operator("nobody"))
    except why:
        refused = why.kind == LedgerError.UNKNOWN_CERT
    assert_true(refused)
    refused = False
    try:
        _ = ledger.revoke("root", Revocation.of_serial(c.serial + b.serial + 100))
    except why:
        refused = why.kind == LedgerError.UNKNOWN_CERT
    assert_true(refused)
    var rows = ledger.audit()
    assert_equal(len(rows), 3 + 5)
    verify_chain(rows)
    assert_equal(rows[3].line.action, "ssh_revoke")
    assert_equal(rows[3].line.subject.value(), String(a.serial))
    assert_equal(rows[5].line.subject.value(), "alice")
    assert_equal(rows[5].line.detail, "{\"operator\":\"alice\",\"revoked\":1}")


def case_a_refusal_is_a_line_of_the_chain[L: LedgerProbe](ledger: L) raises:
    """Proves: a denial writes its audit line after the lines before it, with the host, or none for an empty host."""
    ledger.denied("alice", "node-07", "not_permitted")
    ledger.denied("alice", "", "unknown_host")
    var rows = ledger.audit()
    assert_equal(len(rows), 2)
    verify_chain(rows)
    assert_equal(rows[0].line.action, "ssh_denied")
    assert_equal(rows[0].line.detail, denied_detail("not_permitted"))
    assert_equal(rows[0].line.subject.value(), "node-07")
    assert_equal(rows[1].line.subject.value(), "")


def case_the_revoked_serials_are_the_unexpired_ones_of_the_host[L: LedgerProbe](ledger: L) raises:
    """Proves: the list has the revoked certificates of the host alone, ascending, through the second `expires_unix` itself and not
    after it; a certificate not revoked is not in it."""
    var short = ledger.issue(issue_of("alice", "node-07", 60))
    var long = ledger.issue(issue_of("alice", "node-07", 3600))
    var other = ledger.issue(issue_of("alice", "node-08", 3600))
    var kept = ledger.issue(issue_of("alice", "node-07", 3600))
    _ = ledger.revoke("root", Revocation.of_serial(long.serial))
    _ = ledger.revoke("root", Revocation.of_serial(short.serial))
    _ = ledger.revoke("root", Revocation.of_serial(other.serial))
    var at = short.issued_unix
    var both = ledger.revoked_at("node-07", at)
    assert_equal(len(both), 2)
    assert_equal(both[0], short.serial)
    assert_equal(both[1], long.serial)
    assert_equal(len(ledger.revoked_at("node-08", at)), 1)
    assert_equal(len(ledger.revoked_at("node-09", at)), 0)
    var through = ledger.revoked_at("node-07", short.issued_unix + 60)
    assert_equal(len(through), 2)
    var after = ledger.revoked_at("node-07", short.issued_unix + 61)
    assert_equal(len(after), 1)
    assert_equal(after[0], long.serial)
    assert_true(kept.serial > other.serial)


def _issue_kind[L: LedgerProbe](ledger: L) -> UInt8:
    """The kind of the error an issue is refused with."""
    var kind: UInt8 = 255
    try:
        _ = ledger.issue(issue_of("alice", "node-07", 3600))
    except why:
        kind = why.kind
    return kind


def _revoke_kind[L: LedgerProbe](ledger: L, serial: UInt64) -> UInt8:
    var kind: UInt8 = 255
    try:
        _ = ledger.revoke("root", Revocation.of_serial(serial))
    except why:
        kind = why.kind
    return kind


def _denied_kind[L: LedgerProbe](ledger: L) -> UInt8:
    var kind: UInt8 = 255
    try:
        ledger.denied("alice", "node-07", "x")
    except why:
        kind = why.kind
    return kind


def _read_kind[L: LedgerProbe](ledger: L, at: UInt64) -> UInt8:
    var kind: UInt8 = 255
    try:
        _ = ledger.revoked_at("node-07", at)
    except why:
        kind = why.kind
    return kind


def case_a_ledger_that_cannot_write_records_nothing[L: LedgerProbe](ledger: L) raises:
    """Proves: while the ledger is down an issue, a revoke and a denial are refused as `UNWRITTEN` and leave the chain and the
    certificates as they were, and a read is refused as `UNREAD`; after the mend all work again."""
    var first = ledger.issue(issue_of("alice", "node-07", 3600))
    ledger.break_it()
    var kinds = List[UInt8]()
    kinds.append(_issue_kind(ledger))
    kinds.append(_revoke_kind(ledger, first.serial))
    kinds.append(_denied_kind(ledger))
    kinds.append(_read_kind(ledger, first.issued_unix))
    ledger.mend()
    assert_equal(len(kinds), 4)
    assert_equal(kinds[0], LedgerError.UNWRITTEN)
    assert_equal(kinds[1], LedgerError.UNWRITTEN)
    assert_equal(kinds[2], LedgerError.UNWRITTEN)
    assert_equal(kinds[3], LedgerError.UNREAD)
    var rows = ledger.audit()
    assert_equal(len(rows), 1)
    assert_equal(len(ledger.revoked_at("node-07", first.issued_unix)), 0)
    assert_equal(ledger.revoke("root", Revocation.of_serial(first.serial)), 1)
    verify_chain(ledger.audit())


struct MemoryProbe(Copyable, LedgerProbe, Movable):
    """The memory ledger (by itself, or behind `AnyLedger`) as the suite reads and breaks it."""

    var memory: MemoryLedger
    var through_any: Bool

    def __init__(out self, through_any: Bool):
        self.memory = MemoryLedger(AT)
        self.through_any = through_any

    def _ledger(self) -> AnyLedger:
        return AnyLedger(self.memory.copy())

    def issue(self, issue: Issue) raises LedgerError -> Issued:
        if self.through_any:
            return self._ledger().issue(issue)
        return self.memory.issue(issue)

    def revoke(self, by: String, target: Revocation) raises LedgerError -> UInt64:
        if self.through_any:
            return self._ledger().revoke(by, target)
        return self.memory.revoke(by, target)

    def denied(self, by: String, host_id: String, why: String) raises LedgerError:
        if self.through_any:
            self._ledger().denied(by, host_id, why)
            return
        self.memory.denied(by, host_id, why)

    def revoked_serials(self, host_id: String) raises LedgerError -> List[UInt64]:
        if self.through_any:
            return self._ledger().revoked_serials(host_id)
        return self.memory.revoked_serials(host_id)

    def audit(self) raises LedgerError -> List[Row]:
        return self.memory.audit()

    def revoked_at(self, host_id: String, at: UInt64) raises LedgerError -> List[UInt64]:
        var was = self.memory.now()
        self.memory.set_clock(at)
        try:
            var out = self.revoked_serials(host_id)
            self.memory.set_clock(was)
            return out^
        except why:
            self.memory.set_clock(was)
            raise why^

    def break_it(self):
        self.memory.refuse_next(1_000_000)

    def mend(self):
        self.memory.refuse_next(0)
