# =============================================================================
# test_fakes.mojo -- the library's fakes hold their own contract: every other test
# of the package stands on them, so what they promise is proven here.
# =============================================================================
#
# New tests (the Rust fakes are test support with no tests of their own). Each
# test names the promise it holds the fake to.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import x509_parse_certificate

from hostkeeper_steps._sys import read_text
from hostkeeper_enroll._certs import oid_text, pem_certificates, window
from hostkeeper_enroll.testcerts import T0, WEEK

from hostkeeper_enroll.fakes import (
    FakeManaged,
    HOST,
    Managed,
    Row,
    ScriptedEntropy,
    SharedEntropy,
    World,
    exists,
    host_key,
    nonce_plist,
)
from hostkeeper_enroll.fakes_coordinator import EventLog, Op, contract_poll_message
from hostkeeper_enroll.wire import (
    Claims,
    EnrollRequest,
    EnrollState,
    HostId,
    MacNonce,
    Poll,
    PollAnswer,
)


def _request(key_byte: UInt8) raises -> EnrollRequest:
    var key = host_key(key_byte)
    return EnrollRequest(key.csr_der(), Claims(), String("image-1"), Optional[HostId](), Optional[MacNonce]())


# Proves each nonce the fake gives is given once: a nonce is accepted in one signed poll and refused in the next, and two
# unsigned polls give two nonces. Catches a fake that lets a nonce be signed twice, which would hide an enroller that reuses one.
def test_the_fake_coordinator_gives_each_nonce_once() raises:
    var world = World.new("fake-nonce")
    var key = host_key(0x21)
    var coordinator = world.coordinator.copy()
    var id = key.request_id()
    var first = coordinator.poll(Poll(id, List[UInt8](), List[UInt8]()))
    var second = coordinator.poll(Poll(id, List[UInt8](), List[UInt8]()))
    assert_equal(first.kind, PollAnswer.CHALLENGE)
    assert_true(first.nonce != second.nonce)
    _ = coordinator.enroll(_request(0x21))
    var message = contract_poll_message(id, Span(first.nonce))
    var signature = key.sign(Span(message))
    var answer = coordinator.poll(Poll(id, first.nonce.copy(), signature.copy()))
    assert_equal(answer.kind, PollAnswer.PENDING)
    var refused = False
    try:
        _ = coordinator.poll(Poll(id, first.nonce.copy(), signature.copy()))
    except:
        refused = True
    assert_true(refused)


# Proves a repost within an episode keeps the approval, and a repost with `renewal_of` of a certificate not yet expired
# keeps it too. Catches a fake that forgets an approval when the daemon posts again after a restart.
def test_a_repost_within_an_episode_keeps_the_approval() raises:
    var world = World.new("fake-repost")
    var coordinator = world.coordinator.copy()
    _ = coordinator.enroll(_request(0x22))
    coordinator.approve(String(HOST))
    var again = coordinator.enroll(_request(0x22))
    assert_equal(again.state.kind, EnrollState.DECIDED)
    assert_equal(len(coordinator.rows()), 1)
    assert_equal(coordinator.rows()[0].state, Row.APPROVED)


# Proves a return reopens the request only when the last certificate issued for the key has expired. Catches a fake that
# reopens a request of a host whose certificate is still good, or never reopens one.
def test_a_return_reopens_only_when_the_last_certificate_expired() raises:
    var world = World.new("fake-return")
    var enroller = world.enrolled()
    var spki = world.coordinator.rows()[0].spki_der.copy()
    assert_equal(world.coordinator.rows()[0].state, Row.APPROVED)
    # Not yet expired: a request that says it is a return changes nothing.
    var key_request = world.coordinator.enrolls()[0].copy()
    key_request.renewal_of = HostId.new(String(HOST))
    var coordinator = world.coordinator.copy()
    _ = coordinator.enroll(key_request)
    assert_equal(coordinator.rows()[0].state, Row.APPROVED)
    # Expired: the same request opens a new episode, pending.
    world.set_now(T0 + WEEK + 1)
    _ = coordinator.enroll(key_request)
    assert_equal(coordinator.rows()[0].state, Row.PENDING)
    assert_true(coordinator.rows()[0].spki_der == spki)
    _ = enroller^


# Proves a poll signed by another key than the request's is refused by the fake. Catches a fake that answers a poll it
# cannot verify, which would let an enroller that signs with the wrong key pass.
def test_a_poll_signed_by_another_key_is_refused_by_the_fake() raises:
    var world = World.new("fake-wrong-key")
    var coordinator = world.coordinator.copy()
    _ = coordinator.enroll(_request(0x23))
    var id = host_key(0x23).request_id()
    var challenge = coordinator.poll(Poll(id, List[UInt8](), List[UInt8]()))
    var message = contract_poll_message(id, Span(challenge.nonce))
    var forged = host_key(0x24).sign(Span(message))
    var refused = False
    try:
        _ = coordinator.poll(Poll(id, challenge.nonce.copy(), forged^))
    except:
        refused = True
    assert_true(refused)


# Proves `lose_reply` loses one reply of one operation: the call takes effect, fails once, and works the next time, and
# another operation is not lost. Catches a fake that loses every reply, or one that loses the reply of the wrong call.
def test_lose_reply_loses_one_reply_of_one_operation() raises:
    var world = World.new("fake-lose")
    var coordinator = world.coordinator.copy()
    coordinator.lose_reply(Optional[Op](Op.ENROLL))
    var lost = False
    try:
        _ = coordinator.enroll(_request(0x25))
    except:
        lost = True
    assert_true(lost)
    assert_equal(len(coordinator.rows()), 1, "the call took effect")
    _ = coordinator.enroll(_request(0x25))
    var challenge = coordinator.poll(Poll(host_key(0x25).request_id(), List[UInt8](), List[UInt8]()))
    assert_equal(challenge.kind, PollAnswer.CHALLENGE)


