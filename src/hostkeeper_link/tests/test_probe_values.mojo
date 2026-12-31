# =============================================================================
# test_probe_values.mojo -- the Remote Login probe as the loop carries it: its steps, their JSON with the wire's names, and the
# port the loop reads it through.
# =============================================================================
#
# The port of the part of crates/hostkeeper-link/src/probe.rs that has no test of its own in the Rust crate; the Rust tests of the
# probe's bound are in `crates/hostkeeper-daemon/tests/remote_login_probe.rs` (ported in `hostkeeper_daemon_mac`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_link.probe import ProbeStep, RemoteLoginProbe, RemoteLoginProbeSource


def _argv(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word)
    return out^


# Proves a step is written with the wire's names, its keys in byte order, an exit code as a number or `null`, and its text escaped
# as JSON. Catches a key renamed, a missing exit code written as 0, and text that is not escaped.
def test_a_step_is_json_with_the_wires_names_in_byte_order() raises:
    var step = ProbeStep(String("remote_login_set_on"), _argv("/usr/sbin/systemsetup", "-setremotelogin", "on"))
    step.stdout = String('said "no"\n')
    step.exit_code = Optional[Int](1)
    assert_equal(
        step.to_json(),
        '{"argv":["/usr/sbin/systemsetup","-setremotelogin","on"],"error":"","exit_code":1,"name":"remote_login_set_on",'
        '"stderr":"","stdout":"said \\"no\\"\\n","truncated":false}',
    )
    var none = ProbeStep(String("x"))
    assert_equal(none.to_json(), '{"argv":[],"error":"","exit_code":null,"name":"x","stderr":"","stdout":"","truncated":false}')
    none.exit_code = Optional[Int](-9)
    none.error = String("killed")
    none.truncated = True
    assert_equal(
        none.to_json(), '{"argv":[],"error":"killed","exit_code":-9,"name":"x","stderr":"","stdout":"","truncated":true}'
    )


# Proves a probe is its start time and its steps in order, and its JSON counts exactly those. Catches steps written out of order or
# a start time left out.
def test_a_probe_is_json_of_its_start_and_its_steps_in_order() raises:
    var probe = RemoteLoginProbe(1_700_000_000)
    assert_equal(probe.to_json(), '{"started_unix":1700000000,"steps":[]}')
    probe.steps.append(ProbeStep(String("a")))
    probe.steps.append(ProbeStep(String("b"), _argv("p")))
    assert_equal(
        probe.to_json(),
        '{"started_unix":1700000000,"steps":['
        '{"argv":[],"error":"","exit_code":null,"name":"a","stderr":"","stdout":"","truncated":false},'
        '{"argv":["p"],"error":"","exit_code":null,"name":"b","stderr":"","stdout":"","truncated":false}]}',
    )
    assert_equal(String(probe), probe.to_json())


# Proves two steps, and two probes, are equal only when every field is: the name, the arguments, the exit code, both texts, the error
# and the cut mark; the start time and the steps. Catches a field the comparison forgets, which would let a changed probe pass for
# the one already reported.
def test_probes_and_steps_are_equal_field_by_field() raises:
    var base = ProbeStep(String("a"), _argv("p"))
    assert_true(base == base.copy())
    var changed = List[ProbeStep]()
    for i in range(7):
        var step = base.copy()
        if i == 0:
            step.name = String("b")
        elif i == 1:
            step.argv = _argv("q")
        elif i == 2:
            step.exit_code = Optional[Int](0)
        elif i == 3:
            step.stdout = String("o")
        elif i == 4:
            step.stderr = String("e")
        elif i == 5:
            step.error = String("x")
        else:
            step.truncated = True
        changed.append(step^)
    for i in range(len(changed)):
        assert_true(changed[i] != base)
        assert_false(changed[i] == base)
    var probe = RemoteLoginProbe(1)
    probe.steps.append(base.copy())
    var same = probe.copy()
    assert_true(probe == same)
    same.started_unix = 2
    assert_true(probe != same)
    var other = probe.copy()
    other.steps.append(base.copy())
    assert_true(probe != other)


struct _Slot(RemoteLoginProbeSource, Movable):
    var probe: Optional[RemoteLoginProbe]

    def __init__(out self, var probe: Optional[RemoteLoginProbe]):
        self.probe = probe^

    def remote_login_probe(self) -> Optional[RemoteLoginProbe]:
        return self.probe.copy()


# Proves the port gives the probe once it is done and none before. Catches a source that invents a probe while there is none.
def test_a_source_has_no_probe_until_it_is_done() raises:
    assert_false(Bool(_Slot(Optional[RemoteLoginProbe]()).remote_login_probe()))
    var done = _Slot(Optional[RemoteLoginProbe](RemoteLoginProbe(7)))
    assert_equal(done.remote_login_probe().value().started_unix, 7)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
