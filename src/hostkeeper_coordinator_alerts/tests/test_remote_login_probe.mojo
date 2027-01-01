# =============================================================================
# test_remote_login_probe.mojo -- the rules a Remote Login probe keeps, and what the coordinator keeps, shows and forgets of it
# (remote_login_probe.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/remote_login_probe_tests.rs: `a_probe_of_at_most_24_steps_keeps_the_rules`,
# `a_step_name_is_1_to_64_bytes_of_lower_case_digits_and_underscore`, `a_bad_character_at_the_end_of_a_name_breaks_the_rules`,
# `one_bad_step_among_good_ones_breaks_the_rules_of_the_probe`, `a_step_has_at_most_8_arguments`, `an_argument_is_at_most_4096_bytes`,
# `stdout_is_at_most_4096_bytes`, `stderr_is_at_most_4096_bytes`, `an_error_text_is_at_most_4096_bytes`,
# `the_text_bound_counts_bytes_not_characters`, `show_fills_in_the_probe_of_the_host_and_of_no_other`,
# `forget_drops_the_probe_of_that_host_alone` and `a_released_host_has_its_probe_forgotten` (through `forget`, which `forget_host` calls).
#
# Not ported: grpc/tests/remote_login_probe.rs: it drives the transport (step H11's).
#
# New: `a_heard_probe_is_kept_and_a_probe_that_breaks_a_rule_is_dropped_and_counted` (`hear_remote_login_probe`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto

from hostkeeper_proto.agent import HeartbeatRequest, ProbeStep, RemoteLoginProbe

from hostkeeper_coordinator_fleet.testing import who

from hostkeeper_coordinator_groups.testing import GroupsRig
from hostkeeper_coordinator_groups.testing_inventory import blank_host

from hostkeeper_coordinator_alerts.host_show import empty_heartbeat
from hostkeeper_coordinator_alerts.remote_login_probe import (
    FACT,
    Probes,
    hear_remote_login_probe,
    keeps_rules,
    show_remote_login_probe,
)
from hostkeeper_coordinator_alerts.testing_hardware import host
from hostkeeper_coordinator_alerts.testing_health import repeat


def _step(name: String) raises -> ProbeStep:
    """A step named `name` that runs nothing and says nothing."""
    return ProbeStep(name, List[String](), Optional[Int32](), String(), String(), String(), False)


def _probe_of(var step: ProbeStep) raises -> RemoteLoginProbe:
    var steps = List[ProbeStep]()
    steps.append(step^)
    return RemoteLoginProbe(1_700_000_000, steps^)


def _ok(name: String) raises -> Bool:
    return keeps_rules(_probe_of(_step(name)))


def _sample() raises -> RemoteLoginProbe:
    """A probe of one step of every kind of text, to make a change to one of them stand out."""
    var argv: List[String] = ["systemsetup", "-getremotelogin"]
    return _probe_of(
        ProbeStep("remote_login_set_on", argv^, Optional[Int32](Int32(0)), "Remote Login: On", "warning", String(), False)
    )


def _same(a: RemoteLoginProbe, b: RemoteLoginProbe) raises -> Bool:
    return encode_proto(a) == encode_proto(b)


def _with(text: String, field: String) raises -> RemoteLoginProbe:
    """A probe of a step whose `field` is `text`."""
    var step = _step("a")
    if field == "stdout":
        step.stdout = text.copy()
    elif field == "stderr":
        step.stderr = text.copy()
    elif field == "error":
        step.error = text.copy()
    else:
        step.argv = ["x", text.copy()]
    return _probe_of(step^)


def _bounded(field: String) raises -> Bool:
    """Whether a text of 4096 bytes keeps the rules and one of 4097 does not."""
    return keeps_rules(_with(repeat("y", 4096), field)) and not keeps_rules(_with(repeat("y", 4097), field))


# Proves: a probe of no step keeps the rules, as does one of exactly 24 steps; one of 25 does not.
# Catches: a step count off by one at the boundary, and an empty probe refused.
def test_a_probe_of_at_most_24_steps_keeps_the_rules() raises:
    for n in [0, 24, 25]:
        var steps = List[ProbeStep]()
        for _ in range(n):
            steps.append(_step("a"))
        assert_equal(keeps_rules(RemoteLoginProbe(0, steps^)), n <= 24)


