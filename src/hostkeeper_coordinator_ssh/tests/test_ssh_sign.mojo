# =============================================================================
# test_ssh_sign.mojo -- `Ssh.SignUserCert`: who is refused and how, what the certificate says, and that the ledger holds it first.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/ssh_sign_tests.rs, each under its Rust name, over the world of ssh_testing_rig (the memory
# ledger, three enrolled hosts, the operators file in a scratch directory):
# - the_operator_the_file_lists_gets_a_certificate_for_one_host_that_the_ca_signed
# - a_token_gets_a_certificate_as_its_owner_and_the_line_names_the_token
# - the_ledger_writes_before_the_key_signs
# - no_certificate_is_made_when_the_ledger_cannot_write
# - the_key_that_signs_is_the_rotations_and_the_hosts_class
# - an_operator_is_refused_what_the_file_does_not_list_and_the_refusal_is_a_line
# - removing_an_operator_from_the_file_takes_effect_at_the_next_call
# - a_request_with_a_fault_is_refused_by_its_token_before_anything_is_written
# - only_an_operator_is_heard_and_a_coordinator_with_no_ca_is_not_configured: in test_ssh_sign_callers, with the revoke tests.
# - the_login_user_follows_the_host_and_faults_of_the_store_and_the_key_are_store_failed
# - a_mac_with_no_login_user_named_is_refused_before_the_ledger
# - revoking_takes_one_operator_or_one_serial_and_only_from_a_listed_operator: in test_ssh_sign_callers.
# Differences: the Rust test reads the enrolled host through the coordinator and breaks the record store at its next read; the port
# breaks the fake `EnrolledHosts` the call reads (`fail`), which is the same fault as the call sees it. A Mac is a host whose claims
# hold a Mac serial.
# =============================================================================

from crypto import ed25519_verify
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.seams import EnrolledHost
from hostkeeper_proto.ssh import SignUserCertRequest, SshRefusal

from hostkeeper_coordinator_ssh.ssh_cert import parse_user_key
from hostkeeper_coordinator_ssh.ssh_ledger import CERT_SIGNED
from hostkeeper_coordinator_ssh.ssh_sign import principal, reason_ok, ssh_sign_user_cert
from hostkeeper_coordinator_ssh.ssh_testing import ED25519_KEY, blob_of, read_cert, write_file
from hostkeeper_coordinator_ssh.ssh_testing_rig import (
    NOW,
    OPERATORS,
    Tune,
    World,
    by_token,
    denied_lines,
    named,
    operator_caller,
)

comptime NOT_PERMITTED = SshRefusal.SSH_REFUSAL_NOT_PERMITTED


def _world(name: String) raises -> World:
    return World(name, Optional[String](String(OPERATORS)), Tune())


def _key() -> String:
    return String(ED25519_KEY)


# Proves: the operator the file lists for the fleet gets a certificate for a fleet host whose every field is the design's: its
# principal `hk-host-<host id>` and no other, the key id `<operator>/<serial>` with the serial the ledger gave, valid from a minute
# before the ledger's time to one hour after it, `permit-pty` the only extension, signed by the fleet's current key (and verified with
# its public key); the response names the key id, the last valid second and the Linux login user; and the ledger holds the
# certificate, with the key's fingerprint and the reason.
# Catches: a principal or validity taken from the request, a certificate signed by the wrong key of the rotation, and a response that
# disagrees with the certificate.
def test_the_operator_the_file_lists_gets_a_certificate_for_one_host_that_the_ca_signed() raises:
    var world = _world("sign_ok")
    var answer = ssh_sign_user_cert(
        world.ssh, operator_caller(), SignUserCertRequest(_key(), "look at a log", "node-07"), world.hosts
    )
    assert_equal(answer.key_id, "operator/1")
    assert_equal(answer.login_user, "root")
    assert_equal(answer.expires_unix, NOW + 3600)
    var cert = read_cert(answer.certificate, 1)
    assert_true(cert.well_formed)
    assert_equal(cert.serial, 1)
    assert_equal(cert.key_id, "operator/1")
    assert_equal(len(cert.principals), 1)
    assert_equal(cert.principals[0], "hk-host-node-07")
    assert_equal(cert.valid_after, NOW - 60)
    assert_equal(cert.valid_before, NOW + 3601)
    assert_equal(len(cert.extensions), 1)
    assert_equal(cert.extensions[0].name, "permit-pty")
    assert_equal(len(cert.critical), 0)
    var blob = blob_of(world.fleet[0])
    assert_equal(cert.ca, blob)
    assert_true(ed25519_verify(Span(blob)[len(blob) - 32 :], Span(cert.signed), Span(cert.raw_signature)))
    var rows = world.ledger.certs()
    assert_equal(len(rows), 1)
    assert_equal(rows[0].operator, "operator")
    assert_equal(rows[0].host_id, "node-07")
    assert_equal(rows[0].fingerprint, parse_user_key(_key()).fingerprint)
    assert_equal(rows[0].reason, "look at a log")
    assert_equal(principal("node-07"), "hk-host-node-07")


