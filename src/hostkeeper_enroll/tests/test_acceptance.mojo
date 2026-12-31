# =============================================================================
# test_acceptance.mojo -- enrollment, renewal and return after expiry, as design
# section 5.7 (steps 1 to 4) states them.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/acceptance.rs, all 11 tests,
# under the Rust names. Where the Rust test shadows its `world` with a second
# one, the Mojo test calls a helper for each part. `a_certificate_without_the_dns_name_is_still_accepted`
# asks the coordinator for a certificate of the older profile (no DNS name), which the Rust test
# names and does not ask for.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, mkdir_p, read_file, read_text, symlink
from hostkeeper_enroll.testcerts import (
    CertSpec,
    HOST_ROLE_URI,
    T0,
    TestCa,
    WEEK,
    eku_client,
    san,
)

from hostkeeper_enroll.enroller import Enroller
from hostkeeper_enroll.enroller_types import EnrollError, Outcome
from hostkeeper_enroll.fakes import (
    FakeManaged,
    HOST,
    KeyWriteFails,
    Row,
    SharedClaims,
    SharedEntropy,
    World,
    exists,
    failure,
    host_key,
    identity_of,
    mode_of,
    names,
    open_failure,
    pkcs8,
    write_private,
    write_text,
)
from hostkeeper_enroll.fakes_coordinator import FakeCoordinator, FakeWall, IssueSpec, csr_spki
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.store_types import SCHEMA, StoreError
from hostkeeper_enroll.verify import Refusal, sha256_hex
from hostkeeper_enroll.wire import HostId, RequestId
from hostkeeper_steps.fakes import FakeClock

comptime _Failing = Enroller[
    FakeCoordinator, KeyWriteFails, SharedClaims, SharedEntropy, FakeWall, FakeClock, FakeManaged
]


# Proves a restarted enroller posts the same request again, and a second step of one process polls without posting. Catches
# a key made again on restart, or a request that varies between two posts of one key: either gives the coordinator a second
# request id and a second pending row.
def test_a_restarted_enroller_reposts_the_same_request() raises:
    var world = World.new("restart")
    var first = world.open()
    assert_true(first.run_once() == Outcome.pending())
    # A second step of the same process polls without posting again.
    assert_true(first.run_once() == Outcome.pending())
    assert_equal(len(world.coordinator.enrolls()), 1)
    _ = first^

    var second = world.open()
    assert_true(second.run_once() == Outcome.pending())
    var enrolls = world.coordinator.enrolls()
    assert_equal(len(enrolls), 2)
    assert_true(enrolls[0].csr_der == enrolls[1].csr_der)
    assert_true(csr_spki(Span(enrolls[0].csr_der)) == csr_spki(Span(enrolls[1].csr_der)))
    assert_true(enrolls[0].claims == enrolls[1].claims)
    assert_equal(enrolls[0].image, "image-1")
    assert_false(Bool(enrolls[0].renewal_of))
    assert_true(enrolls[0] == enrolls[1])
    var rows = world.coordinator.rows()
    assert_equal(len(rows), 1)
    assert_true(rows[0].id == RequestId.of_spki(Span(csr_spki(Span(enrolls[0].csr_der)))))
    assert_equal(rows[0].state, Row.PENDING)


# Proves the pending key is on disk, private, and the key of the request when the request reaches the coordinator, and
# that a key whose write failed posts nothing. Catches a request posted before its key is on disk, or posted although the
# key's write failed: a crash after such a post would leave an approval for a key the host never kept.
def test_the_key_is_durable_before_the_request_is_posted() raises:
    var world = World.new("durable")
    world.coordinator.set_probe_pki(Optional[String](world.pki()))
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    var probes = world.coordinator.probes()
    assert_equal(len(probes), 1)
    assert_equal(probes[0].key_mode, 0o600)
    assert_equal(probes[0].dir_mode, 0o700)
    assert_true(probes[0].matches_request)

    # The key's write fails: nothing reaches the coordinator.
    var failing = World.new("durable-fails")
    var store = KeyWriteFails(PkiDir.new(failing.pki()))
    var broken = _Failing.open(failing.settings(), failing.ports_with(store^))
    var refused = failure_of(broken)
    assert_equal(refused.kind, EnrollError.STORE)
    assert_equal(refused.store.value().kind, StoreError.IO)
    assert_equal(String(refused), "cannot use the pki directory: fsync failed")
    assert_equal(len(failing.coordinator.enrolls()), 0)
    assert_equal(len(failing.coordinator.polls()), 0)


