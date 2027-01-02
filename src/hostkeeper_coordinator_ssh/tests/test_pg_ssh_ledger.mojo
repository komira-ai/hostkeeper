# =============================================================================
# test_pg_ssh_ledger.mojo -- the SSH ledger over the coordinator's Postgres (ssh_ledger_pg), under the ledgers' conformance suite.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/ssh.rs, each test under its Rust name, on a database of its own (a copy of
# the migrated template, as the store package's Postgres tests make it) read back with a session beside the store:
# - a_signing_is_a_certificate_row_and_an_audit_row_at_the_servers_time
# - a_signing_made_with_an_api_token_names_the_token_in_its_audit_row
# - the_audit_rows_are_a_hash_chain_across_every_kind_of_line
# - a_certificate_whose_audit_row_cannot_be_written_is_not_recorded
# - a_revocation_counts_the_certificates_it_newly_revokes
# - a_write_the_database_refuses_is_unwritten_and_changes_nothing
# - the_revoked_serials_of_a_host_are_its_own_unexpired_revoked_certificates
# - a_revoked_serial_is_listed_through_the_second_its_certificate_expires
# - a_read_the_database_refuses_is_unread
# And the conformance suite of ssh_ledger_conformance on Postgres: each case of it, alone, on a database of its own
# (`the_ledger_conformance_cases_pass_on_postgres`).
# Not ported: none. The reasons after `Unwritten` and `Unread` are the database's words, held by kind. A NULL subject reads as the
# empty string (the test server's `column`), so a line with no subject reads as one with an empty subject, which the chain hashes alike.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount

from encoding import hex_decode

from hostkeeper_coordinator_ssh.ssh_ledger import Issue, Issued, Ledger, LedgerError, Line, Revocation, chain_hash, genesis
from hostkeeper_coordinator_ssh.ssh_ledger_conformance import (
    LedgerProbe,
    case_a_ledger_that_cannot_write_records_nothing,
    case_a_refusal_is_a_line_of_the_chain,
    case_a_revoke_counts_what_is_newly_revoked_and_says_so,
    case_issue_records_the_certificate_and_chains_its_line,
    case_the_revoked_serials_are_the_unexpired_ones_of_the_host,
    issue_of,
    verify_chain,
)
from hostkeeper_coordinator_ssh.ssh_ledger_any import AnyLedger
from hostkeeper_coordinator_ssh.ssh_ledger_memory import Row
from hostkeeper_coordinator_ssh.ssh_ledger_pg import PgLedger

comptime AT: UInt64 = 1_900_000_000


def _dsn(server: TestServer, db: String) raises -> Dsn:
    return Dsn.parse(
        "host=127.0.0.1 port="
        + String(Int(server.port))
        + " user="
        + String(USER)
        + " password="
        + String(PASSWORD)
        + " dbname="
        + db
        + " sslmode=disable application_name="
        + db
    )


def _options() -> Options:
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