# Proves: an operator calling with an API token gets the certificate as the token's owner: the operators file is read for the owner's
# name (a token named like a listed operator, owned by one it does not list, is refused, and its refusal's line is by the owner), the
# key id and the ledger's row name the owner, and the issue's line names the token as `api_token`.
# Catches: a certificate signed for the token's name, an operators file read for the token's name, and a ledger that cannot tell which
# of a person's tokens asked.
def test_a_token_gets_a_certificate_as_its_owner_and_the_line_names_the_token() raises:
    var world = _world("sign_token")
    var answer = ssh_sign_user_cert(
        world.ssh,
        by_token("operator", "ops-laptop"),
        SignUserCertRequest(_key(), "look at a log", "node-07"),
        world.hosts,
    )
    assert_equal(answer.key_id, "operator/1")
    assert_equal(world.ledger.certs()[0].operator, "operator")
    var rows = world.ledger.audit()
    var issued = 0
    for i in range(len(rows)):
        if rows[i].line.action == CERT_SIGNED:
            issued += 1
            assert_equal(rows[i].line.by, "operator")
            assert_true(rows[i].line.detail.endswith(',"api_token":"ops-laptop"}'))
    assert_equal(issued, 1)
    var refused = world.sign(by_token("dave", "bob"), "node-08", _key(), "")
    assert_equal(refused.value(), NOT_PERMITTED)
    var lines = denied_lines(world)
    assert_equal(len(lines), 1)
    assert_equal(lines[0], 'dave|node-08|{"why":"not_permitted"}')


# Proves: the ledger is asked before the key signs: the order of the two is the ledger's write, then the signing, so the certificate
# cannot exist without its row and its line.
# Catches: a signing that runs before the audit write, which a failing write would leave unaudited.
def test_the_ledger_writes_before_the_key_signs() raises:
    var world = _world("sign_order")
    assert_true(not world.sign(operator_caller(), "node-07", _key(), ""))
    assert_equal(len(world.steps[]), 2)
    assert_equal(world.steps[][0], "issue")
    assert_equal(world.steps[][1], "sign")


# Proves: when the ledger cannot write, the call is `audit_unavailable`, no certificate is made (the key is not asked to sign) and
# nothing is recorded; and once the ledger writes again the same request is signed.
# Catches: an unaudited certificate.
def test_no_certificate_is_made_when_the_ledger_cannot_write() raises:
    var world = _world("sign_ledger_down")
    world.ledger.refuse_next(1)
    var refused = world.sign(operator_caller(), "node-07", _key(), "")
    assert_equal(refused.value(), SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE)
    assert_equal(len(world.ledger.certs()), 0)
    assert_equal(len(world.steps[]), 1)
    assert_equal(world.steps[][0], "issue")
    assert_true(not world.sign(operator_caller(), "node-07", _key(), ""))


