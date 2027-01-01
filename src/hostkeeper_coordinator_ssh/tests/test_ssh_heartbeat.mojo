# =============================================================================
# test_ssh_heartbeat.mojo -- the access a heartbeat is answered with and the report a daemon sends of it (ssh_heartbeat.mojo).
# =============================================================================
#
# Proves that ssh_heartbeat.mojo keeps what crates/hostkeeper-coordinator/src/ssh_heartbeat_tests.rs pins.
#
# Ports, under their Rust names: `nothing_is_sent_without_the_feature_on_both_sides_and_a_ca`,
# `a_fleet_host_is_sent_both_keys_its_principal_login_policy_and_serials`, `a_mac_is_sent_the_macs_login_user`,
# `the_password_policy_of_the_flag_is_sent`, `a_control_plane_host_is_sent_only_the_control_plane_key_or_the_revert`,
# `the_generation_is_pinned_and_changes_with_every_field`, `the_access_is_sent_until_the_host_reports_its_generation_and_again_after_a_change`,
# `a_host_that_is_not_enrolled_or_cannot_be_read_is_sent_nothing`, `a_report_that_keeps_the_rules_is_kept_as_it_is`,
# `an_unknown_state_is_kept_as_other`, `the_detail_is_cut_at_128_bytes_on_a_character_boundary`, `a_report_that_breaks_a_rule_is_dropped`,
# `the_last_report_is_kept_and_a_bad_one_is_dropped_counted_and_the_last_one_kept` and `a_forgotten_host_has_no_report`.
# Not here: `the_feature_is_advertised` is the api's listing of features (H14); `the_generation_is_the_same_on_two_coordinators_of_one_configuration`
# is the pinned value of the first test (the generation has no input but the fields); `an_expired_certificates_serial_leaves_the_list` and
# `a_ledger_failure_sends_nothing_for_that_heartbeat` are the ledger's (test_ssh_ledger: `revoked_serials`); `a_retired_host_has_no_report`
# needs the retirement of a host, which is `EnrolledSeams`'.
# Differences: the coordinator is the groups package's `GroupsRig` over the fake backend; a dropped report is read as the count under `ssh`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.testing import heartbeat_request, who
from hostkeeper_coordinator_groups.testing import GroupsRig
from hostkeeper_proto.agent import HeartbeatRequest, ServiceBeat, SshAccess, SshReport
from hostkeeper_wire import HostId

from hostkeeper_coordinator_ssh.ssh_heartbeat import FACT, FEATURE, SshReports, access_of, announces, generation, hear_ssh_report, kept, ssh_access_for
from hostkeeper_coordinator_ssh.ssh_ledger import Issue, Revocation
from hostkeeper_coordinator_ssh.ssh_sign import PasswordAuth
from hostkeeper_coordinator_ssh.ssh_testing_rig import Tune, World, OPERATORS


def _request(features: List[String], report: Optional[SshReport]) -> HeartbeatRequest:
    var request = heartbeat_request(features.copy(), List[String](), List[ServiceBeat](), Optional[UInt64]())
    request.ssh = report.copy()
    return request^


def _announcing(report: Optional[SshReport]) -> HeartbeatRequest:
    var features = List[String]()
    features.append(String(FEATURE))
    return _request(features, report)


def _applied(generation: UInt64) -> SshReport:
    return SshReport(generation, "applied", List[String](), "")


def _fingerprint() -> String:
    return "SHA256:" + String("A") * 43


def _pinned() -> SshAccess:
    var keys = List[String]()
    keys.append("ssh-ed25519 AAAA1")
    keys.append("ssh-ed25519 AAAA2")
    var serials = List[UInt64]()
    serials.append(3)
    serials.append(9)
    return SshAccess(0, True, keys^, "root", "hk-host-node-07", "keep", serials^)


def _world() raises -> World:
    return World("heartbeat", Optional[String](String(OPERATORS)), Tune())


def _advertising() raises -> GroupsRig:
    return GroupsRig()


