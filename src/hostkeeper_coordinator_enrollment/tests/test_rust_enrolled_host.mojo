# =============================================================================
# test_rust_enrolled_host.mojo -- a host the Rust coordinator enrolled renews against the Mojo one, and the Mojo one writes the
# rows the Rust one does.
# =============================================================================
#
# The Mojo side of crates/hostkeeper-coordinator/tests/fixtures/enrollment_rows (rows.sql, the golden; host.key and host-csr.der,
# the host's key and its request; its README says how each was made) and of the Rust tests of
# crates/hostkeeper-coordinator/src/store/postgres/tests/enrollment_golden.rs:
#
# - `the_enrollment_rows_are_what_the_rust_coordinator_writes` is ported as
#   `test_the_mojo_coordinator_writes_the_rows_the_rust_one_does`: the same sequence (Enroll for machine `machine-1` with the
#   fixture CSR, Approve as host `web-1` with role `web`, service `api`, approver `alice` and reason `new rack`, a Poll signed
#   with the fixture key) on a fresh migrated database, dumped by the same queries (`dump_queries`, the texts of the Rust test's
#   `DUMP`), equal to the golden. An ECDSA signature is random, so the value of the issued row's certificate is masked on both
#   sides (`_masked`).
# - `the_golden_certificate_is_the_rust_cas_for_the_host_key` is checked here on the Mojo CA: the certificate read from the loaded
#   golden verifies under the CA fixture, certifies the fixture key and names `web-1` (the first part of the renewal test).
# - `the_golden_rows_renew_in_the_rust_coordinator` is the Rust twin of
#   `test_a_host_enrolled_by_the_rust_coordinator_renews_against_the_mojo_one`; no Rust test of that file is left unported.
#
# Differences from the Rust tests: the clock of the enrollment is a `SettableClock` set to the time of the test, the poll nonce comes
# from the rig's fixed random source, and a mismatch raises an error that holds the whole dump (no regeneration).
# =============================================================================

from std.pathlib import Path
from std.testing import assert_equal, assert_true

from crypto.cert import x509_parse_certificate

from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.testing import HostKey, NOW
from hostkeeper_oidc.testing import SettableClock as OidcClock
from hostkeeper_proto.agent import PollRequest, PollState, RenewRequest
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator_enrollment.approve import approve
from hostkeeper_coordinator_enrollment.testing import Rig, approval, enroll_request, signed_poll
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.pg_records import PgRecords
from hostkeeper_coordinator_store.postgres import Postgres, open_store
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount

comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime ROWS = "fixtures/enrollment_rows/"
comptime MASK = "'<certificate>');"
comptime NOT_REFUSED = -1
comptime FAILED_PRECONDITION = 9


def dump_queries() -> List[String]:
    """The dump, one query for each table, each row one statement: the texts of the Rust test's `DUMP`."""
    var out = List[String]()
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO enrollment_requests (request_id, state, expired_unix, "
            "expired_after_secs, posted_unix, round, serial, renewal_of, image, csr_der, spki_der, "
            "mac_nonce_presented, machine_id, dmi_serial, dmi_product_uuid, addresses, mac_serial, "
            "mac_platform_uuid, bmc_mac, approved_host_id, approved_role, approved_services, approved_replace, "
            "approver, approved_unix, approved_reason, approved_mac_nonce) VALUES (%L, %L, %L, %L, %L, %L, %L, "
            "%L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L);', request_id, "
            "state, expired_unix, expired_after_secs, posted_unix, round, serial, renewal_of, image, csr_der, "
            "spki_der, mac_nonce_presented, machine_id, dmi_serial, dmi_product_uuid, addresses, mac_serial, "
            "mac_platform_uuid, bmc_mac, approved_host_id, approved_role, approved_services, approved_replace, "
            "approver, approved_unix, approved_reason, approved_mac_nonce) AS s FROM enrollment_requests) AS q "
            "ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO enrollment_issued (request_id, round, serial, host_id, "
            "not_after, certificate_der) VALUES (%L, %L, %L, %L, %L, %L);', request_id, round, serial, host_id, "
            "not_after, certificate_der) AS s FROM enrollment_issued) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO enrollment_hosts (host_id, key_hash, machine_id, role, "
            "services, duplicate, first_heartbeat_unix) VALUES (%L, %L, %L, %L, %L, %L, %L);', host_id, "
            "key_hash, machine_id, role, services, duplicate, first_heartbeat_unix) AS s FROM enrollment_hosts) "
            "AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO enrollment_host_running (host_id, running) VALUES (%L, "
            "%L);', host_id, running) AS s FROM enrollment_host_running) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO enrollment_deny (host_id, state, cleared_by) VALUES (%L, "
            "%L, %L);', host_id, state, cleared_by) AS s FROM enrollment_deny) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('UPDATE enrollment_serial SET next = %L WHERE singleton;', next) AS s "
            "FROM enrollment_serial) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    out.append(
        String(
            "SELECT s FROM (SELECT format('INSERT INTO mac_nonces (nonce_sha256, serial, issued_unix, "
            "consumed_by, request_id) VALUES (%L, %L, %L, %L, %L);', nonce_sha256, serial, issued_unix, "
            "consumed_by, request_id) AS s FROM mac_nonces) AS q ORDER BY s COLLATE ucs_basic"
        )
    )
    return out^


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
    """The database `tpl` with every migration applied, which each test's database copies."""
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _copy(server: TestServer, db: String) raises:
    """A database `db` of its own, a copy of the template, whose search path is the store's schema."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _store(server: TestServer, db: String) raises -> Postgres[OidcClock]:
    var started = open_store(_dsn(server, db), _options(), "enrollment-golden", AT, OidcClock(SPENT_NOW))
    return started.store.copy()


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _golden() raises -> String:
    return Path(String(ROWS) + "rows.sql").read_text()


def _host_key() raises -> HostKey:
    return HostKey.from_pkcs8(Span(_read(String(ROWS) + "host.key")))


def _masked(text: String) -> String:
    """`text`, a dump, with the value of the issued row's certificate (its last column) replaced by `MASK`."""
    var out = String()
    for line in text.split("\n"):
        var row = String(line)
        if row.byte_length() == 0:
            continue
        if row.startswith("INSERT INTO enrollment_issued "):
            var at = row.rfind(", '").or_else(-1)
            row = String(row[byte=: at + 2]) + MASK
        out += row + "\n"
    return out^