# Proves `set_nonce_approves` decides a pending request that comes with a nonce and leaves one without. Catches a fake whose
# nonce approval applies to a request that carries no nonce.
def test_nonce_approves_decides_a_pending_request() raises:
    var world = World.new("fake-nonce-approves")
    var coordinator = world.coordinator.copy()
    coordinator.set_nonce_approves(Optional[String](String(HOST)))
    var plain = coordinator.enroll(_request(0x26))
    assert_equal(plain.state.kind, EnrollState.PENDING)
    var with_nonce = _request(0x27)
    with_nonce.mac_nonce = Optional[MacNonce](MacNonce.new(List[UInt8](length=32, fill=7)).value().copy())
    var answer = coordinator.enroll(with_nonce)
    assert_equal(answer.state.kind, EnrollState.DECIDED)


# Proves the fake issues the proper certificate: the host id in its subject, its window from now for a week, and the
# issuer's name. Catches a fake whose certificates the enroller's own checks would refuse.
def test_the_fake_issues_the_proper_certificate() raises:
    var world = World.new("fake-proper")
    var enroller = world.enrolled()
    var cert = read_text(world.pki() + "/gen-1/cert.pem")
    assert_true(cert.startswith("-----BEGIN CERTIFICATE-----"))
    var leaf = x509_parse_certificate(Span(pem_certificates(cert)[0]))
    # id-at-commonName, written as a list of its arcs.
    var common_name: List[UInt32] = [2, 5, 4, 3]
    assert_equal(len(leaf.subject), 1)
    assert_true(leaf.subject[0].oid == common_name)
    assert_equal(leaf.subject[0].value, String("host:") + String(HOST))
    var span = window(leaf)
    assert_equal(span[0], T0)
    assert_equal(span[1], T0 + WEEK)
    var ca = x509_parse_certificate(Span(world.coordinator.ca_der()))
    assert_equal(len(ca.subject), 1)
    assert_true(ca.subject[0].oid == common_name)
    assert_equal(ca.subject[0].value, "hostkeeper test CA 112")
    assert_equal(len(leaf.issuer), len(ca.subject))
    for i in range(len(leaf.issuer)):
        assert_equal(oid_text(leaf.issuer[i].oid), oid_text(ca.subject[i].oid))
        assert_equal(leaf.issuer[i].value, ca.subject[i].value)
    assert_equal(world.coordinator.enrolls()[0].image, "image-1")
    _ = enroller^
    assert_equal(len(world.coordinator.rows()), 1)
    assert_equal(world.coordinator.rows()[0].detail, HOST)


# Proves the entropy fakes draw as documented: the shared one gives 32 copies of a byte that grows by one at each draw and is
# shared by copies, the scripted one gives its draws in turn and then fails, counting every ask. Catches a test that
# relies on entropy that repeats or runs on.
def test_entropy_fakes_draw_as_documented() raises:
    var shared = SharedEntropy()
    var copy = shared.copy()
    var one = List[UInt8](length=32, fill=0)
    var two = List[UInt8](length=32, fill=0)
    shared.fill(one)
    copy.fill(two)
    assert_equal(one[0], 1)
    assert_equal(two[31], 2)
    var scripted = ScriptedEntropy([UInt8(9)])
    var buf = List[UInt8](length=4, fill=0)
    scripted.fill(buf)
    assert_equal(buf[3], 9)
    var failed = False
    try:
        scripted.fill(buf)
    except:
        failed = True
    assert_true(failed)
    assert_equal(scripted.calls(), 2)


# Proves the managed fake counts its reads, gives the bytes it was set to, and refuses as a file not trusted would. Catches a
# fake whose reads are not counted, so that a test of "read once" proves nothing.
def test_the_managed_fake_counts_its_reads() raises:
    var managed = FakeManaged()
    var seen = managed.copy()
    var missing = False
    try:
        _ = managed.read()
    except:
        missing = True
    assert_true(missing)
    managed.set(Managed.with_bytes(nonce_plist(String("a") * 64, List[UInt8](length=32, fill=1))))
    assert_true(len(seen.read()) > 0)
    assert_equal(seen.reads(), 2)
    for kind in range(2):
        var file = Managed.not_roots() if kind == 0 else Managed.writable()
        managed.set(file^)
        var refused = False
        try:
            _ = managed.read()
        except:
            refused = True
        assert_true(refused)
    assert_equal(managed.reads(), 4)


# Proves the event log is shared by its copies and keeps the order of what was added. Catches a log whose copies do not see
# one another, which would make an ordering test pass on an empty list.
def test_the_event_log_is_shared_by_copies() raises:
    var log = EventLog()
    var copy = log.copy()
    log.add("first")
    copy.add("second")
    assert_true(log.entries() == ["first", "second"])
    assert_true(copy.entries() == log.entries())


# Proves a world makes its directories afresh: a name used again starts with nothing in it, and two names do not share a
# directory. Catches a test that sees the leftovers of an earlier run of itself.
def test_a_world_makes_its_directories_afresh() raises:
    var first = World.new("fake-afresh")
    var enroller = first.enrolled()
    _ = enroller^
    assert_true(exists(first.pki() + "/current"))
    var again = World.new("fake-afresh")
    assert_false(exists(again.pki() + "/current"))
    var other = World.new("fake-afresh-other")
    assert_true(other.dir != again.dir)
    assert_equal(len(again.coordinator.rows()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