# Proves: a step named by 1 to 64 bytes of lower-case letters, digits and `_` keeps the rules; an empty name, one of 65 bytes, and
# names with an upper-case letter, `-`, a space or a non-ASCII character do not.
# Catches: a name length bound off by one at either end, and a character outside `[a-z0-9_]` let through.
def test_a_step_name_is_1_to_64_bytes_of_lower_case_digits_and_underscore() raises:
    assert_true(_ok("a"))
    assert_true(_ok(repeat("a", 64)))
    assert_true(_ok("remote_login_set_on_2"))
    assert_true(_ok("0_9"))
    assert_true(not _ok(""))
    assert_true(not _ok(repeat("a", 65)))
    assert_true(not _ok("Remote"))
    assert_true(not _ok("remote-login"))
    assert_true(not _ok("remote login"))
    assert_true(not _ok("rémote"))
    assert_true(not _ok(repeat("é", 33)))
    assert_true(not _ok("`"))
    assert_true(not _ok("{"))
    assert_true(not _ok("/"))
    assert_true(not _ok(":"))
    assert_true(not _ok("@"))
    assert_true(not _ok("["))


# Proves: a name whose last character is the only bad one breaks the rules.
# Catches: a name checked but for its last character.
def test_a_bad_character_at_the_end_of_a_name_breaks_the_rules() raises:
    assert_true(not _ok("remote_login_set_On"))


# Proves: a probe of good steps keeps the rules, and one bad step, first, middle or last, breaks the rules of the probe.
# Catches: a probe judged by its first step alone.
def test_one_bad_step_among_good_ones_breaks_the_rules_of_the_probe() raises:
    for at in range(3):
        var steps = List[ProbeStep]()
        steps.append(_step("a"))
        steps.append(_step("b"))
        steps.append(_step("c"))
        assert_true(keeps_rules(RemoteLoginProbe(0, steps.copy())))
        steps[at].name = "BAD"
        assert_true(not keeps_rules(RemoteLoginProbe(0, steps^)), "bad step " + String(at))


# Proves: a step has at most 8 arguments: 0 and 8 keep the rules, 9 do not.
# Catches: an argument count off by one.
def test_a_step_has_at_most_8_arguments() raises:
    for n in [0, 8, 9]:
        var step = _step("a")
        for _ in range(n):
            step.argv.append("x")
        assert_equal(keeps_rules(_probe_of(step^)), n <= 8)


# Proves: an argument is at most 4096 bytes.
# Catches: an argument bound off by one, or checked for the first argument only.
def test_an_argument_is_at_most_4096_bytes() raises:
    assert_true(_bounded("argv"))


# Proves: stdout is at most 4096 bytes.
# Catches: a bound off by one, and one missing.
def test_stdout_is_at_most_4096_bytes() raises:
    assert_true(_bounded("stdout"))


# Proves: stderr is at most 4096 bytes.
# Catches: a bound off by one, and one missing.
def test_stderr_is_at_most_4096_bytes() raises:
    assert_true(_bounded("stderr"))


# Proves: an error text is at most 4096 bytes.
# Catches: a bound off by one, and one missing.
def test_an_error_text_is_at_most_4096_bytes() raises:
    assert_true(_bounded("error"))


# Proves: the text bound counts bytes, not characters: 2048 characters of two bytes keep the rules and 2049 do not.
# Catches: a bound taken in characters, which would let twice the bytes through.
def test_the_text_bound_counts_bytes_not_characters() raises:
    assert_true(keeps_rules(_with(repeat("é", 2048), "stdout")))
    assert_true(not keeps_rules(_with(repeat("é", 2049), "stdout")))