# Proves: the signing key that is not the first of the secret signs when `signing` says so (a rotation's `next`), and the
# control-plane host's certificate is signed by the control-plane key and not by the fleet's; a control-plane host with no key for its
# class is refused `not_configured`, though the operator is listed for it.
# Catches: a fleet key that signs for the control plane, so a stolen coordinator is root there.
def test_the_key_that_signs_is_the_rotations_and_the_hosts_class() raises:
    var tune = Tune()
    tune.signing = 1
    var next = World("sign_next", Optional[String](String(OPERATORS)), tune)
    var answer = ssh_sign_user_cert(
        next.ssh, operator_caller(), SignUserCertRequest(_key(), "", "node-07"), next.hosts
    )
    assert_equal(read_cert(answer.certificate, 1).ca, blob_of(next.fleet[1]))
    var plane = _world("sign_plane")
    var signed = ssh_sign_user_cert(plane.ssh, named("carol"), SignUserCertRequest(_key(), "", "nuc"), plane.hosts)
    var cert = read_cert(signed.certificate, 1)
    assert_equal(cert.ca, blob_of(plane.control_plane))
    assert_equal(cert.principals[0], "hk-host-nuc")
    var bare_tune = Tune()
    bare_tune.no_control_plane_key = True
    var bare = World("sign_plane_bare", Optional[String](String(OPERATORS)), bare_tune)
    var refused = bare.sign(named("carol"), "nuc", _key(), "")
    assert_equal(refused.value(), SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    assert_equal(len(bare.ledger.certs()), 0)


# Proves: default deny, each refusal after the caller is known an audit line `ssh_denied` with the caller, the host and the token: an
# operator the file does not list, an operator listed for other hosts only (`bob` for `node-08` asking for `node-07`), a fleet
# operator asking for the control-plane host, and a missing or unreadable operators file; and nothing is signed.
# Catches: a default that allows, a class that reaches the other class, and a deny that leaves no trace.
def test_an_operator_is_refused_what_the_file_does_not_list_and_the_refusal_is_a_line() raises:
    var world = _world("sign_deny")
    assert_equal(world.sign(named("dave"), "node-07", _key(), "").value(), NOT_PERMITTED)
    assert_equal(world.sign(named("bob"), "node-07", _key(), "").value(), NOT_PERMITTED)
    assert_equal(world.sign(named("operator"), "nuc", _key(), "").value(), NOT_PERMITTED)
    assert_true(not world.sign(named("bob"), "node-08", _key(), ""))
    var lines = denied_lines(world)
    assert_equal(len(lines), 3)
    assert_equal(lines[0], 'dave|node-07|{"why":"not_permitted"}')
    assert_equal(lines[1], 'bob|node-07|{"why":"not_permitted"}')
    assert_equal(lines[2], 'operator|nuc|{"why":"not_permitted"}')
    assert_equal(len(world.ledger.certs()), 1)
    # A refusal stands when its line cannot be written, and writes nothing.
    var written = len(world.ledger.audit())
    world.ledger.refuse_next(1)
    assert_equal(world.sign(named("dave"), "node-07", _key(), "").value(), NOT_PERMITTED)
    assert_equal(len(world.ledger.audit()), written)
    write_broken(world.operators)
    assert_equal(world.sign(operator_caller(), "node-07", _key(), "").value(), NOT_PERMITTED)
    var none = World("sign_nofile", Optional[String](), Tune())
    assert_equal(none.sign(operator_caller(), "node-07", _key(), "").value(), NOT_PERMITTED)


def write_broken(path: String) raises:
    write_file(path, "not [ toml", 0o644)


# Proves: the file is read again at every call: an operator removed from it is refused at once, with no restart.
# Catches: a removal that waits for a restart while the operator keeps signing.
def test_removing_an_operator_from_the_file_takes_effect_at_the_next_call() raises:
    var world = _world("sign_reload")
    assert_true(not world.sign(operator_caller(), "node-07", _key(), ""))
    write_file(world.operators, '[[operator]]\nname = "bob"\nhosts = ["node-08"]\n', 0o644)
    assert_equal(world.sign(operator_caller(), "node-07", _key(), "").value(), NOT_PERMITTED)


# Proves: the request's own faults are refused with the token for each and written as lines when the caller is known: a host id that
# is not one is `invalid_request` (no line: it names no host), a host that is not enrolled `unknown_host`, a reason over 200
# characters or with a control or non-ASCII character `bad_reason`, a key the CA does not sign `bad_key`; an empty reason is fine.
# Catches: a reason that reaches the audit with a control character, and a key that is not checked before the ledger is written.
def test_a_request_with_a_fault_is_refused_by_its_token_before_anything_is_written() raises:
    var world = _world("sign_faults")
    var caller = operator_caller()
    assert_equal(world.sign(caller, "Node_7", _key(), "").value(), SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    assert_equal(world.sign(caller, "", _key(), "").value(), SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    assert_equal(world.sign(operator_caller(), "node-99", _key(), "").value(), SshRefusal.SSH_REFUSAL_UNKNOWN_HOST)
    var bad = SshRefusal.SSH_REFUSAL_BAD_REASON
    assert_equal(world.sign(caller, "node-07", _key(), String("x") * 201).value(), bad)
    assert_equal(world.sign(caller, "node-07", _key(), "a\nb").value(), bad)
    assert_equal(world.sign(caller, "node-07", _key(), "caf\u00e9").value(), bad)
    assert_equal(world.sign(caller, "node-07", "ssh-ed25519 AAAA", "").value(), SshRefusal.SSH_REFUSAL_BAD_KEY)
    assert_true(not world.sign(caller, "node-07", _key(), String("x") * 200))
    var lines = denied_lines(world)
    var tokens: List[String] = ["unknown_host", "bad_reason", "bad_reason", "bad_reason", "bad_key"]
    assert_equal(len(lines), len(tokens))
    for i in range(len(tokens)):
        assert_true(lines[i].endswith('|{"why":"' + tokens[i] + '"}'))
    assert_true(reason_ok("") and reason_ok(" ~") and not reason_ok("\u007f") and not reason_ok("\t"))
    assert_equal(len(world.ledger.certs()), 1)


# Proves: a Mac's certificate names the Macs' login account and a Linux host's the Linux one; a host record that cannot be read is
# `store_failed`; and a key that cannot sign (no random bytes for the nonce) is `store_failed` after the ledger wrote, so the audit
# says signed where no certificate went out, the safe side of the two.
# Catches: a Mac sent the Linux account, and a store fault that answers as a refusal of the request.
def test_the_login_user_follows_the_host_and_faults_of_the_store_and_the_key_are_store_failed() raises:
    var world = _world("sign_faults2")
    var host = world.hosts.enrolled_host("node-07").value().copy()
    assert_equal(world.ssh.value().login_for(host), "root")
    host.claims.mac_serial = "C02ABC"
    assert_equal(world.ssh.value().login_for(host), "admin")
    world.hosts.fail = True
    assert_equal(
        world.sign(operator_caller(), "node-07", _key(), "").value(), SshRefusal.SSH_REFUSAL_STORE_FAILED
    )
    assert_equal(len(world.ledger.certs()), 0)
    var tune = Tune()
    tune.random_fails = True
    var silent = World("sign_norandom", Optional[String](String(OPERATORS)), tune)
    assert_equal(
        silent.sign(operator_caller(), "node-07", _key(), "").value(), SshRefusal.SSH_REFUSAL_STORE_FAILED
    )
    assert_equal(len(silent.ledger.certs()), 1)


def _with_mac(name: String, login: String) raises -> World:
    var tune = Tune()
    tune.login_macos = login
    var world = World(name, Optional[String](String(OPERATORS)), tune)
    var mac = EnrolledHost("mac-01", "mac", "")
    mac.claims.mac_serial = "C02ABC"
    world.hosts.hosts.append(mac^)
    return world^


# Proves: while the coordinator names no login user for Macs (`--ssh-login-user-macos` empty), `SignUserCert` for an enrolled Mac the
# operator is permitted is refused `not_configured` before the ledger is asked (no serial is spent and no certificate goes out), and a
# Linux host of the same coordinator is still signed for its own login user; with the flag set, the Mac's answer names that account.
# Catches: a Mac's certificate answered with an empty login user, which `hk ssh` turned into the destination `@<host>` and ssh into
# its usage text.
def test_a_mac_with_no_login_user_named_is_refused_before_the_ledger() raises:
    var world = _with_mac("sign_mac_unnamed", "")
    var refused = world.sign(operator_caller(), "mac-01", _key(), "")
    assert_equal(refused.value(), SshRefusal.SSH_REFUSAL_NOT_CONFIGURED)
    assert_equal(len(world.ledger.certs()), 0)
    assert_equal(len(world.steps[]), 0)
    var linux = ssh_sign_user_cert(
        world.ssh, operator_caller(), SignUserCertRequest(_key(), "", "node-07"), world.hosts
    )
    assert_equal(linux.login_user, "root")
    var named_mac = _with_mac("sign_mac_named", "builder")
    var answer = ssh_sign_user_cert(
        named_mac.ssh, operator_caller(), SignUserCertRequest(_key(), "", "mac-01"), named_mac.hosts
    )
    assert_equal(answer.login_user, "builder")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