def _sent(mut rig: GroupsRig, world: World, reports: SshReports, host: String, request: HeartbeatRequest) raises -> Optional[SshAccess]:
    return ssh_access_for(rig.c, reports, world.ssh, world.hosts, who(host, "daemon"), request)


def _got(mut rig: GroupsRig, world: World, reports: SshReports, host: String, request: HeartbeatRequest) raises -> SshAccess:
    var found = _sent(rig, world, reports, host, request)
    return found.take()


# Catches: a generation that changes with the code (every host would apply its access again), one that ignores a field (a host would not be
# sent the change), and fields that run together.
def test_the_generation_is_pinned_and_changes_with_every_field() raises:
    """Proves: the generation of a fixed access is 16467899284743012834 (made outside this code), does not depend on the access' own
    generation, and any change of `enabled`, a key, the order of the keys, the login user, the principal, the policy or a serial changes it."""
    var base = _pinned()
    assert_equal(generation(base), UInt64(16_467_899_284_743_012_834))
    base.generation = 77
    assert_equal(generation(base), UInt64(16_467_899_284_743_012_834))
    var changed = List[UInt64]()
    var a = _pinned()
    a.enabled = False
    changed.append(generation(a))
    var b = _pinned()
    b.ca_public_keys[1] = "ssh-ed25519 AAAA3"
    changed.append(generation(b))
    var c = _pinned()
    var swap = c.ca_public_keys[0].copy()
    c.ca_public_keys[0] = c.ca_public_keys[1].copy()
    c.ca_public_keys[1] = swap^
    changed.append(generation(c))
    var d = _pinned()
    d.login_user = "admin"
    changed.append(generation(d))
    var e = _pinned()
    e.principal = "hk-host-node-08"
    changed.append(generation(e))
    var f = _pinned()
    f.password_auth = "off"
    changed.append(generation(f))
    var g = _pinned()
    g.revoked_serials.append(10)
    changed.append(generation(g))
    var h = _pinned()
    h.ca_public_keys[0] = "ssh-ed25519 AAAA"
    h.ca_public_keys[1] = "1ssh-ed25519 AAAA2"
    changed.append(generation(h))
    for i in range(len(changed)):
        assert_true(changed[i] != UInt64(16_467_899_284_743_012_834))
        for j in range(i):
            assert_true(changed[i] != changed[j])


# Catches: a feature acted on when only one side has it, and a coordinator with no CA sending an access.
def test_nothing_is_sent_without_the_feature_on_both_sides_and_a_ca() raises:
    """Proves: no access is sent to a daemon that did not announce the feature, by a coordinator that does not advertise it, or one that holds no CA."""
    var world = _world()
    var rig = _advertising()
    var reports = SshReports()
    assert_true(Bool(_sent(rig, world, reports, "node-07", _announcing(Optional[SshReport]()))))
    assert_false(Bool(_sent(rig, world, reports, "node-07", _request(List[String](), Optional[SshReport]()))))
    var plain = GroupsRig()
    plain.c.core.features = List[String]()
    assert_false(Bool(_sent(plain, world, reports, "node-07", _announcing(Optional[SshReport]()))))
    world.ssh = Optional[type_of(world.ssh.value())]()
    assert_false(Bool(_sent(rig, world, reports, "node-07", _announcing(Optional[SshReport]()))))
    assert_true(announces(_announcing(Optional[SshReport]())))
    assert_false(announces(_request(List[String](), Optional[SshReport]())))


# Catches: a fleet host sent a key of the control plane, a missing next key during a rotation, or a wrong principal, user or serials.
def test_a_fleet_host_is_sent_both_keys_its_principal_login_policy_and_serials() raises:
    """Proves: a fleet host is sent both fleet CA lines, `hk-host-<id>`, the Linux account, the policy `keep`, enabled, and the generation of those fields."""
    var world = _world()
    var rig = _advertising()
    var sent = _got(rig, world, SshReports(), "node-07", _announcing(Optional[SshReport]()))
    assert_true(sent.enabled)
    assert_equal(len(sent.ca_public_keys), 2)
    assert_equal(sent.ca_public_keys[0], world.fleet[0])
    assert_equal(sent.ca_public_keys[1], world.fleet[1])
    assert_equal(sent.principal, "hk-host-node-07")
    assert_equal(sent.login_user, "root")
    assert_equal(sent.password_auth, "keep")
    assert_equal(len(sent.revoked_serials), 0)
    assert_equal(sent.generation, generation(sent))