struct Rig(Copyable, LedgerProbe, Movable):
    """A database of its own, the store opened on it, and the ledger over the store."""

    var server: ArcPointer[TestServer]
    var db: String
    var store: Postgres[SettableClock]
    var ledger: PgLedger
    var through_any: Bool

    def __init__(out self, server: ArcPointer[TestServer], db: String, through_any: Bool) raises:
        server[].execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
        self.server = server
        self.db = db.copy()
        var started = open_store(_dsn(server[], db), _options(), "coordinator", AT, SettableClock(150))
        self.store = started.store.copy()
        self.ledger = PgLedger.over(self.store)
        self.through_any = through_any

    def run(self, sql: String) raises:
        self.server[].execute(self.db, sql)

    def column(self, sql: String) raises -> List[String]:
        return self.server[].column(self.db, sql)

    def issue(self, issue: Issue) raises LedgerError -> Issued:
        if self.through_any:
            return AnyLedger(self.ledger.copy()).issue(issue)
        return self.ledger.issue(issue)

    def revoke(self, by: String, target: Revocation) raises LedgerError -> UInt64:
        if self.through_any:
            return AnyLedger(self.ledger.copy()).revoke(by, target)
        return self.ledger.revoke(by, target)

    def denied(self, by: String, host_id: String, why: String) raises LedgerError:
        if self.through_any:
            AnyLedger(self.ledger.copy()).denied(by, host_id, why)
            return
        self.ledger.denied(by, host_id, why)

    def revoked_serials(self, host_id: String) raises LedgerError -> List[UInt64]:
        if self.through_any:
            return AnyLedger(self.ledger.copy()).revoked_serials(host_id)
        return self.ledger.revoked_serials(host_id)

    def audit(self) raises LedgerError -> List[Row]:
        try:
            return self.rows()
        except e:
            raise LedgerError.unread(String(e))

    def rows(self) raises -> List[Row]:
        """Every row of `ssh_audit`, in order."""
        var order = " FROM hostkeeper.ssh_audit ORDER BY seq"
        var at = self.column("SELECT at_unix" + order)
        var by = self.column("SELECT by_name" + order)
        var action = self.column("SELECT action" + order)
        var subject = self.column("SELECT coalesce(subject, '')" + order)
        var detail = self.column("SELECT detail" + order)
        var prev = self.column("SELECT encode(prev_hash, 'hex')" + order)
        var hash = self.column("SELECT encode(hash, 'hex')" + order)
        var out = List[Row]()
        for i in range(len(at)):
            out.append(
                Row(
                    Line(UInt64(Int(at[i])), by[i].copy(), action[i].copy(), Optional[String](subject[i].copy()), detail[i].copy()),
                    hex_decode(prev[i]),
                    hex_decode(hash[i]),
                )
            )
        return out^

    def revoked_at(self, host_id: String, at: UInt64) raises LedgerError -> List[UInt64]:
        return self.ledger.revoked_serials_at(host_id, Optional[UInt64](at))

    def break_it(self):
        try:
            self.run(
                "ALTER TABLE hostkeeper.ssh_audit RENAME TO ssh_audit_away; "
                "ALTER TABLE hostkeeper.ssh_revocation RENAME TO ssh_revocation_away"
            )
        except:
            pass

    def mend(self):
        try:
            self.run(
                "ALTER TABLE hostkeeper.ssh_audit_away RENAME TO ssh_audit; "
                "ALTER TABLE hostkeeper.ssh_revocation_away RENAME TO ssh_revocation"
            )
        except:
            pass


def _count(rig: Rig, table: String) raises -> Int:
    return Int(rig.column("SELECT count(*) FROM hostkeeper." + table)[0])


def _issue(operator: String, host: String, ttl: UInt64, token: Optional[String]) -> Issue:
    return Issue(operator.copy(), token.copy(), host.copy(), String("SHA256:abc"), ttl, String('to look at "a log"'))


# Proves: signing records one `ssh_cert` row, whose serial is the sequence's next number, whose times are the server's (issued at its
# clock, expiring `ttl` seconds after), and one `ssh_audit` row `ssh_cert_signed` for the host with the serial, the key's fingerprint
# and the reason (its quotes escaped) in the detail; two signings give serials 1 and 2.
# Catches: a certificate without its audit row, a serial that repeats, and a time taken from the coordinator's clock instead of the
# database's.
def test_a_signing_is_a_certificate_row_and_an_audit_row_at_the_servers_time(server: ArcPointer[TestServer]) raises:
    var rig = Rig(server, "ssh_one", False)
    var first = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]()))
    var second = rig.ledger.issue(_issue("alice", "node-08", 60, Optional[String]()))
    assert_equal(first.serial, 1)
    assert_equal(second.serial, 2)
    assert_true(second.issued_unix >= first.issued_unix)
    var certs = rig.column(
        "SELECT serial || '|' || operator || '|' || host_id || '|' || key_fingerprint || '|' || (expires_unix - issued_unix) || '|'"
        " || reason FROM hostkeeper.ssh_cert ORDER BY serial"
    )
    assert_equal(len(certs), 2)
    assert_equal(certs[0], '1|alice|node-07|SHA256:abc|3600|to look at "a log"')
    assert_equal(certs[1], '2|alice|node-08|SHA256:abc|60|to look at "a log"')
    var lines = rig.rows()
    assert_equal(len(lines), 2)
    assert_equal(lines[0].line.action, "ssh_cert_signed")
    assert_equal(lines[0].line.by, "alice")
    assert_equal(lines[0].line.subject.value(), "node-07")
    assert_equal(lines[0].line.at_unix, first.issued_unix)
    assert_equal(
        lines[0].line.detail,
        '{"serial":1,"key_fingerprint":"SHA256:abc","expires_unix":'
        + String(first.issued_unix + 3600)
        + ',"reason":"to look at \\"a log\\""}',
    )


