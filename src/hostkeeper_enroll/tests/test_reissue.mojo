# =============================================================================
# test_reissue.mojo -- a certificate in the pki directory that is not what the
# coordinator's CA issues now: renewed with the host's key at the first step of
# the daemon when it can authenticate a renewal; returned with `renewal_of` and
# the same key when it cannot. A coordinator that answers the same again is asked
# once per generation.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/reissue.rs, all 10 tests,
# under the Rust names. The Rust closures that make the coordinator issue other
# extensions are `IssueSpec.cert` here. The Rust helper `dns_names` decodes the
# certificate; here it reads the DNS entries of the subject alternative name from
# the DER (all lengths are short in these certificates).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import mkdir_p, read_file, read_text, symlink
from hostkeeper_enroll.testcerts import (
    CertSpec,
    Extn,
    HOST_ROLE_URI,
    NameAttr,
    T0,
    TestCa,
    WEEK,
    critical,
    eku,
    eku_client,
    eku_server,
    host_san,
    name_of,
    oid_client_auth,
    oid_server_auth,
    oid_subject_alt_name,
    san,
)

from hostkeeper_enroll._certs import pem_certificates
from hostkeeper_enroll.key import HostKey
from hostkeeper_enroll.enroller_types import EnrollError, Enrollment, Outcome
from hostkeeper_enroll.fakes import (
    Action,
    HOST,
    ScriptedHooks,
    World,
    WorldEnroller,
    failure,
    host_key,
    identity_of,
    pkcs8,
    write_private,
    write_text,
)
from hostkeeper_enroll.fakes_coordinator import IssueSpec, csr_spki
from hostkeeper_enroll.renewal import RenewalState
from hostkeeper_enroll.wire import HostId, Reason


def _older_profile() -> List[Extn]:
    """The extensions of a host certificate before the CA named the host by a DNS name: the host-role URI alone, and
    client authentication."""
    var out = List[Extn]()
    out.append(san([String(HOST_ROLE_URI)], List[String]()))
    out.append(eku_client())
    return out^


def _issuing(world: World, var extensions: List[Extn]):
    """A coordinator's CA that issues `extensions` instead of its profile's, for the request's key."""
    var spec = CertSpec.proper(String(HOST), T0)
    spec.extensions = extensions^
    var issue = IssueSpec()
    issue.cert = Optional[CertSpec](spec^)
    world.coordinator.set_issue(Optional[IssueSpec](issue^))


def _restarted_after(world: World, var extensions: List[Extn]) raises -> WorldEnroller:
    """The host enrolled by a coordinator that issued `extensions`, and the daemon started again (a new enroller on the
    same pki directory) against one that issues its profile, one second later."""
    _issuing(world, extensions^)
    _ = world.enrolled()
    world.coordinator.set_issue(Optional[IssueSpec]())
    world.set_now(T0 + 1)
    return world.open()


def _held_by_hand(world: World, key_byte: UInt8, cert_pem: String, ca_pem: String) raises:
    """The pki directory of a host enrolled by hand: generation 1 holds `cert_pem`, the bundle `ca_pem` and the key. The
    coordinator holds no request of that key yet, so a return waits for an operator."""
    var pki = world.pki()
    var gen1 = pki + "/gen-1"
    mkdir_p(gen1)
    write_text(pki + "/SCHEMA", "1\n")
    write_text(gen1 + "/cert.pem", cert_pem)
    write_text(gen1 + "/ca.pem", ca_pem)
    write_private(gen1 + "/key", Span(pkcs8(key_byte)))
    write_text(gen1 + "/COMPLETE", "")
    symlink("gen-1", pki + "/current")


def _host_leaf(ca: TestCa, key_byte: UInt8, var extensions: List[Extn]) raises -> String:
    """A certificate of the host for the key, signed by `ca`, valid for a week from `T0`."""
    var spki = host_key(key_byte).spki_der()
    return ca.leaf(Span(spki), CertSpec(name_of("CN=host:" + String(HOST)), extensions^, T0))


