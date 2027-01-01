# =============================================================================
# test_ssh_access.mojo -- `Ssh/Tunnel` (its opening), `Ssh/HostKeys`, `Ssh/PinHostKeys` and the heartbeat's note to the book (ssh_access.mojo).
# =============================================================================
#
# Proves that ssh_access.mojo keeps what crates/hostkeeper-coordinator/src/ssh_access_tests.rs pins.
#
# Ports, under their Rust names: `a_tunnel_is_refused_in_order_before_anything_is_recorded`,
# `a_coordinator_without_tunnels_refuses_with_not_configured`, `the_books_refusals_reach_the_caller_and_leave_their_lines`,
# `a_host_that_cannot_be_dialled_is_refused_and_its_row_closed`, `an_opened_tunnel_answers_the_login_user`,
# `host_keys_answers_the_pinned_set_and_its_state_to_a_permitted_operator`, `pin_host_keys_pins_the_reported_set_and_refuses_anything_else`,
# `a_fingerprint_is_sha256_and_forty_three_base64_characters` and `a_heartbeat_tells_the_book_its_address_and_keys_and_a_failing_book_does_not_matter`;
# and, with no Rust twin, `canonical_address` of the address the heartbeat came from.
# Not here: `a_book_that_cannot_close_the_row_of_a_failed_open_changes_no_answer` (the close of the unused row is logged, not returned:
# the refusal is the one asserted in the dial test), `a_caller_that_gives_up_midway_leaves_no_row_behind` and
# `a_caller_that_gives_up_keeps_its_slot_until_the_job_is_done` (a caller does not give up in the middle of a call: there is no cancellation),
# and the h2 serve of `Ssh/Tunnel` (H14).
# Differences: the call is one function over the first frame (the stream's later frames are offered to the tunnel); a refusal is read as its number.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.ssh import HostKeysRequest, PinHostKeysRequest, SshRefusal

from hostkeeper_coordinator_ssh.ssh_access import canonical_address, fingerprint_ok, hear_ssh, ssh_host_keys, ssh_pin_host_keys, ssh_tunnel_open
from hostkeeper_coordinator_ssh.ssh_host_port import Dialer
from hostkeeper_coordinator_ssh.ssh_sign import SshRefused, refusal_token
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW, by_token, denied_lines, named, operator_caller
from hostkeeper_coordinator_ssh.ssh_tunnel import Tunnels, open_frame, opened_frame
from hostkeeper_coordinator_ssh.ssh_tunnel_rig import HOST, TunnelRig, rig_limits
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.stream_port import DuplexConn
from hostkeeper_proto.ssh import TunnelFrame


def _rig(name: String) raises -> TunnelRig:
    var dialer = Dialer.scripted()
    dialer.push(DuplexConn(4096))
    dialer.push(DuplexConn(4096))
    dialer.push(DuplexConn(4096))
    return TunnelRig(name, rig_limits(22), dialer^)