# Proves: a signing asked by an operator calling with an API token is recorded by the operator (the token's owner) with the token
# named last in the audit row's detail, the row chained like any other; a signing with none has no `api_token` key.
# Catches: a database ledger that drops the token the in-memory one keeps, so the live store's SSH audit cannot say which of a
# person's tokens asked for a certificate.
def test_a_signing_made_with_an_api_token_names_the_token_in_its_audit_row(server: ArcPointer[TestServer]) raises:
    var rig = Rig(server, "ssh_token", False)
    var first = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]("alice-bot")))
    _ = rig.ledger.issue(_issue("alice", "node-08", 60, Optional[String]()))
    var lines = rig.rows()
    assert_equal(len(lines), 2)
    assert_equal(lines[0].line.by, "alice")
    assert_equal(lines[0].line.action, "ssh_cert_signed")
    assert_equal(
        lines[0].line.detail,
        '{"serial":1,"key_fingerprint":"SHA256:abc","expires_unix":'
        + String(first.issued_unix + 3600)
        + ',"reason":"to look at \\"a log\\"","api_token":"alice-bot"}',
    )
    assert_true("api_token" not in lines[1].line.detail)
    assert_equal(lines[0].hash, chain_hash(genesis(), lines[0].line))


# Proves: each audit row holds the hash of the row before it (the first, 32 zero bytes) and its own hash by `chain_hash` over its
# content, across signings, a revocation and a refusal's line, so a deleted or edited row would break the chain after it.
# Catches: a chain that restarts, a row hashed without the one before, and a hash taken of different content than the row holds.
def test_the_audit_rows_are_a_hash_chain_across_every_kind_of_line(server: ArcPointer[TestServer]) raises:
    var rig = Rig(server, "ssh_chain", False)
    _ = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]()))
    rig.ledger.denied("bob", "node-07", "not_permitted")
    _ = rig.ledger.revoke("alice", Revocation.of_operator("alice"))
    var rows = rig.rows()
    assert_equal(len(rows), 3)
    assert_equal(rows[0].line.action, "ssh_cert_signed")
    assert_equal(rows[1].line.action, "ssh_denied")
    assert_equal(rows[2].line.action, "ssh_revoke")
    verify_chain(rows)
    assert_equal(rows[1].line.detail, '{"why":"not_permitted"}')
    assert_equal(rows[2].line.subject.value(), "alice")
    assert_equal(rows[2].line.detail, '{"operator":"alice","revoked":1}')


# Proves: when the audit row cannot be written the certificate row is not there either: the write is one transaction, and the call
# says the ledger could not be written.
# Catches: a certificate that exists without the line that says it was signed.
def test_a_certificate_whose_audit_row_cannot_be_written_is_not_recorded(server: ArcPointer[TestServer]) raises:
    var rig = Rig(server, "ssh_atomic", False)
    rig.run("ALTER TABLE hostkeeper.ssh_audit RENAME TO ssh_audit_away")
    var refused = False
    try:
        _ = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]()))
    except why:
        refused = why.kind == LedgerError.UNWRITTEN
    assert_true(refused)
    assert_equal(_count(rig, "ssh_cert"), 0)
    rig.run("ALTER TABLE hostkeeper.ssh_audit_away RENAME TO ssh_audit")
    var again = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]()))
    assert_equal(_count(rig, "ssh_cert"), 1)
    assert_true(again.serial >= 1)