def _dns_names(world: World, generation: UInt64) raises -> List[String]:
    """The DNS names of the certificate of generation `generation`."""
    var pem = read_text(world.pki() + "/gen-" + String(generation) + "/cert.pem")
    var der = pem_certificates(pem)[0].copy()
    var out = List[String]()
    var oid = [UInt8(0x55), 0x1D, 0x11]
    var at = -1
    for i in range(len(der) - 3):
        if der[i] == oid[0] and der[i + 1] == oid[1] and der[i + 2] == oid[2]:
            at = i + 3
            break
    if at < 0:
        return out^
    # An optional critical BOOLEAN, then OCTET STRING { SEQUENCE { entries } }.
    if der[at] == 0x01:
        at += 3
    var end = at + 2 + Int(der[at + 1])
    at += 4
    if der[at - 2] != 0x30:
        return out^
    while at < end:
        var tag = der[at]
        var length = Int(der[at + 1])
        if tag == 0x82:
            out.append(String(unsafe_from_utf8=Span(der)[at + 2 : at + 2 + length]))
        at += 2 + length
    return out^


def _key_of(world: World, generation: UInt64) raises -> List[UInt8]:
    """The key of generation `generation`, PKCS#8 DER."""
    return read_file(world.pki() + "/gen-" + String(generation) + "/key")


def _renewed(outcome: Outcome) raises -> UInt64:
    """The generation `outcome` renewed to."""
    if outcome.kind != Outcome.RENEWED:
        raise Error("not renewed: " + String(outcome))
    return outcome.identity.value().generation


def _undecodable_san() -> Extn:
    """A subject alternative name extension whose value is not a `SubjectAltName`."""
    return Extn(oid_subject_alt_name(), False, [UInt8(0x05), 0x00])


# Proves a certificate issued before the CA named the host by a DNS name is not kept until the middle of its validity: the
# first step of the daemon started again, one second into the certificate's week and before any sleep, renews it signed by
# the key the host holds; the new generation names the host id as its DNS name and keeps the key; the step after it renews
# nothing. Catches an older-profile certificate kept to the middle of its validity.
def test_a_certificate_without_the_host_dns_name_is_renewed_at_start() raises:
    var world = World.new("reissue-no-dns")
    var enroller = _restarted_after(world, _older_profile())
    var renewal = RenewalState()
    var hooks = ScriptedHooks(world, 1, List[Action](), renewal.copy())
    enroller.run_loop(hooks, renewal)
    assert_true(hooks.lines == ["renewed the certificate of host:" + String(HOST) + " (generation 2)"])
    assert_equal(len(world.sleeps()), 1, "one step, then its sleep")
    var renews = world.coordinator.renews()
    assert_equal(len(renews), 1)
    assert_equal(renews[0].host_id.as_str(), HOST)
    assert_true(csr_spki(Span(renews[0].csr_der)) == HostKey.from_pkcs8(Span(_key_of(world, 1))).spki_der())
    assert_true(_dns_names(world, 1) == List[String]())
    assert_true(_dns_names(world, 2) == [String(HOST)])
    assert_true(_key_of(world, 2) == _key_of(world, 1), "the key is kept")
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 1)


# Proves DNS names are compared strictly: a certificate with no subject alternative name, one whose DNS name is another
# host's, one that adds a second DNS name to the host id, and one whose subject alternative name does not decode are each
# renewed at the first step, and the new generation names the host id alone. Catches DNS names compared loosely.
def test_dns_names_other_than_the_host_id_alone_are_renewed_at_start() raises:
    for which in range(4):
        var name = "reissue-case-" + String(which)
        var extensions = List[Extn]()
        if which == 0:
            extensions.append(eku_client())
        elif which == 1:
            extensions.append(san([String(HOST_ROLE_URI)], [String("web-2")]))
            extensions.append(eku_client())
        elif which == 2:
            extensions.append(san([String(HOST_ROLE_URI)], [String(HOST), "web-1-extra"]))
            extensions.append(eku_client())
        else:
            extensions.append(_undecodable_san())
            extensions.append(eku_client())
        var world = World.new(name)
        var enroller = _restarted_after(world, extensions^)
        assert_equal(_renewed(enroller.run_once()), 2, name)
        assert_true(_dns_names(world, 2) == [String(HOST)], name)
        assert_true(enroller.run_once() == Outcome.idle(), name)
        assert_equal(len(world.coordinator.renews()), 1, name)


# Proves the extended key usage is checked for more than client authentication: a certificate that also allows server
# authentication is renewed at the first step, with the host's key. Catches an extended key usage checked only for client
# authentication.
def test_an_extended_key_usage_beyond_client_authentication_is_renewed_at_start() raises:
    var world = World.new("reissue-eku")
    var extensions = List[Extn]()
    extensions.append(host_san(String(HOST)))
    extensions.append(eku([oid_client_auth(), oid_server_auth()]))
    var enroller = _restarted_after(world, extensions^)
    assert_equal(_renewed(enroller.run_once()), 2)
    assert_true(_key_of(world, 2) == _key_of(world, 1))
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 1)