def _keys(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def _refused(mut rig: TunnelRig, who: Caller, first: Optional[TunnelFrame]) -> Int:
    """The number of the refusal an open got, or -1 when it opened."""
    try:
        _ = ssh_tunnel_open(rig.world.ssh, rig.tunnels, who, first, rig.world.hosts, NOW)
    except refused:
        return refused.number
    return -1


def _keys_number(mut rig: TunnelRig, who: Caller, host: String) -> Int:
    """The number of the refusal `ssh_host_keys` got, or -1 when it answered."""
    try:
        _ = ssh_host_keys(rig.world.ssh, rig.tunnels, who, HostKeysRequest(host.copy()), rig.world.hosts)
    except refused:
        return refused.number
    return -1


def _pin_number(mut rig: TunnelRig, who: Caller, host: String, fingerprints: List[String]) -> Int:
    """The number of the refusal `ssh_pin_host_keys` got, or -1 when it pinned."""
    try:
        _ = ssh_pin_host_keys(rig.world.ssh, rig.tunnels, who, PinHostKeysRequest(host.copy(), fingerprints.copy()), rig.world.hosts)
    except refused:
        return refused.number
    return -1


def _unconfigured(mut rig: TunnelRig, who: Caller, which: Int, serial: UInt64) -> Int:
    """The number of the refusal a call got from a coordinator that holds no tunnels."""
    var none = Optional[Tunnels]()
    try:
        if which == 0:
            _ = ssh_tunnel_open(rig.world.ssh, none, who, _open_of(String(HOST), serial), rig.world.hosts, NOW)
        elif which == 1:
            _ = ssh_host_keys(rig.world.ssh, none, who, HostKeysRequest(String(HOST)), rig.world.hosts)
        else:
            _ = ssh_pin_host_keys(rig.world.ssh, none, who, PinHostKeysRequest(String(HOST), List[String]()), rig.world.hosts)
    except refused:
        return refused.number
    return -1


def _taken(mut rig: TunnelRig, id: UInt64) -> TunnelFrame:
    var frame = rig.tunnels.value().take(id)
    return frame.take()


def _open_of(host: String, serial: UInt64) -> Optional[TunnelFrame]:
    return Optional[TunnelFrame](open_frame(host, serial))


def _denied_for(rig: TunnelRig, by: String, host: String, why: Int) -> Bool:
    var lines = denied_lines(rig.world)
    for i in range(len(lines)):
        if lines[i].startswith(by + "|" + host + "|") and refusal_token(why) in lines[i]:
            return True
    return False


# Catches: a check made out of order (a stale host reported to an operator who may not have it), and a refusal that leaves a row or a place.
def test_a_tunnel_is_refused_in_order_before_anything_is_recorded() raises:
    """Proves: a first frame that is not an `open`, or none, is `invalid_request` (no line); a host name that is no id is the same; an
    operator not listed, or not permitted the host, `not_permitted` with a line; an unknown host `unknown_host` with a line; then the book's
    refusals; and none of them leaves a tunnel, a place or a book line."""
    var rig = _rig("access_order")
    var serial = rig.certificate("operator", String(HOST), 3600)
    assert_equal(_refused(rig, operator_caller(), Optional[TunnelFrame]()), SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    assert_equal(_refused(rig, operator_caller(), Optional[TunnelFrame](opened_frame("root"))), SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    assert_equal(_refused(rig, operator_caller(), _open_of("NOT A HOST", serial)), SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    assert_equal(len(denied_lines(rig.world)), 0)
    assert_equal(_refused(rig, named("mallory"), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
    assert_true(_denied_for(rig, "mallory", String(HOST), SshRefusal.SSH_REFUSAL_NOT_PERMITTED))
    assert_equal(_refused(rig, named("bob"), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
    assert_true(_denied_for(rig, "bob", String(HOST), SshRefusal.SSH_REFUSAL_NOT_PERMITTED))
    assert_equal(_refused(rig, operator_caller(), _open_of("node-99", serial)), SshRefusal.SSH_REFUSAL_UNKNOWN_HOST)
    assert_true(_denied_for(rig, "operator", "node-99", SshRefusal.SSH_REFUSAL_UNKNOWN_HOST))
    # The book's, in its order: a certificate that is none, a host never heard from, a host that went quiet, a second tunnel.
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), 999)), SshRefusal.SSH_REFUSAL_BAD_SERIAL)
    assert_true(_denied_for(rig, "operator", String(HOST), SshRefusal.SSH_REFUSAL_BAD_SERIAL))
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_NO_ADDRESS)
    rig.hear(String(HOST), "192.0.2.7")
    rig.book.shift_host(String(HOST), 500, True)
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_HOST_NOT_LIVE)
    assert_true(_denied_for(rig, "operator", String(HOST), SshRefusal.SSH_REFUSAL_HOST_NOT_LIVE))
    assert_equal(rig.tunnels.value().count(), 0)
    assert_equal(rig.tunnels.value().slots(), 0)
    assert_equal(len(rig.book_lines()), 0)
    rig.hear(String(HOST), "192.0.2.7")
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), -1)
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_TOO_MANY_TUNNELS)
    assert_equal(rig.tunnels.value().count(), 1)
    assert_equal(rig.tunnels.value().slots(), 0)