# Proves: revoking an operator revokes each certificate of theirs that has not expired and was not revoked, and says how many; again
# it revokes none; one serial revokes that certificate; an expired certificate is not revoked (it is no longer good); a serial or an
# operator no certificate was made for is `UNKNOWN_CERT` and writes no line.
# Catches: a revocation that counts a certificate twice, revokes another operator's, or writes a line for a call that changed nothing.
def test_a_revocation_counts_the_certificates_it_newly_revokes(server: ArcPointer[TestServer]) raises:
    var rig = Rig(server, "ssh_revoke", False)
    var a = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]()))
    var b = rig.ledger.issue(_issue("alice", "node-08", 3600, Optional[String]()))
    var expired = rig.ledger.issue(_issue("alice", "node-09", 0, Optional[String]()))
    rig.run("UPDATE hostkeeper.ssh_cert SET expires_unix = expires_unix - 1 WHERE serial = " + String(expired.serial))
    var other = rig.ledger.issue(_issue("bob", "node-07", 3600, Optional[String]()))
    assert_equal(rig.ledger.revoke("carol", Revocation.of_serial(a.serial)), 1)
    assert_equal(rig.ledger.revoke("carol", Revocation.of_operator("alice")), 1)
    assert_equal(rig.ledger.revoke("carol", Revocation.of_operator("alice")), 0)
    assert_equal(rig.ledger.revoke("carol", Revocation.of_serial(expired.serial)), 0)
    var revoked = rig.column("SELECT serial || '|' || by_name FROM hostkeeper.ssh_revocation ORDER BY serial")
    assert_equal(len(revoked), 2)
    assert_equal(revoked[0], String(a.serial) + "|carol")
    assert_equal(revoked[1], String(b.serial) + "|carol")
    for i in range(len(revoked)):
        assert_true(not revoked[i].startswith(String(other.serial) + "|"))
    var before = len(rig.rows())
    var unknown = 0
    try:
        _ = rig.ledger.revoke("carol", Revocation.of_serial(999))
    except why:
        if why.kind == LedgerError.UNKNOWN_CERT:
            unknown += 1
    try:
        _ = rig.ledger.revoke("carol", Revocation.of_operator("nobody"))
    except why:
        if why.kind == LedgerError.UNKNOWN_CERT:
            unknown += 1
    assert_equal(unknown, 2)
    assert_equal(len(rig.rows()), before)


# Proves: a write the database refuses is `UNWRITTEN` for a refusal's line and for a revocation alike, and the revocation leaves no
# row behind: its write is one transaction with its line.
# Catches: a call that reports success for a write the database did not take, and a revocation that stays when its audit line failed.
def test_a_write_the_database_refuses_is_unwritten_and_changes_nothing(server: ArcPointer[TestServer]) raises:
    var rig = Rig(server, "ssh_refused", False)
    var signed = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]()))
    rig.run("DROP TABLE hostkeeper.ssh_audit")
    var kinds = List[UInt8]()
    try:
        rig.ledger.denied("bob", "node-07", "not_permitted")
    except why:
        kinds.append(why.kind)
    try:
        _ = rig.ledger.revoke("bob", Revocation.of_serial(signed.serial))
    except why:
        kinds.append(why.kind)
    assert_equal(len(kinds), 2)
    assert_equal(kinds[0], LedgerError.UNWRITTEN)
    assert_equal(kinds[1], LedgerError.UNWRITTEN)
    assert_equal(_count(rig, "ssh_revocation"), 0)


# Proves: the revoked serials of a host are those of its own revoked certificates that have not expired by the server's clock,
# ascending: another host's revoked serial, an unrevoked certificate of the host and a revoked certificate that has expired are left
# out.
# Catches: a list that tells a host another host's serials, one that keeps expired serials for ever, and one that lists a certificate
# nobody revoked.
def test_the_revoked_serials_of_a_host_are_its_own_unexpired_revoked_certificates(server: ArcPointer[TestServer]) raises:
    var rig = Rig(server, "ssh_serials", False)
    assert_equal(len(rig.ledger.revoked_serials("node-07")), 0)
    assert_equal(len(AnyLedger(rig.ledger.copy()).revoked_serials("node-07")), 0)
    var own = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]()))
    var kept = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]()))
    var other = rig.ledger.issue(_issue("alice", "node-08", 3600, Optional[String]()))
    var again = rig.ledger.issue(_issue("bob", "node-07", 3600, Optional[String]()))
    var expired = rig.ledger.issue(_issue("alice", "node-07", 0, Optional[String]()))
    rig.run("UPDATE hostkeeper.ssh_cert SET expires_unix = expires_unix - 1 WHERE serial = " + String(expired.serial))
    assert_equal(rig.ledger.revoke("carol", Revocation.of_serial(own.serial)), 1)
    assert_equal(rig.ledger.revoke("carol", Revocation.of_serial(other.serial)), 1)
    assert_equal(rig.ledger.revoke("carol", Revocation.of_operator("bob")), 1)
    rig.run(
        "INSERT INTO hostkeeper.ssh_revocation (serial, by_name, at_unix) VALUES ("
        + String(expired.serial)
        + ", 'carol', 1)"
    )
    var listed = rig.ledger.revoked_serials("node-07")
    assert_equal(len(listed), 2)
    assert_equal(listed[0], own.serial)
    assert_equal(listed[1], again.serial)
    var elsewhere = rig.ledger.revoked_serials("node-08")
    assert_equal(len(elsewhere), 1)
    assert_equal(elsewhere[0], other.serial)
    for i in range(len(listed)):
        assert_true(listed[i] != kept.serial)