# Proves: `show` puts the host's kept probe, as it was kept, into the host's heartbeat, making the heartbeat when the host has none;
# and leaves a host that has no probe as it is, with no heartbeat made.
# Catches: a probe shown on another host, a heartbeat of the host overwritten by `show`, and a heartbeat made for a host that has no probe.
def test_show_fills_in_the_probe_of_the_host_and_of_no_other() raises:
    var probes = Probes()
    probes.note(host("s1"), _sample())
    var bare = blank_host("s1")
    show_remote_login_probe(probes, host("s1"), bare)
    var want = empty_heartbeat()
    want.remote_login_probe = Optional[RemoteLoginProbe](_sample())
    assert_equal(encode_proto(bare.heartbeat.value()), encode_proto(want))

    var beating = blank_host("s1")
    var beat = empty_heartbeat()
    beat.installers.append("pkg")
    beating.heartbeat = Optional[HeartbeatRequest](beat^)
    show_remote_login_probe(probes, host("s1"), beating)
    var both = empty_heartbeat()
    both.installers.append("pkg")
    both.remote_login_probe = Optional[RemoteLoginProbe](_sample())
    assert_equal(encode_proto(beating.heartbeat.value()), encode_proto(both))

    var other = blank_host("s2")
    show_remote_login_probe(probes, host("s2"), other)
    assert_true(not other.heartbeat)
    assert_equal(encode_proto(other), encode_proto(blank_host("s2")))


# Proves: `forget` drops the probe of the host named and no other host's.
# Catches: a forgotten host's probe still shown, and another host's forgotten with it.
def test_forget_drops_the_probe_of_that_host_alone() raises:
    var probes = Probes()
    probes.note(host("s1"), _sample())
    probes.note(host("s2"), _sample())
    probes.forget(host("s1"))
    probes.forget(host("s3"))
    assert_equal(probes.probes.hosts(), ["s2"])


# Proves: a host whose probe is forgotten (as a release of it does, through `forget_host`) is shown with no heartbeat, and another
# host's probe is still shown.
# Catches: a retired host's probe held in memory for good, and another host's forgotten with it.
def test_a_released_host_has_its_probe_forgotten() raises:
    var probes = Probes()
    probes.note(host("s1"), _sample())
    probes.note(host("s2"), _sample())
    probes.forget(host("s1"))
    var gone = blank_host("s1")
    show_remote_login_probe(probes, host("s1"), gone)
    assert_true(not gone.heartbeat)
    var kept = blank_host("s2")
    show_remote_login_probe(probes, host("s2"), kept)
    assert_true(_same(kept.heartbeat.value().remote_login_probe.value(), _sample()))


def _beat_with(probe: Optional[RemoteLoginProbe]) raises -> HeartbeatRequest:
    var out = empty_heartbeat()
    out.remote_login_probe = probe.copy()
    return out^


# Proves: a heartbeat's probe that keeps the rules is kept in place of the one before; one that breaks a rule is dropped, counted as
# the dropped fact `remote_login_probe`, and the one kept stays; a heartbeat with none leaves the one kept as it is.
# Catches: a broken probe that replaces a good one, one that is not counted, and a heartbeat with none that forgets the probe.
def test_a_heard_probe_is_kept_and_a_probe_that_breaks_a_rule_is_dropped_and_counted() raises:
    var rig = GroupsRig()
    var probes = Probes()
    var node = who("s1", "daemon")
    hear_remote_login_probe(rig.c.core, probes, node, _beat_with(Optional[RemoteLoginProbe]()))
    assert_true(not probes.of(host("s1")))
    hear_remote_login_probe(rig.c.core, probes, node, _beat_with(Optional[RemoteLoginProbe](_sample())))
    assert_true(_same(probes.of(host("s1")).value(), _sample()))
    assert_equal(rig.c.core.extras_dropped(String(FACT)), 0)
    hear_remote_login_probe(rig.c.core, probes, node, _beat_with(Optional[RemoteLoginProbe](_probe_of(_step("BAD")))))
    assert_true(_same(probes.of(host("s1")).value(), _sample()))
    assert_equal(rig.c.core.extras_dropped(String(FACT)), 1)
    hear_remote_login_probe(rig.c.core, probes, node, _beat_with(Optional[RemoteLoginProbe]()))
    assert_true(_same(probes.of(host("s1")).value(), _sample()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