def _dump(server: TestServer, db: String) raises -> String:
    """What the enrollment tables hold, as the SQL that puts it back."""
    var text = String()
    for query in dump_queries():
        for row in server.column(db, query):
            text += row + "\n"
    return text^


def _digit(c: UInt8) -> UInt8:
    if c >= 97:
        return c - 87
    return c - 48


def _unhex(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var bytes = text.as_bytes()
    var i = 0
    while i + 1 < len(bytes):
        out.append(_digit(bytes[i]) * 16 + _digit(bytes[i + 1]))
        i += 2
    return out^


def _golden_certificate(server: TestServer, db: String) raises -> List[UInt8]:
    """The certificate of the loaded golden, read from its `enrollment_issued` row."""
    var rows = server.column(db, "SELECT encode(certificate_der, 'hex') FROM enrollment_issued")
    assert_equal(len(rows), 1, "the golden issued one certificate")
    return _unhex(rows[0])


def _counter(server: TestServer, db: String) raises -> UInt64:
    var rows = server.column(db, "SELECT next FROM enrollment_serial")
    assert_equal(len(rows), 1)
    return UInt64(Int(rows[0]))


def _serial_of(der: List[UInt8]) raises -> UInt64:
    var serial = x509_parse_certificate(Span(der)).serial_number.copy()
    var n = UInt64(0)
    for b in serial:
        n = n * 256 + UInt64(b)
    return n


comptime _Over = PgRecords[OidcClock]


def _refused_code(mut rig: Rig[_Over], peer: List[UInt8], csr: List[UInt8]) -> Int:
    """The gRPC code of the refusal of a renewal with `peer` and `csr`; `NOT_REFUSED` when it was granted."""
    try:
        _ = rig.enrollment.renew(Span(peer), RenewRequest(csr.copy()))
        return NOT_REFUSED
    except e:
        return e.code()


def _sequence(mut rig: Rig[_Over], key: HostKey) raises -> List[UInt8]:
    """The fixed sequence: Enroll with the fixture CSR, Approve as `web-1`, a signed Poll. The certificate it issued."""
    var request = enroll_request(key, "machine-1")
    request.csr_der = _read(String(ROWS) + "host-csr.der")
    var enrolled = rig.enrollment.enroll(request^)
    assert_equal(enrolled.request_id, key.key_hash().to_hex())
    var input = approval(key, "web-1")
    input.role = "web"
    input.services = List[String]()
    input.services.append("api")
    input.replace = False
    input.reason = "new rack"
    input.host_group = ""
    input.approver = "alice"
    _ = approve(rig.enrollment, input, Optional[HostGroups](), "alice")
    var id = key.key_hash()
    var challenge = rig.enrollment.poll(PollRequest(id.to_hex(), List[UInt8](), List[UInt8]()))
    var issued = rig.enrollment.poll(signed_poll(key, id, Span(challenge.nonce)))
    assert_equal(issued.state.value, PollState.POLL_STATE_ISSUED)
    return issued.certificate_der.copy()


def _is_web_1_with_key(mut rig: Rig[_Over], der: List[UInt8], key: HostKey, what: String) raises:
    """`der` is a certificate of the rig's CA for host `web-1` and the key `key`."""
    var read = rig.enrollment.ca.bundle().host_certificate(Span(der))
    assert_true(Bool(read), what + ": the CA did not sign it")
    assert_equal(read.value().host_id.as_str(), "web-1", what)
    assert_true(read.value().key == P256Key.from_spki(Span(key.spki())), what + ": another key")


# Proves: the rows the Rust coordinator wrote for one enrolled host (the golden) load into a migrated database and dump as the
# golden; the Mojo Enrollment over PgRecords, with the CA fixture at a time inside the certificate's validity, reads the certificate
# of the loaded `enrollment_issued` row as the CA's own, for `web-1` and the fixture key, and renews the host: Renew with that
# certificate as the peer and the fixture CSR gives a new certificate for `web-1`, the same key, verifying under the CA, whose
# serial is the one the loaded `enrollment_serial` counter held, which moves on by one; a CSR of another key is refused with the
# code of `renewal_not_allowed` (9) and takes no serial.
# Catches: a reader of the Mojo coordinator that misreads a row the Rust coordinator wrote (a column read as another type, a host
# row, a state number or the counter), so that a host enrolled before the move to the Mojo coordinator cannot renew; a renewal that
# does not take its serial from the counter, or one granted for a key the host does not hold.
def test_a_host_enrolled_by_the_rust_coordinator_renews_against_the_mojo_one(server: TestServer) raises:
    var db = String("rust_enrolled")
    _copy(server, db)
    var golden = _golden()
    server.execute(db, golden)
    assert_true(_masked(_dump(server, db)) == _masked(golden), "the loaded rows dump as the golden")
    var old = _golden_certificate(server, db)
    var key = _host_key()
    var csr = _read(String(ROWS) + "host-csr.der")

    var store = _store(server, db)
    var rig = Rig[_Over].over(PgRecords.over(store), NOW + 3600)
    _is_web_1_with_key(rig, old, key, "the golden's certificate")
    var before = _counter(server, db)
    assert_equal(before, _serial_of(old) + 1, "the counter is past the golden certificate's serial")

    var renewed = rig.enrollment.renew(Span(old), RenewRequest(csr.copy()))
    _is_web_1_with_key(rig, renewed.certificate_der, key, "the renewed certificate")
    assert_equal(_serial_of(renewed.certificate_der), before)
    assert_equal(_counter(server, db), before + 1)
    assert_true(renewed.certificate_der != old, "the renewal is a new certificate")

    var other = HostKey.new()
    assert_equal(_refused_code(rig, old, other.pending_csr()), FAILED_PRECONDITION)
    assert_equal(_counter(server, db), before + 1, "a refused renewal takes no serial")
    store.stop()


# Proves: the fixed sequence (Enroll with the fixture CSR, Approve as `web-1`, a signed Poll) on a fresh database through the Mojo
# Enrollment over PgRecords leaves the rows of the golden the Rust coordinator wrote, but for the certificate's bytes (random per
# signing), masked on both sides; and the certificate it issued is the CA's for `web-1` and the fixture key.
# Catches: a column, state, serial or counter the Mojo coordinator writes differently from the Rust one for the same enrollment (a
# request row the Rust coordinator would read otherwise, a host row, the next serial), which a round trip through the Mojo store
# alone would never show.
def test_the_mojo_coordinator_writes_the_rows_the_rust_one_does(server: TestServer) raises:
    var db = String("mojo_enrolls")
    _copy(server, db)
    var key = _host_key()
    var store = _store(server, db)
    var rig = Rig[_Over].over(PgRecords.over(store), NOW)
    var certificate = _sequence(rig, key)
    _is_web_1_with_key(rig, certificate, key, "the issued certificate")
    store.stop()
    var got = _masked(_dump(server, db))
    var golden = _masked(_golden())
    if got != golden:
        raise Error(
            "rows.sql is not what the Mojo coordinator writes.\ngolden:\n"
            + golden
            + "\nwritten (certificate masked):\n"
            + got
        )


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_host_enrolled_by_the_rust_coordinator_renews_against_the_mojo_one(server)
    test_the_mojo_coordinator_writes_the_rows_the_rust_one_does(server)
    server.stop()