# Proves: a revoked certificate is listed through the second `expires_unix` itself, which is still before its `valid_before`
# (`expires_unix + 1`), and not from the next second on.
# Catches: a serial dropped from the revoked list for the one second sshd still accepts the certificate.
def test_a_revoked_serial_is_listed_through_the_second_its_certificate_expires(server: ArcPointer[TestServer]) raises:
    var rig = Rig(server, "ssh_boundary", False)
    var cert = rig.ledger.issue(_issue("alice", "node-07", 3600, Optional[String]()))
    assert_equal(rig.ledger.revoke("carol", Revocation.of_serial(cert.serial)), 1)
    var expires = cert.issued_unix + 3600
    var before = rig.ledger.revoked_serials_at("node-07", Optional[UInt64](expires - 1))
    assert_equal(len(before), 1)
    assert_equal(before[0], cert.serial)
    var through = rig.ledger.revoked_serials_at("node-07", Optional[UInt64](expires))
    assert_equal(len(through), 1)
    assert_equal(through[0], cert.serial)
    assert_equal(len(rig.ledger.revoked_serials_at("node-07", Optional[UInt64](expires + 1))), 0)


# Proves: a ledger the database cannot read answers `UNREAD` with the database's reason, and not an empty list.
# Catches: a read failure taken for "nothing is revoked", which would tell a host to trust a revoked certificate.
def test_a_read_the_database_refuses_is_unread(server: ArcPointer[TestServer]) raises:
    var rig = Rig(server, "ssh_unread", False)
    rig.run("DROP TABLE hostkeeper.ssh_revocation")
    var refused = False
    try:
        _ = rig.ledger.revoked_serials("node-07")
    except why:
        refused = why.kind == LedgerError.UNREAD
    assert_true(refused)


# Proves: the cases of the conformance suite the memory ledger passes, each on a database of its own, pass on Postgres, directly and
# behind `AnyLedger`.
# Catches: a difference between the two ledgers that the Rust tests of each did not state in the same words.
def test_the_ledger_conformance_cases_pass_on_postgres(server: ArcPointer[TestServer]) raises:
    for through in range(2):
        var suffix = String(through)
        case_issue_records_the_certificate_and_chains_its_line(Rig(server, "conf_issue" + suffix, through == 1))
        case_a_revoke_counts_what_is_newly_revoked_and_says_so(Rig(server, "conf_revoke" + suffix, through == 1))
        case_a_refusal_is_a_line_of_the_chain(Rig(server, "conf_denied" + suffix, through == 1))
        case_the_revoked_serials_are_the_unexpired_ones_of_the_host(Rig(server, "conf_serials" + suffix, through == 1))
        case_a_ledger_that_cannot_write_records_nothing(Rig(server, "conf_down" + suffix, through == 1))


def main() raises:
    var server = ArcPointer[TestServer](TestServer.start())
    _template(server[])
    test_a_signing_is_a_certificate_row_and_an_audit_row_at_the_servers_time(server)
    test_a_signing_made_with_an_api_token_names_the_token_in_its_audit_row(server)
    test_the_audit_rows_are_a_hash_chain_across_every_kind_of_line(server)
    test_a_certificate_whose_audit_row_cannot_be_written_is_not_recorded(server)
    test_a_revocation_counts_the_certificates_it_newly_revokes(server)
    test_a_write_the_database_refuses_is_unwritten_and_changes_nothing(server)
    test_the_revoked_serials_of_a_host_are_its_own_unexpired_revoked_certificates(server)
    test_a_revoked_serial_is_listed_through_the_second_its_certificate_expires(server)
    test_a_read_the_database_refuses_is_unread(server)
    test_the_ledger_conformance_cases_pass_on_postgres(server)
    server[].stop()
