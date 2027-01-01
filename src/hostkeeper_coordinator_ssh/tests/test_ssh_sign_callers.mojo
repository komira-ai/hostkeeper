# =============================================================================
# test_ssh_sign_callers.mojo -- who is heard by `Ssh.SignUserCert` and `Ssh.Revoke`, and what a revocation takes.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/ssh_sign_tests.rs, each under its Rust name:
# - only_an_operator_is_heard_and_a_coordinator_with_no_ca_is_not_configured
# - revoking_takes_one_operator_or_one_serial_and_only_from_a_listed_operator
# The others of that file are in test_ssh_sign. Differences: a coordinator with no CA is `Optional[Signing]()` here.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.ssh import RevokeRequest, SignUserCertRequest, SshRefusal

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_ssh.ssh_sign import Signing, SshRefused, refusal_token, ssh_revoke, ssh_sign_user_cert
from hostkeeper_coordinator_ssh.ssh_testing import ED25519_KEY
from hostkeeper_coordinator_ssh.ssh_testing_rig import OPERATORS, Tune, Watched, Watching, World, denied_lines, named, operator_caller


def _world(name: String) raises -> World:
    return World(name, Optional[String](String(OPERATORS)), Tune())


# Proves: a caller that is not an operator is refused before anything else: no credential is `unauthorized`, CI's is `forbidden`; and
# a coordinator that holds no CA answers `not_configured` to an operator, whatever the request says.
# Catches: a path a CI token or a stranger could reach the signing by.
def test_only_an_operator_is_heard_and_a_coordinator_with_no_ca_is_not_configured() raises:
    var world = _world("callers")
    assert_equal(
        world.sign(Caller.anonymous(), "node-07", String(ED25519_KEY), "").value(), SshRefusal.SSH_REFUSAL_UNAUTHORIZED
    )
    assert_equal(world.sign(Caller.ci(), "node-07", String(ED25519_KEY), "").value(), SshRefusal.SSH_REFUSAL_FORBIDDEN)
    assert_equal(world.revoke(Caller.anonymous(), "operator", 0).value(), SshRefusal.SSH_REFUSAL_UNAUTHORIZED)
    assert_equal(world.revoke(Caller.ci(), "operator", 0).value(), SshRefusal.SSH_REFUSAL_FORBIDDEN)
    var bare = Optional[Signing[Watched, Watching]]()
    var caller = operator_caller()
    var refused = False
    try:
        _ = ssh_sign_user_cert(bare, caller, SignUserCertRequest(String(), String(), String()), world.hosts)
    except why:
        refused = why.number == SshRefusal.SSH_REFUSAL_NOT_CONFIGURED
    assert_true(refused)
    refused = False
    try:
        _ = ssh_revoke(bare, caller, RevokeRequest("operator", 0))
    except why:
        refused = why.number == SshRefusal.SSH_REFUSAL_NOT_CONFIGURED
    assert_true(refused)