def failure_of(mut enroller: _Failing) raises -> EnrollError:
    """The error of the next step of an enroller over the failing store."""
    var failed = Optional[EnrollError]()
    var outcome = Outcome.idle()
    try:
        outcome = enroller.run_once()
    except e:
        failed = Optional[EnrollError](e^)
    if not failed:
        raise Error("the step did not fail: " + String(outcome))
    return failed.take()


# Proves a host offline past its certificate's end posts a request `renewal_of` the host with the key it holds, and
# writes a new generation, with that key, once an operator approves it again. Catches a host that tries to renew with an
# expired certificate, or that makes a new key to return.
def test_an_enroller_offline_past_expiry_posts_a_renewal_request() raises:
    var world = World.new("expiry")
    var enroller = world.enrolled()
    var first_key = read_file(world.pki() + "/gen-1/key")
    var spki = world.coordinator.rows()[0].spki_der.copy()

    world.set_now(T0 + WEEK + 1)
    assert_true(enroller.run_once() == Outcome.pending())
    var enrolls = world.coordinator.enrolls()
    var last = enrolls[len(enrolls) - 1].copy()
    assert_true(last.renewal_of == HostId.new(String(HOST)))
    assert_true(csr_spki(Span(last.csr_der)) == spki)
    assert_equal(len(world.coordinator.renews()), 0)
    var row = world.coordinator.rows()[0].copy()
    assert_true(row.renewal_of == HostId.new(String(HOST)))
    assert_equal(row.state, Row.PENDING)
    assert_true(world.current_is("gen-1"))

    world.coordinator.approve(String(HOST))
    var identity = identity_of(enroller.run_once())
    assert_equal(identity.generation, 2)
    assert_equal(identity.host_id.as_str(), HOST)
    assert_equal(identity.not_before, T0 + WEEK + 1)
    assert_true(world.current_is("gen-2"))
    assert_true(read_file(world.pki() + "/gen-2/key") == first_key)
    assert_equal(len(world.coordinator.renews()), 0)
    assert_equal(len(world.coordinator.rows()), 1, "no second key")


# Proves a coordinator presenting another CA than the pinned one is sent nothing and no key is made, and that the same
# enroller enrolls once the coordinator presents the pinned CA. Catches a pin that is not compared, or compared after
# something was sent.
def test_an_untrusted_coordinator_certificate_is_refused() raises:
    var world = World.new("untrusted")
    var other = TestCa.new(0x71)
    world.coordinator.set_presented(other.der.copy())
    var enroller = world.open()
    var refused = failure(enroller)
    var presented = sha256_hex(Span(other.der))
    assert_equal(refused.kind, EnrollError.UNTRUSTED_COORDINATOR)
    assert_equal(refused.presented, presented)
    assert_equal(
        String(refused),
        "the coordinator presents a CA whose SHA-256 is "
        + presented
        + ", not the pinned ca_sha256; nothing was sent",
    )
    assert_equal(len(world.coordinator.enrolls()), 0)
    assert_equal(len(world.coordinator.polls()), 0)
    assert_equal(len(world.coordinator.renews()), 0)
    assert_false(exists(world.pki() + "/pending"), "no key was made")

    # The same enroller, once the coordinator presents the pinned CA, enrolls.
    world.coordinator.set_presented(world.coordinator.ca_der())
    assert_true(enroller.run_once() == Outcome.pending())
    world.coordinator.approve(String(HOST))
    assert_equal(enroller.run_once().kind, Outcome.ENROLLED)


# Proves a certificate with no DNS subjectAltName, as every certificate a coordinator issued before the host id became a
# DNS name, is accepted and stored: the daemon enrolls. Catches a verifier that requires the DNS name, which would refuse
# every certificate issued before and every renewal a not yet updated coordinator signs.
def test_a_certificate_without_the_dns_name_is_still_accepted() raises:
    var world = World.new("no-dns-name")
    var older = CertSpec.proper(String(HOST), 0)
    older.extensions.clear()
    older.extensions.append(san([String(HOST_ROLE_URI)], List[String]()))
    older.extensions.append(eku_client())
    var spec = IssueSpec()
    spec.cert = Optional[CertSpec](older^)
    world.coordinator.set_issue(Optional[IssueSpec](spec^))
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    world.coordinator.approve(String(HOST))
    var identity = identity_of(enroller.run_once())
    assert_equal(identity.host_id.as_str(), HOST)
    var stored = read_text(identity.cert)
    assert_true(stored.startswith("-----BEGIN CERTIFICATE-----"))