# Catches: the revoked serials of a host left out, so the host still accepts the certificate.
def test_the_serials_of_the_hosts_revoked_certificates_are_sent() raises:
    """Proves: a certificate revoked for the host is in the access, so the generation changes and the host is sent it again."""
    var world = _world()
    var rig = _advertising()
    var reports = SshReports()
    var before = _got(rig, world, reports, "node-07", _announcing(Optional[SshReport]()))
    var serial = world.ledger.issue(Issue("operator", Optional[String](), "node-07", "SHA256:abc", 3600, "")).serial
    _ = world.ledger.revoke("operator", Revocation.of_serial(serial))
    var after = _got(rig, world, reports, "node-07", _announcing(Optional[SshReport]()))
    assert_equal(len(after.revoked_serials), 1)
    assert_equal(after.revoked_serials[0], serial)
    assert_true(after.generation != before.generation)


# Catches: a host that holds no ssh account sent root's.
def test_a_mac_is_sent_the_macs_login_user() raises:
    """Proves: a host enrolled as a Mac is sent the account of the flag for Macs, and a Linux host the one for Linux."""
    var world = _world()
    world.hosts.hosts[0].claims.mac_serial = "C02X"
    var rig = _advertising()
    var sent = _got(rig, world, SshReports(), "node-07", _announcing(Optional[SshReport]()))
    assert_equal(sent.login_user, "admin")
    var linux = _got(rig, world, SshReports(), "node-08", _announcing(Optional[SshReport]()))
    assert_equal(linux.login_user, "root")


# Catches: the policy not reaching the host, or reaching it as the flag's spelling.
def test_the_password_policy_of_the_flag_is_sent() raises:
    """Proves: the password policy `off` of the signing is sent as `off`."""
    var world = _world()
    world.ssh.value().password_auth = PasswordAuth.OFF
    var rig = _advertising()
    var sent = _got(rig, world, SshReports(), "node-07", _announcing(Optional[SshReport]()))
    assert_equal(sent.password_auth, "off")


# Catches: a control-plane host sent the fleet keys, and one with no key sent a key or nothing (it must be told to revert).
def test_a_control_plane_host_is_sent_only_the_control_plane_key_or_the_revert() raises:
    """Proves: the control-plane host `nuc` is sent the control-plane CA line alone; with no control-plane key it is sent `enabled = false` and no key; a given public file wins."""
    var world = _world()
    var rig = _advertising()
    var sent = _got(rig, world, SshReports(), "nuc", _announcing(Optional[SshReport]()))
    assert_true(sent.enabled)
    assert_equal(len(sent.ca_public_keys), 1)
    assert_equal(sent.ca_public_keys[0], world.control_plane)
    world.ssh.value().control_plane_public = Optional[String]("ssh-ed25519 AAAAPUBLIC")
    var public = _got(rig, world, SshReports(), "nuc", _announcing(Optional[SshReport]()))
    assert_equal(public.ca_public_keys[0], "ssh-ed25519 AAAAPUBLIC")
    var bare = World("heartbeat_bare", Optional[String](String(OPERATORS)), _no_plane())
    var revert = _got(rig, bare, SshReports(), "nuc", _announcing(Optional[SshReport]()))
    assert_false(revert.enabled)
    assert_equal(len(revert.ca_public_keys), 0)


def _no_plane() -> Tune:
    var tune = Tune()
    tune.no_control_plane_key = True
    return tune^