# Proves: `Revoke` by an operator the file lists revokes by operator name or by serial and says how many were newly revoked; asking
# again says 0; a name or serial no certificate was made for is `unknown_cert`; both fields, neither, a name that is not a token name
# or a serial of 0 with no name are `invalid_request`; an operator the file does not list may not revoke (`not_permitted`, with its
# line); and a ledger that cannot write is `audit_unavailable`.
# Catches: a revocation by someone no file names, and a request that revokes everything because both fields were empty.
def test_revoking_takes_one_operator_or_one_serial_and_only_from_a_listed_operator() raises:
    var world = _world("revoke")
    assert_true(not world.sign(operator_caller(), "node-07", String(ED25519_KEY), ""))
    assert_true(not world.sign(operator_caller(), "node-08", String(ED25519_KEY), ""))
    assert_equal(ssh_revoke(world.ssh, named("bob"), RevokeRequest("", 1)).revoked, 1)
    assert_equal(ssh_revoke(world.ssh, named("bob"), RevokeRequest("operator", 0)).revoked, 1)
    assert_equal(ssh_revoke(world.ssh, named("bob"), RevokeRequest("operator", 0)).revoked, 0)
    assert_true(not world.revoke(named("bob"), "operator", 0))
    assert_equal(world.revoke(named("bob"), "", 9).value(), SshRefusal.SSH_REFUSAL_UNKNOWN_CERT)
    assert_equal(world.revoke(named("bob"), "nobody", 0).value(), SshRefusal.SSH_REFUSAL_UNKNOWN_CERT)
    assert_equal(world.revoke(named("bob"), "operator", 1).value(), SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    assert_equal(world.revoke(named("bob"), "", 0).value(), SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    assert_equal(world.revoke(named("bob"), "Operator", 0).value(), SshRefusal.SSH_REFUSAL_INVALID_REQUEST)
    assert_equal(world.revoke(named("dave"), "operator", 0).value(), SshRefusal.SSH_REFUSAL_NOT_PERMITTED)
    var lines = denied_lines(world)
    var found = False
    for i in range(len(lines)):
        if lines[i].startswith("dave|") and "not_permitted" in lines[i]:
            found = True
    assert_true(found)
    world.ledger.refuse_next(1)
    assert_equal(world.revoke(named("bob"), "operator", 0).value(), SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE)


# Proves: every refusal of the generated `SshRefusal` has the word the Rust writes into an `ssh_denied` line and the client reads: its
# name in lower case without the prefix; a number the enum does not have is `unspecified`; a refused call prints as its word.
# Catches: a token that differs from the Rust's, which every audit line and every client of the other coordinator would read wrong.
def test_every_refusal_has_its_token() raises:
    var numbers: List[Int] = [
        SshRefusal.SSH_REFUSAL_UNAUTHORIZED,
        SshRefusal.SSH_REFUSAL_FORBIDDEN,
        SshRefusal.SSH_REFUSAL_NOT_PERMITTED,
        SshRefusal.SSH_REFUSAL_INVALID_REQUEST,
        SshRefusal.SSH_REFUSAL_BAD_REASON,
        SshRefusal.SSH_REFUSAL_BAD_KEY,
        SshRefusal.SSH_REFUSAL_UNKNOWN_HOST,
        SshRefusal.SSH_REFUSAL_NOT_CONFIGURED,
        SshRefusal.SSH_REFUSAL_HOST_NOT_LIVE,
        SshRefusal.SSH_REFUSAL_NO_ADDRESS,
        SshRefusal.SSH_REFUSAL_BAD_SERIAL,
        SshRefusal.SSH_REFUSAL_UNKNOWN_CERT,
        SshRefusal.SSH_REFUSAL_TOO_MANY_TUNNELS,
        SshRefusal.SSH_REFUSAL_DRAINING,
        SshRefusal.SSH_REFUSAL_DIAL_FAILED,
        SshRefusal.SSH_REFUSAL_STORE_FAILED,
        SshRefusal.SSH_REFUSAL_AUDIT_UNAVAILABLE,
        SshRefusal.SSH_REFUSAL_NOT_REPORTED,
    ]
    var tokens: List[String] = [
        "unauthorized",
        "forbidden",
        "not_permitted",
        "invalid_request",
        "bad_reason",
        "bad_key",
        "unknown_host",
        "not_configured",
        "host_not_live",
        "no_address",
        "bad_serial",
        "unknown_cert",
        "too_many_tunnels",
        "draining",
        "dial_failed",
        "store_failed",
        "audit_unavailable",
        "not_reported",
    ]
    for i in range(len(numbers)):
        assert_equal(refusal_token(numbers[i]), tokens[i])
        assert_equal(String(SshRefused(numbers[i])), tokens[i])
    assert_equal(refusal_token(SshRefusal.SSH_REFUSAL_UNSPECIFIED), "unspecified")
    assert_equal(refusal_token(999), "unspecified")
    assert_true(SshRefused(1) == SshRefused(1) and SshRefused(1) != SshRefused(2))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