# Proves a certificate as the CA issues it is not renewed early, and a host-role URI is not taken for part of the profile
# (its prefix is the coordinator's setting): after a restart, a certificate of the profile, and one with the DNS name and no
# URI, are not renewed at the first step nor one second before the middle of their validity, and are renewed at the middle
# as before. Catches a certificate renewed early although it is as the CA issues it.
def test_a_certificate_as_the_ca_issues_it_is_not_renewed_before_its_middle() raises:
    for which in range(2):
        var name = "reissue-as-issued-" + String(which)
        var extensions = List[Extn]()
        if which == 0:
            extensions.append(host_san(String(HOST)))
        else:
            extensions.append(san(List[String](), [String(HOST)]))
        extensions.append(eku_client())
        var world = World.new(name)
        var enroller = _restarted_after(world, extensions^)
        assert_true(enroller.run_once() == Outcome.idle(), name)
        world.set_now(T0 + WEEK // 2 - 1)
        assert_true(enroller.run_once() == Outcome.idle(), name)
        assert_equal(len(world.coordinator.renews()), 0, name)
        world.set_now(T0 + WEEK // 2)
        assert_equal(_renewed(enroller.run_once()), 2, name)


# Proves a certificate that cannot authenticate a renewal does not stop every step nor go over a connection the coordinator
# refuses: a certificate of another CA (with that CA's bundle, or beside the pinned one, or naming the pinned CA but signed
# by another) and one without client authentication each return at the first step with the same key, `renewal_of` the
# host and no `Renew`; the enrollment still reads the generation as not the host's; once approved the new generation is of
# the pinned CA, keeps the key, and is used. Catches a certificate of another CA that stops every step, or is renewed.
def test_a_certificate_of_another_ca_returns_with_its_key_at_start() raises:
    var names = ["reissue-other-ca", "reissue-other-issuer", "reissue-not-signed", "reissue-server-only"]
    for which in range(4):
        var name = names[which]
        var world = World.new(name)
        var pinned = world.coordinator.test_ca()
        assert_true(world.coordinator.ca_der() == pinned.der, "the pinned CA")
        var other = TestCa.new(0x5B)
        var profile = List[Extn]()
        profile.append(host_san(String(HOST)))
        profile.append(eku_client())
        var cert_pem = String()
        var ca_pem = String()
        if which == 0:
            cert_pem = _host_leaf(other, 0x44, profile^)
            ca_pem = other.pem.copy()
        elif which == 1:
            cert_pem = _host_leaf(other, 0x44, profile^)
            ca_pem = pinned.pem.copy()
        elif which == 2:
            var spec = CertSpec(name_of("CN=host:" + String(HOST)), profile^, T0)
            spec.issuer = Optional[List[NameAttr]](name_of("CN=hostkeeper test CA 112"))
            cert_pem = other.leaf(Span(host_key(0x44).spki_der()), spec)
            ca_pem = pinned.pem.copy()
        else:
            var server = List[Extn]()
            server.append(host_san(String(HOST)))
            server.append(eku_server())
            cert_pem = _host_leaf(pinned, 0x44, server^)
            ca_pem = pinned.pem.copy()
        _held_by_hand(world, 0x44, cert_pem, ca_pem)
        var enroller = world.open()
        assert_true(enroller.run_once() == Outcome.pending(), name)
        assert_equal(len(world.coordinator.renews()), 0, name)
        var enrolls = world.coordinator.enrolls()
        assert_equal(len(enrolls), 1, name)
        assert_true(enrolls[0].renewal_of == HostId.new(String(HOST)), name)
        assert_true(csr_spki(Span(enrolls[0].csr_der)) == host_key(0x44).spki_der(), name)
        assert_true(enroller.run_once() == Outcome.pending(), name)
        assert_equal(len(world.coordinator.enrolls()), 1, name + ": posted once")
        assert_true(
            enroller.enrollment()
            == Enrollment.unreadable("the pki directory's generation 1 is not a certificate and key of this host"),
            name,
        )
        world.coordinator.approve(String(HOST))
        var returned = enroller.run_once()
        assert_equal(returned.kind, Outcome.ENROLLED, name + ": not returned")
        assert_equal(identity_of(returned).generation, 2, name)
        assert_true(_key_of(world, 2) == pkcs8(0x44), name + ": the key is kept")
        assert_true(_dns_names(world, 2) == [String(HOST)], name)
        assert_true(enroller.run_once() == Outcome.idle(), name)
        assert_equal(enroller.enrollment().kind, Enrollment.ENROLLED, name)


# Proves a coordinator that still issues the older profile is asked once per generation: the first step renews once, the
# steps after it renew nothing, the new generation renews at its own middle as before (and not again after it), and a
# daemon started again asks once more. Catches an enroller that renews at every step.
def test_a_coordinator_that_still_issues_the_older_profile_is_asked_once_per_generation() raises:
    var world = World.new("reissue-old-coordinator")
    var enroller = _restarted_after(world, _older_profile())
    _issuing(world, _older_profile())
    assert_equal(_renewed(enroller.run_once()), 2)
    assert_true(_dns_names(world, 2) == List[String]())
    for _ in range(3):
        assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 1)
    world.set_now(T0 + 1 + WEEK // 2)
    assert_equal(_renewed(enroller.run_once()), 3)
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 2)
    _ = enroller^
    var again = world.open()
    assert_equal(_renewed(again.run_once()), 4)
    assert_true(again.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 3)


# Proves a refused early renewal is not asked again at every step: after the coordinator refuses it, the steps before the
# middle renew nothing, and at the middle the renewal is asked as it always was. Catches a refused early renewal asked
# again before the middle.
def test_a_refused_early_renewal_is_not_asked_again_before_the_middle() raises:
    var world = World.new("reissue-refused")
    var enroller = _restarted_after(world, _older_profile())
    world.coordinator.set_renew_refusal(Reason.new(String("denied")))
    var refused = failure(enroller)
    assert_equal(refused.kind, EnrollError.RENEW_REFUSED)
    assert_equal(refused.reason.value().as_str(), "denied")
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 1)
    world.set_now(T0 + WEEK // 2)
    var again = failure(enroller)
    assert_equal(again.kind, EnrollError.RENEW_REFUSED)
    assert_equal(len(world.coordinator.renews()), 2)


# Proves an early renewal is not given up when the coordinator cannot be reached (as while it is updated in the same roll):
# the step fails, and the next step, once the coordinator is back, renews. Catches an early renewal given up for good.
def test_an_early_renewal_that_cannot_reach_the_coordinator_is_tried_at_the_next_step() raises:
    var world = World.new("reissue-down")
    var enroller = _restarted_after(world, _older_profile())
    world.coordinator.set_down(Optional[String]("connection refused"))
    assert_equal(failure(enroller).kind, EnrollError.TRANSPORT)
    world.coordinator.set_down(Optional[String]())
    assert_equal(_renewed(enroller.run_once()), 2)
    assert_true(_dns_names(world, 2) == [String(HOST)])


# Proves an expired certificate of the older profile is not sent to `Renew`, which it can no longer authenticate: it returns
# with `renewal_of` the host, as any expired certificate does. Catches an expired certificate sent to `Renew`.
def test_an_expired_certificate_of_the_older_profile_returns_rather_than_renews() raises:
    var world = World.new("reissue-expired")
    var enroller = _restarted_after(world, _older_profile())
    world.set_now(T0 + WEEK + 1)
    assert_true(enroller.run_once() == Outcome.pending())
    assert_equal(len(world.coordinator.renews()), 0)
    var enrolls = world.coordinator.enrolls()
    assert_true(enrolls[len(enrolls) - 1].renewal_of == HostId.new(String(HOST)))


# Proves a refusal is not taken for a return when it is for anything but the CA or client authentication: a certificate of
# the pinned CA for the host's key with a subject alternative name marked critical, which the daemon does not read, is not
# the host's, and the step stops with nothing sent. Catches every refusal taken for a return.
def test_a_certificate_refused_for_another_reason_stops_the_step() raises:
    var world = World.new("reissue-critical-san")
    var pinned = world.coordinator.test_ca()
    var extensions = List[Extn]()
    extensions.append(critical(host_san(String(HOST))))
    extensions.append(eku_client())
    _held_by_hand(world, 0x44, _host_leaf(pinned, 0x44, extensions^), pinned.pem)
    var enroller = world.open()
    var stopped = failure(enroller)
    assert_equal(stopped.kind, EnrollError.CORRUPT)
    assert_equal(stopped.generation, 1)
    assert_equal(len(world.coordinator.enrolls()), 0)
    assert_equal(len(world.coordinator.renews()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