# Catches: an access sent forever, one never sent again after a change, and a host told to apply what it applied.
def test_the_access_is_sent_until_the_host_reports_its_generation_and_again_after_a_change() raises:
    """Proves: the access is sent while the host's report holds another generation (none, 0, an older), not once the report holds this one, and again when a key changes."""
    var world = _world()
    var rig = _advertising()
    var reports = SshReports()
    var first = _got(rig, world, reports, "node-07", _announcing(Optional[SshReport]()))
    hear_ssh_report(reports, rig.c, who("node-07", "daemon"), _announcing(Optional[SshReport](_applied(first.generation + 1))))
    assert_true(Bool(_sent(rig, world, reports, "node-07", _announcing(Optional[SshReport]()))))
    hear_ssh_report(reports, rig.c, who("node-07", "daemon"), _announcing(Optional[SshReport](_applied(first.generation))))
    assert_false(Bool(_sent(rig, world, reports, "node-07", _announcing(Optional[SshReport]()))))
    world.ssh.value().fleet.pop()
    var changed = _got(rig, world, reports, "node-07", _announcing(Optional[SshReport]()))
    assert_true(changed.generation != first.generation)
    assert_equal(len(changed.ca_public_keys), 1)
    var same = access_of(world.ssh.value(), "node-07", world.hosts.hosts[0], List[UInt64]())
    assert_equal(same.generation, changed.generation)


# Catches: an access sent to a host the coordinator does not know, or a store failure that fails the heartbeat.
def test_a_host_that_is_not_enrolled_or_cannot_be_read_is_sent_nothing() raises:
    """Proves: an unknown host, and any host while the enrollment store is down, are sent no access."""
    var world = _world()
    var rig = _advertising()
    assert_false(Bool(_sent(rig, world, SshReports(), "stranger", _announcing(Optional[SshReport]()))))
    world.hosts.fail = True
    assert_false(Bool(_sent(rig, world, SshReports(), "node-07", _announcing(Optional[SshReport]()))))
    world.hosts.fail = False
    world.ledger.refuse_next(1_000_000)
    assert_false(Bool(_sent(rig, world, SshReports(), "node-07", _announcing(Optional[SshReport]()))))
    world.ledger.refuse_next(0)
    assert_true(Bool(_sent(rig, world, SshReports(), "node-07", _announcing(Optional[SshReport]()))))


def _full() -> SshReport:
    var prints = List[String]()
    prints.append(_fingerprint())
    prints.append("SHA256:" + String("b") * 43)
    return SshReport(5, "applied", prints^, "sshd reloaded")


# Catches: a good report changed on the way in.
def test_a_report_that_keeps_the_rules_is_kept_as_it_is() raises:
    """Proves: a report with a known state, 2 fingerprints and a short detail is kept whole, and every state of the closed set is kept."""
    var maybe = kept(_full())
    var kept_one = maybe.take()
    assert_equal(kept_one.applied_generation, UInt64(5))
    assert_equal(kept_one.state, "applied")
    assert_equal(len(kept_one.host_key_fingerprints), 2)
    assert_equal(kept_one.detail, "sshd reloaded")
    var states = List[String]()
    for state in ["applied", "disabled", "needs_full_disk_access", "blocked_by_allow_list", "sshd_missing", "no_include", "config_invalid", "reload_failed", "would_lock_out", "no_login_user", "cert_login_not_possible", "shadowed_by_stock", "blocked_by_access_group", "unsupported"]:
        states.append(String(state))
    assert_equal(len(states), 14)
    for i in range(len(states)):
        var said = _full()
        said.state = states[i].copy()
        assert_equal(kept(said).value().state, states[i])


# Catches: a state a future daemon invents reaching the operator's view as it is.
def test_an_unknown_state_is_kept_as_other() raises:
    """Proves: a state outside the closed set, and an empty one, is kept as `other`."""
    var said = _full()
    said.state = "something_new"
    assert_equal(kept(said).value().state, "other")
    said.state = ""
    assert_equal(kept(said).value().state, "other")


# Catches: a detail that grows without bound, or cut inside a character.
def test_the_detail_is_cut_at_128_bytes_on_a_character_boundary() raises:
    """Proves: a detail of 200 ASCII bytes is cut to 128, one whose 128th byte is inside a 2-byte character is cut before the character, and 128 exactly is kept."""
    var said = _full()
    said.detail = String("x") * 200
    assert_equal(kept(said).value().detail.byte_length(), 128)
    said.detail = String("x") * 127 + "\u00e9" + "tail"
    assert_equal(kept(said).value().detail, String("x") * 127)
    said.detail = String("x") * 128
    assert_equal(kept(said).value().detail, String("x") * 128)


