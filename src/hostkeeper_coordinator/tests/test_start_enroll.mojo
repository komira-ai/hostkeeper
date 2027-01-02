# =============================================================================
# test_start_enroll.mojo -- the production adapters of the start of enrollment over a database: the renewal of the server certificate file (`ServerCertRenewal`) and the
# expiry of the requests no operator approved (`ExpirySweep`).
# =============================================================================
#
# What the adapters do beyond the library functions they call (`keep` of the server file, `expire_requests_in`) is to open the CA from its files, open a store of their
# own over the database and write the file; these tests run each through a tick against a real database and read the result back: the file, the counter of serials,
# the state of the request and the audit the store holds.
#
# Differences from the Rust tests, stated:
#   * The Rust renewal and expiry tests drive `Enrollment` over a store in memory with a clock the test sets; the adapters here read the wall clock, so a certificate that
#     is due is one the test issued from a CA whose clock was set a hundred days back (a certificate of 90 days that ended ten days ago), and a request that is over its
#     TTL is one posted at a time two TTLs back. No test waits and none asserts a time.
# =============================================================================

from std.testing import assert_equal, assert_true

from crypto.cert import x509_parse_certificate, x509_subject_alt_names
from encoding import pem_decode

from hostkeeper_config.ip import IpAddr
from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.migrate import apply, checked, shipped
from hostkeeper_coordinator_store.pg_records import PgRecords
from hostkeeper_coordinator_store.postgres import Started
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_enrollment.server_file import ServerFile
from hostkeeper_coordinator_enrollment.expiry import DEFAULT_REQUEST_TTL_SECS
from hostkeeper_enrollment.issue import Ca
from hostkeeper_enrollment.key import CaFiles
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_post import allocate_serial, post
from hostkeeper_enrollment.testing import HostKey, SettableClock, new_request
from hostkeeper_enrollment.validity import SystemClock
from hostkeeper_steps._sys import read_file, write_private
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_coordinator.enrollment_ops import core_ops
from hostkeeper_coordinator.start_enroll import ExpirySweep, ServerCertRenewal, keep_server_file, open_ca
from hostkeeper_coordinator.store_open import WallClock, store_options, open_database
from hostkeeper_coordinator_ssh.ssh_testing import scratch, write_file

comptime _HUNDRED_DAYS: UInt64 = 100 * 24 * 3600
comptime _TTL: UInt64 = 3600