# Catches: a coordinator started without the feature that answers as if it held it, and a drain that lets a tunnel in.
def test_a_coordinator_without_tunnels_refuses_with_not_configured() raises:
    """Proves: a coordinator with no SSH signing or no tunnels refuses the three calls `not_configured`; a caller that is no operator is
    `unauthorized`; one that is in the drain is `draining`, and the places are `too_many_tunnels` at the limit."""
    var rig = _rig("access_not_configured")
    var serial = rig.certificate("operator", String(HOST), 3600)
    rig.hear(String(HOST), "192.0.2.7")
    for which in range(3):
        assert_equal(_unconfigured(rig, operator_caller(), which, serial), SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    rig.tunnels.value().draining = True
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_DRAINING)
    rig.tunnels.value().draining = False
    for _ in range(4):
        rig.tunnels.value().reserve()
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_TOO_MANY_TUNNELS)


# Catches: a book refusal that reaches the caller as another number, or one that leaves a row behind.
def test_the_books_refusals_reach_the_caller_and_leave_their_lines() raises:
    """Proves: a book that cannot write the audit answers `audit_unavailable` and records no tunnel."""
    var rig = _rig("access_book")
    var serial = rig.certificate("operator", String(HOST), 3600)
    rig.hear(String(HOST), "192.0.2.7")
    rig.world.ledger.refuse_next(1_000_000)
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE)
    rig.world.ledger.refuse_next(0)
    assert_equal(len(rig.book.tunnel_ids()), 0)
    assert_equal(rig.tunnels.value().slots(), 0)
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), -1)


# Catches: a host that cannot be reached that leaves a row or a place, or is answered as a success.
def test_a_host_that_cannot_be_dialled_is_refused_and_its_row_closed() raises:
    """Proves: when the dial gives no connection the caller gets `dial_failed`, the row the book recorded is closed as `error`, and the place is free."""
    var rig = TunnelRig("access_dial", rig_limits(22), Dialer.scripted())
    var serial = rig.certificate("operator", String(HOST), 3600)
    rig.hear(String(HOST), "192.0.2.7")
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_DIAL_FAILED)
    assert_equal(len(rig.book.tunnel_ids()), 0)
    assert_equal(rig.tunnels.value().slots(), 0)
    assert_equal(rig.tunnels.value().count(), 0)
    var lines = rig.book_lines()
    assert_equal(len(lines), 2)
    assert_true('"cause":"error"' in lines[1])
    assert_true(lines[1].startswith("operator|ssh_tunnel_close|node-07|"))


# Catches: a Mac sent the Linux account, or a first answer that is not `opened`.
def test_an_opened_tunnel_answers_the_login_user() raises:
    """Proves: the first frame a client takes is `opened` with `root` for a Linux host, and the Mac's account for a host that reports a Mac
    serial; the id is the tunnel's and the tunnel is registered."""
    var rig = _rig("access_login")
    rig.world.hosts.hosts[1].claims.mac_serial = "C02X"
    rig.hear(String(HOST), "192.0.2.7")
    rig.hear("node-08", "192.0.2.8")
    var linux = rig.open_as_operator(String(HOST))
    var first = _taken(rig, linux)
    assert_equal(first._oneof0_case, 4)
    assert_equal(first.opened.value().login_user, "root")
    assert_true(rig.tunnels.value().is_live(linux))
    var serial = rig.certificate("operator", "node-08", 3600)
    var mac = ssh_tunnel_open(rig.world.ssh, rig.tunnels, operator_caller(), _open_of("node-08", serial), rig.world.hosts, NOW)
    var answer = _taken(rig, mac)
    assert_equal(answer.opened.value().login_user, "admin")