# Catches: a report a daemon can use to fill the coordinator's memory or the operator's view.
def test_a_report_that_breaks_a_rule_is_dropped() raises:
    """Proves: a state of 33 bytes, 9 fingerprints, and a fingerprint of the wrong prefix, length or alphabet are each dropped; 32 bytes and 8 fingerprints are kept."""
    var long = _full()
    long.state = String("s") * 33
    assert_false(Bool(kept(long)))
    var edge = _full()
    edge.state = String("s") * 32
    assert_true(Bool(kept(edge)))
    var many = _full()
    many.host_key_fingerprints = List[String]()
    for _ in range(9):
        many.host_key_fingerprints.append(_fingerprint())
    assert_false(Bool(kept(many)))
    many.host_key_fingerprints.pop()
    assert_true(Bool(kept(many)))
    for bad in ["MD5:" + String("A") * 43, "SHA256:" + String("A") * 42, "SHA256:" + String("A") * 44, "SHA256:" + String("!") * 43, ""]:
        var said = _full()
        said.host_key_fingerprints[0] = String(bad)
        assert_false(Bool(kept(said)))


# Catches: a bad report that replaces a good one, or one that is not counted.
def test_the_last_report_is_kept_and_a_bad_one_is_dropped_counted_and_the_last_one_kept() raises:
    """Proves: the report of an announcing daemon replaces the last, none sent is the empty report, a bad one is counted under `ssh` and the last is kept, a daemon that did not announce is ignored and another host has none."""
    assert_equal(String(FACT), "ssh")
    var rig = _advertising()
    var reports = SshReports()
    var id = HostId.parse("node-07")
    hear_ssh_report(reports, rig.c, who("node-07", "daemon"), _announcing(Optional[SshReport](_full())))
    assert_equal(reports.report_of(id).value().detail, "sshd reloaded")
    hear_ssh_report(reports, rig.c, who("node-07", "daemon"), _announcing(Optional[SshReport](_applied(8))))
    assert_equal(reports.report_of(id).value().applied_generation, UInt64(8))
    var bad = _full()
    bad.state = String("s") * 40
    hear_ssh_report(reports, rig.c, who("node-07", "daemon"), _announcing(Optional[SshReport](bad^)))
    assert_equal(reports.report_of(id).value().applied_generation, UInt64(8))
    assert_equal(rig.c.core.extras_dropped(FACT), UInt64(1))
    hear_ssh_report(reports, rig.c, who("node-07", "daemon"), _request(List[String](), Optional[SshReport](_full())))
    assert_equal(reports.report_of(id).value().applied_generation, UInt64(8))
    assert_equal(rig.c.core.extras_dropped(FACT), UInt64(1))
    hear_ssh_report(reports, rig.c, who("node-07", "daemon"), _announcing(Optional[SshReport]()))
    assert_equal(reports.report_of(id).value().applied_generation, UInt64(0))
    assert_equal(reports.report_of(id).value().state, "")
    assert_false(Bool(reports.report_of(HostId.parse("node-08"))))


# Catches: a retired host that keeps a report, or a copy of the table that does not see the note.
def test_a_forgotten_host_has_no_report() raises:
    """Proves: a forgotten host has no report, another host keeps its own, and a copy of the table shares the notes."""
    var reports = SshReports()
    var copy = reports.copy()
    copy.note(HostId.parse("node-07"), _applied(1))
    copy.note(HostId.parse("node-08"), _applied(2))
    assert_equal(reports.report_of(HostId.parse("node-07")).value().applied_generation, UInt64(1))
    reports.forget(HostId.parse("node-07"))
    reports.forget(HostId.parse("stranger"))
    assert_false(Bool(copy.report_of(HostId.parse("node-07"))))
    assert_equal(copy.report_of(HostId.parse("node-08")).value().applied_generation, UInt64(2))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