def _dsn_text(server: TestServer, db: String) -> String:
    return String(
        "host=127.0.0.1 port=",
        Int(server.port),
        " user=",
        USER,
        " password=",
        PASSWORD,
        " dbname=",
        db,
        " sslmode=disable application_name=",
        db,
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var session = Dial.of(Dsn.parse(_dsn_text(server, "tpl")), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _open(server: TestServer, dir: String, db: String) raises -> Started[WallClock]:
    """A copy of the migrated template named `db`, opened as the start opens it."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    write_file(dir + "/dsn", _dsn_text(server, db) + "\n", 0o600)
    var options = store_options(1, 3600, 1, 1, 3000, 30_000, 30, 30, "test-release", "heartbeat=127.0.0.1:1 private=127.0.0.1:2")
    return open_database(dir + "/dsn", dir + "/marker", options, "test")


def _names() -> List[String]:
    var out = List[String]()
    out.append("localhost")
    return out^


def _ips() -> List[IpAddr]:
    var out = List[IpAddr]()
    out.append(IpAddr.v4(192, 0, 2, 7))
    return out^


struct _Leaf(Movable):
    """The first certificate of a server certificate file: its DER, serial and names."""

    var der: List[UInt8]
    var serial: UInt64
    var dns: List[String]
    var ips: List[List[UInt8]]

    def __init__(out self, var der: List[UInt8], serial: UInt64, var dns: List[String], var ips: List[List[UInt8]]):
        self.der = der^
        self.serial = serial
        self.dns = dns^
        self.ips = ips^


def _leaf(path: String) raises -> _Leaf:
    var bytes = read_file(path)
    var der = pem_decode(Span(bytes), "CERTIFICATE")
    var certificate = x509_parse_certificate(Span(der))
    var serial = UInt64(0)
    for i in range(len(certificate.serial_number)):
        serial = serial * 256 + UInt64(certificate.serial_number[i])
    var dns = List[String]()
    var ips = List[List[UInt8]]()
    var names = x509_subject_alt_names(certificate)
    if names:
        for i in range(len(names.value().dns_names)):
            dns.append(names.value().dns_names[i])
        for i in range(len(names.value().ip_addresses)):
            ips.append(names.value().ip_addresses[i].copy())
    return _Leaf(der^, serial, dns^, ips^)


def _is_the_address(ips: List[List[UInt8]]) -> Bool:
    """Whether `ips` is exactly the one address `_ips` names."""
    var want = List[UInt8]()
    want.append(192)
    want.append(0)
    want.append(2)
    want.append(7)
    return len(ips) == 1 and ips[0] == want


def _records(started: Started[WallClock]) -> EnrollmentStore[PgRecords[WallClock]]:
    return EnrollmentStore[PgRecords[WallClock]](PgRecords[WallClock].over(started.store))


# ---- the renewal of the server certificate file ---------------------------------------------------------------------------------------------------------


# Proves: a tick of `ServerCertRenewal` over a server certificate file whose certificate ended ten days ago writes a new file: another certificate with another serial, the
# same DNS name and IP address, whose serial the database's counter has taken (the next serial it gives is the one after it), and a second tick leaves that file as it is.
# Catches: an adapter that does not write the file it made, one that makes the certificate for other names, one that takes its serial from anywhere but the store (a repeated
# serial), and one that makes the certificate again at every tick.
def test_a_tick_makes_a_due_server_certificate_again_and_the_store_takes_its_serial(server: TestServer) raises:
    var dir = scratch("enroll-due")
    var key = dir + "/ca.key"
    var path = dir + "/server.pem"
    _ = open_ca(key, True)
    var started = _open(server, dir, "enroll_due")
    var records = _records(started)
    var past = SettableClock(SystemClock().now_unix() - _HUNDRED_DAYS)
    var old_ca = Ca[SettableClock].load(CaFiles(key.copy(), key + ".cert"), read_file(key), read_file(key + ".cert"), past^)
    var seeded = ServerFile.keep(Optional[List[UInt8]](), _names(), _ips(), old_ca, records, 0)
    write_private(path, Span(seeded.pem))
    var before = _leaf(path)
    assert_true(_is_the_address(before.ips))

    var renewal = ServerCertRenewal(started.store, key.copy(), path.copy(), _names(), _ips())
    renewal.renew_server()

    var after = _leaf(path)
    assert_true(after.der != before.der)
    assert_equal(after.serial, before.serial + 1)
    assert_equal(len(after.dns), 1)
    assert_equal(after.dns[0], String("localhost"))
    assert_true(_is_the_address(after.ips))
    assert_equal(allocate_serial(records), after.serial + 1)

    var kept = read_file(path)
    renewal.renew_server()
    assert_true(read_file(path) == kept)
    assert_equal(allocate_serial(records), after.serial + 2)
    started.store.stop()


# Proves: a tick over a server certificate file that is not due and names what the flags name leaves the file's bytes as they are and takes no serial from the database.
# Catches: a renewal at every tick (a file rewritten, a serial used up) and one that rewrites the file with the bytes it read.
def test_a_tick_leaves_a_server_certificate_that_is_not_due(server: TestServer) raises:
    var dir = scratch("enroll-kept")
    var key = dir + "/ca.key"
    var path = dir + "/server.pem"
    var ca = open_ca(key, True)
    var started = _open(server, dir, "enroll_kept")
    var records = _records(started)
    var made = keep_server_file(path, _names(), _ips(), ca, records, SystemClock().now_unix())
    assert_true(made.renewed)
    var before = read_file(path)
    var first = _leaf(path)

    var renewal = ServerCertRenewal(started.store, key.copy(), path.copy(), _names(), _ips())
    renewal.renew_server()

    assert_true(read_file(path) == before)
    assert_equal(allocate_serial(records), first.serial + 1)
    started.store.stop()


# Proves: a tick over a server certificate file that is not due but names other names than the flags makes it again for the flags' names.
# Catches: a renewal that looks at the validity alone, so a changed `--server-name` is served the old certificate until it is due.
def test_a_tick_makes_the_server_certificate_again_when_the_names_change(server: TestServer) raises:
    var dir = scratch("enroll-names")
    var key = dir + "/ca.key"
    var path = dir + "/server.pem"
    var ca = open_ca(key, True)
    var started = _open(server, dir, "enroll_names")
    var records = _records(started)
    var other = List[String]()
    other.append("other-host")
    _ = keep_server_file(path, other, _ips(), ca, records, SystemClock().now_unix())
    var before = _leaf(path)
    assert_equal(before.dns[0], String("other-host"))

    var renewal = ServerCertRenewal(started.store, key.copy(), path.copy(), _names(), _ips())
    renewal.renew_server()

    var after = _leaf(path)
    assert_equal(len(after.dns), 1)
    assert_equal(after.dns[0], String("localhost"))
    assert_equal(after.serial, before.serial + 1)
    started.store.stop()


# ---- the expiry of the requests -------------------------------------------------------------------------------------------------------------------------


# Proves: a tick of `ExpirySweep` over a database holding a request posted two TTLs ago and one posted now expires the old one (its state is `expired`, under the TTL given)
# and leaves the new one `pending`; the audit the database holds has exactly one entry more, `request_expired` by `coordinator` with the request's id, round and TTL in its
# reason; and a second tick audits nothing more.
# Catches: an adapter that does not write the expiry or its audit entry to the database, one that expires a request that is within its TTL, one that audits without
# expiring, and one that audits the same expiry at every tick.
def test_a_tick_expires_the_old_request_audits_it_once_and_leaves_the_new_one(server: TestServer) raises:
    var dir = scratch("enroll-expiry")
    var started = _open(server, dir, "enroll_expiry")
    var records = _records(started)
    var now = SystemClock().now_unix()
    var old = HostKey.new()
    var fresh = HostKey.new()
    _ = post(records, new_request(old, "machine-old"), now - 2 * _TTL)
    _ = post(records, new_request(fresh, "machine-new"), now)
    var before = len(core_ops(started.store).audited())

    var sweep = ExpirySweep(started.store, core_ops(started.store), _TTL)
    sweep.expire_requests()

    var old_view = records.request(old.key_hash(), SystemClock().now_unix()).value().copy()
    assert_equal(old_view.state, String("expired"))
    assert_equal(old_view.expired_after_secs, _TTL)
    var fresh_view = records.request(fresh.key_hash(), SystemClock().now_unix()).value().copy()
    assert_equal(fresh_view.state, String("pending"))
    var entries = core_ops(started.store).audited()
    assert_equal(len(entries), before + 1)
    var entry = entries[len(entries) - 1].copy()
    assert_equal(entry.by, String("coordinator"))
    assert_equal(entry.action, String("request_expired"))
    assert_equal(
        entry.reason.value(),
        String("request ", old.key_hash().to_hex(), "; round 0; no operator approved it within ", _TTL, "s"),
    )

    sweep.expire_requests()
    assert_equal(len(core_ops(started.store).audited()), before + 1)
    started.store.stop()


# Proves: a tick of `ExpirySweep` over a database holding only a request posted now leaves it `pending` and adds no entry to the audit.
# Catches: an adapter whose TTL is zero or in the wrong unit, which expires every request it sees.
def test_a_tick_leaves_a_request_within_its_ttl_and_audits_nothing(server: TestServer) raises:
    var dir = scratch("enroll-within")
    var started = _open(server, dir, "enroll_within")
    var records = _records(started)
    var fresh = HostKey.new()
    _ = post(records, new_request(fresh, "machine-new"), SystemClock().now_unix())
    var before = len(core_ops(started.store).audited())

    var sweep = ExpirySweep(started.store, core_ops(started.store), DEFAULT_REQUEST_TTL_SECS)
    sweep.expire_requests()

    var view = records.request(fresh.key_hash(), SystemClock().now_unix()).value().copy()
    assert_equal(view.state, String("pending"))
    assert_equal(len(core_ops(started.store).audited()), before)
    started.store.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_tick_makes_a_due_server_certificate_again_and_the_store_takes_its_serial(server)
    test_a_tick_leaves_a_server_certificate_that_is_not_due(server)
    test_a_tick_makes_the_server_certificate_again_when_the_names_change(server)
    test_a_tick_expires_the_old_request_audits_it_once_and_leaves_the_new_one(server)
    test_a_tick_leaves_a_request_within_its_ttl_and_audits_nothing(server)
    server.stop()