# Catches: pins shown to an operator who may not see the host, and a state that is not the book's.
def test_host_keys_answers_the_pinned_set_and_its_state_to_a_permitted_operator() raises:
    """Proves: a permitted operator gets the pinned set and the state (`no_pin`, then `pinned`, then `changed`); one not permitted the
    host gets `not_permitted` with a line; a caller that is no operator is refused before the host is looked at."""
    var rig = _rig("access_keys")
    var fingerprint = "SHA256:" + String("a") * 43
    var other = "SHA256:" + String("b") * 43
    var hears = _keys(fingerprint)
    hear_ssh(rig.tunnels, String(HOST), Optional[String]("192.0.2.7"), hears)
    var none = ssh_host_keys(rig.world.ssh, rig.tunnels, operator_caller(), HostKeysRequest(String(HOST)), rig.world.hosts)
    assert_equal(none.state, "no_pin")
    assert_equal(len(none.fingerprints), 0)
    _ = ssh_pin_host_keys(rig.world.ssh, rig.tunnels, operator_caller(), PinHostKeysRequest(String(HOST), _keys(fingerprint)), rig.world.hosts)
    var pinned = ssh_host_keys(rig.world.ssh, rig.tunnels, operator_caller(), HostKeysRequest(String(HOST)), rig.world.hosts)
    assert_equal(pinned.state, "pinned")
    assert_equal(pinned.fingerprints[0], fingerprint)
    hear_ssh(rig.tunnels, String(HOST), Optional[String]("192.0.2.7"), _keys(other))
    var changed = ssh_host_keys(rig.world.ssh, rig.tunnels, operator_caller(), HostKeysRequest(String(HOST)), rig.world.hosts)
    assert_equal(changed.state, "changed")
    assert_equal(changed.fingerprints[0], fingerprint)
    assert_equal(_keys_number(rig, named("bob"), String(HOST)), SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
    assert_true(_denied_for(rig, "bob", String(HOST), SshRefusal.SSH_REFUSAL_NOT_PERMITTED))
    assert_equal(_keys_number(rig, named("mallory"), "node-99"), SshRefusal.SSH_REFUSAL_NOT_PERMITTED)


# Catches: a pin of keys an operator typed, and a request that is malformed taken for a pin.
def test_pin_host_keys_pins_the_reported_set_and_refuses_anything_else() raises:
    """Proves: more than 8 fingerprints and one that is no fingerprint are `invalid_request` with no line; keys the host did not report
    as that set are `not_reported` with a line; the reported set is pinned; a book that cannot write answers `audit_unavailable`."""
    var rig = _rig("access_pin")
    var a = "SHA256:" + String("a") * 43
    var b = "SHA256:" + String("b") * 43
    var many = List[String]()
    for _ in range(9):
        many.append(a)
    var cases = List[List[String]]()
    cases.append(many^)
    cases.append(_keys("md5:abc"))
    for bad in cases:
        assert_equal(_pin_number(rig, operator_caller(), String(HOST), bad), SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    assert_equal(len(denied_lines(rig.world)), 0)
    assert_equal(_pin_number(rig, operator_caller(), String(HOST), _keys(a)), SshRefusal.SSH_REFUSAL_NOT_REPORTED)
    assert_true(_denied_for(rig, "operator", String(HOST), SshRefusal.SSH_REFUSAL_NOT_REPORTED))
    hear_ssh(rig.tunnels, String(HOST), Optional[String]("192.0.2.7"), _keys(a, b))
    assert_equal(_pin_number(rig, operator_caller(), String(HOST), _keys(a)), SshRefusal.SSH_REFUSAL_NOT_REPORTED)
    rig.world.ledger.refuse_next(1_000_000)
    assert_equal(_pin_number(rig, operator_caller(), String(HOST), _keys(b, a)), SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE)
    rig.world.ledger.refuse_next(0)
    var done = ssh_pin_host_keys(rig.world.ssh, rig.tunnels, operator_caller(), PinHostKeysRequest(String(HOST), _keys(b, a)), rig.world.hosts)
    assert_equal(done.state, "pinned")
    assert_equal(done.fingerprints[0], b)
    assert_equal(done.fingerprints[1], a)


# Catches: a fingerprint test that lets a sloppy text into the pin.
def test_a_fingerprint_is_sha256_and_forty_three_base64_characters() raises:
    """Proves: `SHA256:` and 43 of `A-Za-z0-9+/` is a fingerprint; another prefix, 42 or 44 characters, padding, `-` or `_`, or a
    character outside the alphabet is not."""
    assert_true(fingerprint_ok("SHA256:" + String("aZ09+/") * 7 + "a"))
    assert_false(fingerprint_ok("SHA1:" + String("a") * 43))
    assert_false(fingerprint_ok("SHA256:" + String("a") * 42))
    assert_false(fingerprint_ok("SHA256:" + String("a") * 44))
    assert_false(fingerprint_ok("SHA256:" + String("a") * 42 + "="))
    assert_false(fingerprint_ok("SHA256:" + String("a") * 42 + "-"))
    assert_false(fingerprint_ok("SHA256:" + String("a") * 42 + "_"))
    assert_false(fingerprint_ok("SHA256:" + String("a") * 42 + " "))
    assert_false(fingerprint_ok(""))


# Catches: a host heard from an address the book holds as another text (an address change in the audit on every heartbeat).
def test_the_address_of_a_heartbeat_is_the_canonical_text() raises:
    """Proves: a bare address, `a.b.c.d:port` and `[v6]:port` give their address; an IPv4-mapped IPv6 address gives the IPv4 one; IPv6
    is compressed at its first longest run of zeros, written in lower case with no leading zeros; text that is no address gives none."""
    assert_equal(canonical_address("192.0.2.7").value(), "192.0.2.7")
    assert_equal(canonical_address("192.0.2.7:443").value(), "192.0.2.7")
    assert_equal(canonical_address("[2001:db8::1]:443").value(), "2001:db8::1")
    assert_equal(canonical_address("2001:DB8:0:0:0:0:0:1").value(), "2001:db8::1")
    assert_equal(canonical_address("2001:db8:0:0:1:0:0:1").value(), "2001:db8::1:0:0:1")
    assert_equal(canonical_address("2001:0db8:0001:0000:0000:0000:0000:0001").value(), "2001:db8:1::1")
    assert_equal(canonical_address("::ffff:192.0.2.7").value(), "192.0.2.7")
    assert_equal(canonical_address("::").value(), "::")
    assert_equal(canonical_address("::1").value(), "::1")
    assert_equal(canonical_address("1:0:3:4:5:6:7:8").value(), "1:0:3:4:5:6:7:8")
    assert_false(Bool(canonical_address("localhost")))
    assert_false(Bool(canonical_address("")))
    assert_false(Bool(canonical_address("[2001:db8::1")))
    assert_false(Bool(canonical_address("not an address")))
    assert_false(Bool(canonical_address("999.0.0.1")))
    assert_false(Bool(canonical_address("1.2.3")))


# Catches: a heartbeat that fails because the book could not note it, and one that tells the book an address it cannot read.
def test_a_heartbeat_tells_the_book_its_address_and_keys_and_a_failing_book_does_not_matter() raises:
    """Proves: a heartbeat from `192.0.2.7:9` is noted as `192.0.2.7`; one with no address, or text that is no address, or to a
    coordinator with no tunnels, is not noted; a book that cannot write does not fail the call."""
    var rig = _rig("access_hear")
    hear_ssh(rig.tunnels, String(HOST), Optional[String]("192.0.2.7:9"), List[String]())
    assert_equal(rig.book.address(String(HOST)).value(), "192.0.2.7")
    hear_ssh(rig.tunnels, "node-08", Optional[String](), List[String]())
    hear_ssh(rig.tunnels, "node-08", Optional[String]("nonsense"), List[String]())
    assert_false(Bool(rig.book.address("node-08")))
    var none = Optional[Tunnels]()
    hear_ssh(none, "node-08", Optional[String]("192.0.2.8"), List[String]())
    assert_false(Bool(rig.book.address("node-08")))
    rig.world.ledger.refuse_next(1_000_000)
    hear_ssh(rig.tunnels, String(HOST), Optional[String]("192.0.2.9"), List[String]())
    assert_equal(rig.book.address(String(HOST)).value(), "192.0.2.7")


# Catches: a caller that is no operator served, or told it is forbidden when it is unknown (and the reverse).
def test_a_caller_that_is_no_operator_is_refused_by_every_call() raises:
    """Proves: an anonymous caller is `unauthorized` and a caller of the CI's kind `forbidden`, on the open, the host keys and the pin."""
    var rig = _rig("access_callers")
    rig.hear(String(HOST), "192.0.2.7")
    var serial = rig.certificate("operator", String(HOST), 3600)
    assert_equal(_refused(rig, Caller.anonymous(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_UNAUTHORIZED)
    assert_equal(_refused(rig, Caller.ci(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_FORBIDDEN)
    assert_equal(_keys_number(rig, Caller.anonymous(), String(HOST)), SshRefusal.SSH_REFUSAL_UNAUTHORIZED)
    assert_equal(_keys_number(rig, Caller.ci(), String(HOST)), SshRefusal.SSH_REFUSAL_FORBIDDEN)
    assert_equal(_pin_number(rig, Caller.anonymous(), String(HOST), List[String]()), SshRefusal.SSH_REFUSAL_UNAUTHORIZED)
    assert_equal(_pin_number(rig, Caller.ci(), String(HOST), List[String]()), SshRefusal.SSH_REFUSAL_FORBIDDEN)
    assert_equal(rig.tunnels.value().count(), 0)


# Catches: a store failure that is answered as an unknown host or as a success, and a pin for a host that is not enrolled.
def test_a_store_that_cannot_be_read_is_a_store_failure_and_an_unknown_host_cannot_be_pinned() raises:
    """Proves: an enrollment store that cannot be read answers `store_failed` to the open; a pin for a host that is not enrolled is `unknown_host` with a line."""
    var rig = _rig("access_store")
    rig.hear(String(HOST), "192.0.2.7")
    var serial = rig.certificate("operator", String(HOST), 3600)
    rig.world.hosts.fail = True
    assert_equal(_refused(rig, operator_caller(), _open_of(String(HOST), serial)), SshRefusal.SSH_REFUSAL_STORE_FAILED)
    rig.world.hosts.fail = False
    assert_equal(_pin_number(rig, operator_caller(), "node-99", List[String]()), SshRefusal.SSH_REFUSAL_UNKNOWN_HOST)
    assert_true(_denied_for(rig, "operator", "node-99", SshRefusal.SSH_REFUSAL_UNKNOWN_HOST))
    assert_equal(rig.tunnels.value().count(), 0)


# Catches: a tunnel of an API token held to the tokens file's credential (or the reverse), so the poll never sees the token revoked.
def test_a_tunnel_runs_under_the_credential_of_the_callers_token() raises:
    """Proves: a caller with an API token of an operator opens a tunnel held to that token, so revoking it stops the tunnel; a caller named by the tokens file is held to that file's credential."""
    var rig = _rig("access_credential")
    rig.hear(String(HOST), "192.0.2.7")
    rig.hear("node-08", "192.0.2.8")
    var serial = rig.certificate("operator", String(HOST), 3600)
    var by_api = ssh_tunnel_open(rig.world.ssh, rig.tunnels, by_token("operator", "ci-token"), _open_of(String(HOST), serial), rig.world.hosts, NOW)
    var named_one = rig.open_as_operator("node-08")
    var api = rig.tunnels.value().list[rig.tunnels.value().find(by_api)].credential.copy()
    var file = rig.tunnels.value().list[rig.tunnels.value().find(named_one)].credential.copy()
    assert_false(api == file)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