# Proves renewal is idle one second before the middle of the validity and happens at it, signed by the held key, into
# generation 2 with a certificate valid from then for a week, which is not due until the middle of its own window. Catches
# renewal one second early or one second late, or a renewal not signed by the held key.
def test_renewal_happens_at_half_life_and_not_before() raises:
    var world = World.new("half-life")
    var enroller = world.enrolled()
    var midpoint = T0 + WEEK // 2

    world.set_now(midpoint - 1)
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 0)

    world.set_now(midpoint)
    var outcome = enroller.run_once()
    assert_equal(outcome.kind, Outcome.RENEWED)
    var identity = identity_of(outcome)
    var renews = world.coordinator.renews()
    assert_equal(len(renews), 1)
    var enrolled = world.coordinator.rows()[0].spki_der.copy()
    assert_true(csr_spki(Span(renews[0].csr_der)) == enrolled)
    assert_equal(renews[0].host_id.as_str(), HOST)
    assert_equal(identity.generation, 2)
    assert_equal(identity.not_before, midpoint)
    assert_equal(identity.not_after, midpoint + WEEK)
    assert_equal(identity.cert, world.pki() + "/gen-2/cert.pem")
    assert_equal(identity.ca, world.pki() + "/gen-2/ca.pem")
    assert_equal(identity.key, world.pki() + "/gen-2/key")
    assert_true(world.current_is("gen-2"))
    # The new certificate is not due until the middle of its own window.
    world.set_now(midpoint + WEEK // 2 - 1)
    assert_true(enroller.run_once() == Outcome.idle())


# Proves a certificate for another key is refused, at first enrollment and at renewal, and the pki directory is left as it
# was. Catches a daemon that stores whatever certificate it is given.
def test_a_leaf_for_another_key_is_refused() raises:
    var world = World.new("other-key")
    var other = IssueSpec()
    other.spki = Optional[List[UInt8]](host_key(0x33).spki_der())
    world.coordinator.set_issue(Optional[IssueSpec](other^))
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    world.coordinator.approve(String(HOST))
    var refused = failure(enroller)
    assert_equal(refused.kind, EnrollError.REFUSED)
    assert_equal(refused.refusal.value().kind, Refusal.OTHER_KEY)
    assert_false(Bool(world.current()))
    assert_true(world.names() == [".lock", "SCHEMA", "pending"])
    _ = enroller^
    _other_key_at_renewal()


def _other_key_at_renewal() raises:
    """At renewal: generation 1 stays current and no generation 2 is made."""
    var world = World.new("other-key-renewal")
    var enroller = world.enrolled()
    var other = IssueSpec()
    other.spki = Optional[List[UInt8]](host_key(0x34).spki_der())
    world.coordinator.set_issue(Optional[IssueSpec](other^))
    world.set_now(T0 + WEEK // 2)
    var refused = failure(enroller)
    assert_equal(
        String(refused),
        "the issued certificate was refused: the certificate is for another key than the one this host holds",
    )
    assert_true(world.current_is("gen-1"))
    assert_true(world.names() == [".lock", "SCHEMA", "current", "gen-1", "pending"])


# Proves a generation without its COMPLETE marker is removed at open and `current` stays on the complete one; a pending key
# whose request was approved while the daemon was down ends enrolled; and a second enroller on the same directory is
# refused until the first is dropped. Catches recovery that ignores the `COMPLETE` marker or the store lock.
def test_a_half_written_generation_is_removed_and_the_poll_finishes_under_the_lock() raises:
    _half_written_generation()
    _approved_while_down_and_locked()


def _half_written_generation() raises:
    """A crash while generation 2 was written."""
    var world = World.new("half-written")
    _ = world.enrolled()
    var half = world.pki() + "/gen-2"
    mkdir_p(half)
    write_text(half + "/cert.pem", "half")
    var enroller = world.open()
    assert_false(exists(half), "gen-2 was removed")
    assert_true(world.current_is("gen-1"))
    _ = enroller^


def _approved_while_down_and_locked() raises:
    """A crash after the request was posted; the operator approved it meanwhile."""
    var world = World.new("approved-while-down")
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    _ = enroller^
    world.coordinator.approve(String(HOST))
    var again = world.open()
    var identity = identity_of(again.run_once())
    assert_equal(identity.generation, 1)
    assert_false(exists(world.pki() + "/pending/key"), "the pending key moved")

    # Two enrollers on one directory: the second is refused while the first lives.
    var refused = open_failure(world)
    assert_equal(refused.kind, EnrollError.STORE)
    assert_equal(refused.store.value().kind, StoreError.LOCKED)
    assert_true(String(refused).startswith("the pki directory is locked by another enroller: "))
    _ = again^
    var second = world.open()
    assert_true(second.run_once() == Outcome.idle())


# Proves a pki directory of a newer schema is refused with a message naming both schemas, and its names and mode are
# exactly as they were. Catches a reader that takes a pki directory of a newer layout for its own, or that changes it
# before refusing it.
def test_unknown_schema_in_the_pki_directory_is_refused() raises:
    var world = World.new("newer-schema")
    var pki = world.pki()
    mkdir_p(pki + "/gen-3")
    write_text(pki + "/SCHEMA", "2\n")
    chmod(pki, 0o755)
    var names_before = names(pki)
    var mode_before = mode_of(pki)
    var refused = open_failure(world)
    assert_equal(refused.kind, EnrollError.STORE)
    assert_equal(refused.store.value().kind, StoreError.NEWER_SCHEMA)
    assert_equal(
        String(refused),
        "the pki directory has schema 2, newer than schema " + String(SCHEMA) + " this release reads; it is left as it is",
    )
    # Not even the lock file is made, and the directory's mode is as it was.
    assert_true(names(pki) == names_before)
    assert_equal(mode_of(pki), mode_before)
    assert_true(names_before == ["SCHEMA", "gen-3"])
    assert_equal(read_text(pki + "/SCHEMA"), "2\n")


# Proves a directory built by hand to the layout of schema 1 is read, its key renews, and the files of the next generation
# follow the same layout. Catches a change to the layout of schema 1 that this release would no longer read.
def test_a_schema_1_directory_is_read_by_this_release() raises:
    var world = World.new("schema-1")
    var key = host_key(0x44)
    var spki = key.spki_der()
    var issued = world.coordinator.issued_for(spki, String(HOST))
    var pki = world.pki()
    var gen1 = pki + "/gen-1"
    mkdir_p(gen1)
    write_text(pki + "/SCHEMA", "1\n")
    write_text(gen1 + "/cert.pem", issued.cert_pem)
    write_text(gen1 + "/ca.pem", issued.ca_bundle_pem)
    write_private(gen1 + "/key", Span(pkcs8(0x44)))
    write_text(gen1 + "/COMPLETE", "")
    symlink("gen-1", pki + "/current")
    # The coordinator knows the host by that key.
    world.coordinator.add_approved(spki.copy(), String(HOST), issued^)

    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.idle())
    world.set_now(T0 + WEEK // 2)
    var identity = identity_of(enroller.run_once())
    assert_equal(identity.generation, 2)
    assert_true(names(pki + "/gen-2") == ["COMPLETE", "ca.pem", "cert.pem", "key"])
    assert_equal(read_text(pki + "/SCHEMA"), "1\n")
    assert_true(read_file(pki + "/gen-2/key") == pkcs8(0x44))
    # The store reads it back through `current`.
    var stored = PkiDir.new(pki).current().value().copy().copy()
    assert_equal(stored.number, 2)
    assert_true(stored.key_der == pkcs8(0x44))


# Proves the wall clock is read only by the three validity checks, in the order a whole enrollment, a renewal, an idle
# step, an expiry and a return read them. Catches a wall-clock read anywhere but the three validity checks.
def test_the_wall_clock_is_read_only_for_validity() raises:
    var world = World.new("wall-clock")
    var enroller = world.enrolled()
    assert_true(world.sites() == ["leaf_valid_now"])
    world.set_now(T0 + WEEK // 2)
    assert_equal(enroller.run_once().kind, Outcome.RENEWED)
    world.set_now(T0 + WEEK // 2 + 1)
    assert_true(enroller.run_once() == Outcome.idle())
    world.set_now(T0 + 3 * WEEK)
    assert_true(enroller.run_once() == Outcome.pending())
    world.coordinator.approve(String(HOST))
    assert_equal(enroller.run_once().kind, Outcome.ENROLLED)

    var sites = world.sites()
    for i in range(len(sites)):
        var allowed = sites[i] == "renewal_due" or sites[i] == "expired" or sites[i] == "leaf_valid_now"
        assert_true(allowed, "a site that is none of the three validity checks")
    assert_true(
        sites
        == [
            # Enrollment: the issued certificate.
            "leaf_valid_now",
            # Renewal at the midpoint.
            "expired",
            "renewal_due",
            "leaf_valid_now",
            # Idle.
            "expired",
            "renewal_due",
            # Expired: the request, then the return.
            "expired",
            "expired",
            "leaf_valid_now",
        ]
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
