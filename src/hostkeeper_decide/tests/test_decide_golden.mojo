# =============================================================================
# test_decide_golden.mojo -- the goldens of the decision, read from the Rust file.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/decide_golden_tests.rs: for fixed fleets, desired states and times,
# the reply every host gets, one line per host. The expected lines are not copied here: each test reads them, in
# order, from the Rust file itself (the test's `test_data` key `fixtures/decide_golden_tests.rs`), as the string
# literals of the Rust test of the same name that end in `: nothing` or hold `: update `, so a golden changed in the
# Rust file moves what these tests expect, and a file that no longer holds the ten tests fails
# `test_the_golden_file_holds_the_ten_tests`. A literal `{host}` is the template of the loop of
# `no_role_is_kept_waiting_by_another`, filled with the host of the round.
#
# Each scenario is the coordinator's own loop: hosts are asked in the order listed, and an update is noted with
# `Fleet.order` before the next host is asked. The time of every question is an argument.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_wire import Heartbeat, Outcome, Reply

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import (
    KBF_ENTRY,
    LEGACY,
    HostSpec,
    beat,
    decide_in,
    desired,
    fleet,
    id,
    kbf_services,
    last,
    role,
    secs,
    unhealthy,
    updating,
)

comptime NOW: Int = 1_000
"""The time of a question, unless a scenario names another."""
comptime GOLDEN_FILE = "fixtures/decide_golden_tests.rs"
"""The Rust file the goldens are read from."""


# -----------------------------------------------------------------------------
# The goldens, read as data from the Rust file.
# -----------------------------------------------------------------------------


struct Golden(Copyable, Movable):
    """The golden lines of one Rust test, in the order its source gives them."""

    var name: String
    var lines: List[String]

    def __init__(out self, name: String):
        self.name = name.copy()
        self.lines = List[String]()


def _literals(line: String) -> List[String]:
    """The string literals of one line of Rust source, raw (escapes kept), up to a `//` comment outside a string."""
    var out = List[String]()
    var bytes = line.as_bytes()
    var n = len(bytes)
    var i = 0
    while i < n:
        var c = bytes[i]
        if c == 47 and i + 1 < n and bytes[i + 1] == 47:
            break
        if c == 34:
            var j = i + 1
            while j < n and bytes[j] != 34:
                if bytes[j] == 92:
                    j += 1
                j += 1
            if j > n:
                j = n
            out.append(String(line[byte=i + 1 : j]))
            i = j + 1
        else:
            i += 1
    return out^


def _is_golden(literal: String) -> Bool:
    """Whether a literal is an expected line: it ends in `: nothing` or holds `: update `."""
    return literal.endswith(": nothing") or literal.find(": update ").or_else(-1) >= 0


def _fn_name(trimmed: String) -> String:
    """The name of the function a line `fn name(...` declares."""
    var rest = String(trimmed[byte=3 : trimmed.byte_length()])
    var open = rest.find("(").or_else(-1)
    return String(rest[byte=0:open])


def goldens_of(source: String) -> List[Golden]:
    """The ordered golden lines of each `#[test]` function of the Rust source `source`, in the order of the file."""
    var out = List[Golden]()
    var pending = False
    var lines = source.split("\n")
    for i in range(len(lines)):
        var line = String(lines[i])
        var trimmed = String(line.strip())
        if trimmed == "#[test]":
            pending = True
            continue
        if pending and trimmed.startswith("fn "):
            out.append(Golden(_fn_name(trimmed)))
            pending = False
            continue
        if len(out) == 0:
            continue
        var found = _literals(line)
        for j in range(len(found)):
            if _is_golden(found[j]):
                out[len(out) - 1].lines.append(found[j].copy())
    return out^


struct Cursor(Movable):
    """The golden lines of one test and how many of them the test has compared."""

    var lines: List[String]
    var at: Int

    def __init__(out self, var lines: List[String]):
        self.lines = lines^
        self.at = 0

    def expect(mut self, actual: List[String], host: String = "", msg: String = "") raises:
        """Compares `actual` with the next `len(actual)` golden lines, exactly, filling `{host}` with `host`."""
        assert_true(
            self.at + len(actual) <= len(self.lines), msg="the Rust file holds fewer goldens than the test compares"
        )
        for i in range(len(actual)):
            var want = self.lines[self.at + i].replace("{host}", host)
            assert_equal(actual[i], want, msg=msg)
        self.at += len(actual)

    def rewind(mut self):
        """Starts again at the first golden line."""
        self.at = 0

    def done(self) raises:
        """Every golden line of the Rust test has been compared."""
        assert_equal(self.at, len(self.lines), msg="the Rust file holds more goldens than the test compares")


def golden(name: String) raises -> Cursor:
    """The cursor over the golden lines of the Rust test `name`, read from the Rust file."""
    var listed = goldens_of(Path(GOLDEN_FILE).read_text())
    for i in range(len(listed)):
        if listed[i].name == name:
            return Cursor(listed[i].lines.copy())
    raise Error("the Rust file holds no test named " + name)


# -----------------------------------------------------------------------------
# The scenarios: the helpers of the Rust file.
# -----------------------------------------------------------------------------


def say(reply: Reply) -> String:
    """`nothing`, or `update` and the version."""
    if reply.is_update():
        return "update " + reply.version().value().as_str()
    return "nothing"


def run_by(
    services: Services, mut f: Fleet, d: Desired, hosts: List[String], at: Int, order: Bool
) raises -> List[String]:
    """One line per host: the reply at `at`. With `order`, an update is noted as the coordinator notes it before the
    next host is asked."""
    var wants = SMap[Desired]()
    wants.put(String(LEGACY), d.copy())
    var out = List[String]()
    for i in range(len(hosts)):
        var reply = decide_in(services, wants, String(LEGACY), f, id(hosts[i]), at)
        if order and reply.is_update():
            f.order(String(LEGACY), id(hosts[i]), reply.version().value().copy(), at)
        out.append(hosts[i] + ": " + say(reply))
    return out^


def run(mut f: Fleet, d: Desired, hosts: List[String], at: Int, order: Bool) raises -> List[String]:
    """`run_by` over the recorded kbf definition."""
    return run_by(kbf_services(), f, d, hosts, at, order)


def run_whole(mut f: Fleet, d: Desired, hosts: List[String], order: Bool) raises -> List[String]:
    """`run_by` with kbf rolled in one stage (`stages = [100]`): only the desired state's limits hold an order."""
    var whole = Services.parse(String(KBF_ENTRY) + "\nstages = [100]\n")
    return run_by(whole, f, d, hosts, NOW, order)


def _hosts(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _put(mut hosts: List[HostSpec], name: String, kind: String, var b: Heartbeat):
    hosts.append(HostSpec(name, kind, b^))


def all_roles(version: String) raises -> Fleet:
    """Eleven hosts at `version`: three storage, three daemons, three Macs, two frontends."""
    var hosts = List[HostSpec]()
    _put(hosts, "s1", "storage", beat(version))
    _put(hosts, "s2", "storage", beat(version))
    _put(hosts, "s3", "storage", beat(version))
    _put(hosts, "d1", "daemon", beat(version))
    _put(hosts, "d2", "daemon", beat(version))
    _put(hosts, "d3", "daemon", beat(version))
    _put(hosts, "m1", "mac-daemon", beat(version))
    _put(hosts, "m2", "mac-daemon", beat(version))
    _put(hosts, "m3", "mac-daemon", beat(version))
    _put(hosts, "f1", "frontend", beat(version))
    _put(hosts, "f2", "frontend", beat(version))
    return fleet(NOW, hosts)


def ALL() -> List[String]:
    """The eleven hosts of `all_roles`, in the order they are asked."""
    return _hosts("s1", "s2", "s3", "d1", "d2", "d3", "m1", "m2", "m3", "f1", "f2")


# -----------------------------------------------------------------------------
# The extractor's guard.
# -----------------------------------------------------------------------------


def test_the_golden_file_holds_the_ten_tests() raises:
    var listed = goldens_of(Path(GOLDEN_FILE).read_text())
    var names = List[String]()
    names.append("the_first_pass_of_a_roll_with_the_default_limits")
    names.append("the_limits_of_the_desired_state_cap_each_role_within_a_stage")
    names.append("a_roll_in_progress")
    names.append("frontends_go_one_at_a_time")
    names.append("the_minimums_hold_an_order_that_would_leave_too_few_up")
    names.append("a_failed_host_is_not_ordered_again")
    names.append("no_role_is_kept_waiting_by_another")
    names.append("an_order_ages_out_after_120_seconds")
    names.append("thirty_seconds_of_quiet")
    names.append("a_rollback_follows_the_same_rules")
    assert_equal(len(listed), len(names), msg="the Rust file holds other tests than the ten ported")
    for i in range(len(names)):
        assert_equal(listed[i].name, names[i])
        assert_true(len(listed[i].lines) > 0, msg="no golden line found for " + names[i])


# -----------------------------------------------------------------------------
# The ten tests.
# -----------------------------------------------------------------------------


def test_the_first_pass_of_a_roll_with_the_default_limits() raises:
    """With the default plan the first stage holds one host of the eleven: the first host asked goes and every other
    waits for the stage, whatever its role and its role's limit."""
    var g = golden("the_first_pass_of_a_roll_with_the_default_limits")
    var f = all_roles("1.0")
    g.expect(run(f, desired("2.0", 1, 1), ALL(), NOW, True))
    g.done()


def _macs() raises -> Fleet:
    var hosts = List[HostSpec]()
    _put(hosts, "s1", "storage", beat("2.0"))
    _put(hosts, "d1", "daemon", beat("2.0"))
    _put(hosts, "m1", "mac-daemon", beat("1.0"))
    _put(hosts, "m2", "mac-daemon", beat("1.0"))
    return fleet(NOW, hosts)


def test_the_limits_of_the_desired_state_cap_each_role_within_a_stage() raises:
    """With kbf in one stage, the limits of the desired state cap each role: storage 2 orders two, daemon 1 orders
    one, a frontend goes, a Mac limit of 0 holds the Macs and a limit of 2 orders both; a role at its limit does not
    hold another role."""
    var g = golden("the_limits_of_the_desired_state_cap_each_role_within_a_stage")
    var f = all_roles("1.0")
    var d = desired("2.0", 1, 1)
    d.max_updating.set("storage", 2)
    d.max_updating.set("daemon", 1)
    d.max_updating.set("mac-daemon", 0)
    g.expect(run_whole(f, d, ALL(), True))
    var held = _macs()
    g.expect(run_whole(held, d, _hosts("m1", "m2"), True), msg="a Mac limit of 0 holds the role")
    d.max_updating.set("mac-daemon", 2)
    var both = _macs()
    g.expect(run_whole(both, d, _hosts("m1", "m2"), True), msg="a Mac limit of 2 orders both")
    g.done()


def test_a_roll_in_progress() raises:
    """Asked without ordering, a host that is updating or at the version is told nothing, and every host that is
    behind waits while the first stage, which three started hosts fill, is not done."""
    var g = golden("a_roll_in_progress")
    var hosts = List[HostSpec]()
    _put(hosts, "s1", "storage", updating(beat("1.0"), "2.0"))
    _put(hosts, "s2", "storage", beat("2.0"))
    _put(hosts, "s3", "storage", beat("1.0"))
    _put(hosts, "d1", "daemon", beat("2.0"))
    _put(hosts, "d2", "daemon", updating(beat("1.0"), "2.0"))
    _put(hosts, "d3", "daemon", beat("1.0"))
    _put(hosts, "m1", "mac-daemon", beat("2.0"))
    _put(hosts, "f1", "frontend", beat("1.0"))
    _put(hosts, "f2", "frontend", beat("1.0"))
    var f = fleet(NOW, hosts)
    var asked = _hosts("s1", "s2", "s3", "d1", "d2", "d3", "m1", "f1", "f2")
    g.expect(run(f, desired("2.0", 1, 1), asked, NOW, False))
    g.done()


def test_frontends_go_one_at_a_time() raises:
    """With every other role at the version, the first frontend goes and the others wait for its stage."""
    var g = golden("frontends_go_one_at_a_time")
    var hosts = List[HostSpec]()
    _put(hosts, "s1", "storage", beat("2.0"))
    _put(hosts, "d1", "daemon", beat("2.0"))
    _put(hosts, "m1", "mac-daemon", beat("2.0"))
    _put(hosts, "f1", "frontend", beat("1.0"))
    _put(hosts, "f2", "frontend", beat("1.0"))
    _put(hosts, "f3", "frontend", beat("1.0"))
    var f = fleet(NOW, hosts)
    g.expect(run(f, desired("2.0", 1, 1), _hosts("f1", "f2", "f3"), NOW, True))
    g.done()


def _three_storage() raises -> Fleet:
    var hosts = List[HostSpec]()
    _put(hosts, "s1", "storage", beat("1.0"))
    _put(hosts, "s2", "storage", beat("1.0"))
    _put(hosts, "s3", "storage", beat("1.0"))
    return fleet(NOW, hosts)


def test_the_minimums_hold_an_order_that_would_leave_too_few_up() raises:
    """A frontend that is the only one up goes when no frontend must stay up and is held when one must; two storage
    hosts of a minimum of two go neither; of three, with kbf in one stage and the storage limit at 3, a minimum of two
    lets one go and a minimum of one lets two go."""
    var g = golden("the_minimums_hold_an_order_that_would_leave_too_few_up")
    # f2 has been silent for 900 s: f1 is the only frontend up.
    var one = List[HostSpec]()
    _put(one, "f1", "frontend", beat("1.0"))
    var f = fleet(NOW, one)
    f.record_in(String(LEGACY), id("f2"), role("frontend"), beat("1.0"), secs(100))
    g.expect(run(f, desired("2.0", 0, 0), _hosts("f1"), NOW, False))
    g.expect(run(f, desired("2.0", 0, 1), _hosts("f1"), NOW, False), msg="f1 is the only frontend up")
    # Two storage hosts, a minimum of two others up: neither goes.
    var pair = List[HostSpec]()
    _put(pair, "s1", "storage", beat("1.0"))
    _put(pair, "s2", "storage", beat("1.0"))
    var two = fleet(NOW, pair)
    g.expect(run(two, desired("2.0", 2, 1), _hosts("s1", "s2"), NOW, True))
    var hosts = _hosts("s1", "s2", "s3")
    var d = desired("2.0", 2, 1)
    d.max_updating.set("storage", 3)
    var first = _three_storage()
    g.expect(run_whole(first, d, hosts, True))
    var e = desired("2.0", 1, 1)
    e.max_updating.set("storage", 3)
    var second = _three_storage()
    g.expect(run_whole(second, e, hosts, True), msg="a minimum of one leaves room for two")
    g.done()


def _daemons(d2_healthy: Bool) raises -> Fleet:
    """Four daemons: d1 and d2 failed 2.0 (d2 is unhealthy unless `d2_healthy`), d3 is behind, d4 failed 1.5."""
    var d2 = last(beat("1.0"), "2.0", Outcome.FAILED)
    if not d2_healthy:
        d2 = unhealthy(d2^)
    var hosts = List[HostSpec]()
    _put(hosts, "d1", "daemon", last(beat("1.0"), "2.0", Outcome.FAILED))
    _put(hosts, "d2", "daemon", d2^)
    _put(hosts, "d3", "daemon", beat("1.0"))
    _put(hosts, "d4", "daemon", last(beat("1.0"), "1.5", Outcome.FAILED))
    return fleet(NOW, hosts)


def _limited(var d: Desired) -> Desired:
    d.max_updating.set("daemon", 1)
    return d^


def test_a_failed_host_is_not_ordered_again() raises:
    """A host that failed the desired version is not ordered it again, healthy or not; a new desired version lifts the
    block for it. The unhealthy failed host holds the only daemon slot until it heartbeats healthy, a healthy failed
    host holds none, and a host that failed another version is not held back."""
    var g = golden("a_failed_host_is_not_ordered_again")
    var hosts = _hosts("d1", "d2", "d3", "d4")
    var f = _daemons(False)
    g.expect(run_whole(f, _limited(desired("2.0", 1, 1)), hosts, False))
    g.expect(run_whole(f, _limited(desired("3.0", 1, 1)), hosts, False))
    var one = _limited(desired("2.0", 1, 1))
    g.expect(run_whole(f, one, hosts, False), msg="the unhealthy failed host holds the only slot")
    var healthy = _daemons(True)
    g.expect(run_whole(healthy, one, hosts, False), msg="healthy again, it holds none")
    g.done()


def _behind(host: String, kind: String) raises -> Fleet:
    """Every host at 2.0 but `host` (of role `kind`) and the two frontends, which are at 1.0."""
    var hosts = List[HostSpec]()
    _put(hosts, "s1", "storage", beat("2.0"))
    _put(hosts, "d1", "daemon", beat("2.0"))
    _put(hosts, "m1", "mac-daemon", beat("2.0"))
    _put(hosts, "f1", "frontend", beat("1.0"))
    _put(hosts, "f2", "frontend", beat("1.0"))
    var f = fleet(NOW, hosts)
    f.record_in(String(LEGACY), id(host), role(kind), beat("1.0"), NOW)
    return f^


def test_no_role_is_kept_waiting_by_another() raises:
    """With nothing ordered, every host that is behind, the frontends included, is told to update; once the first is
    ordered the others wait for its stage and not for its role."""
    var g = golden("no_role_is_kept_waiting_by_another")
    var kinds = _hosts("storage", "daemon", "mac-daemon")
    var firsts = _hosts("s1", "d1", "m1")
    for i in range(len(kinds)):
        var host = firsts[i]
        var d = desired("2.0", 0, 1)
        var asked = _hosts(host, "f1", "f2")
        g.rewind()
        var unordered = _behind(host, kinds[i])
        g.expect(run(unordered, d, asked, NOW, False), host=host, msg=kinds[i] + ": nothing ordered")
        var ordered = _behind(host, kinds[i])
        g.expect(run(ordered, d, asked, NOW, True), host=host, msg=kinds[i] + ": the first is ordered")
        g.done()


def test_an_order_ages_out_after_120_seconds() raises:
    """An order holds its slot for 120 s without the host reporting it: the host that asks again is told again, the
    other waits at 119 s and goes at 120 s."""
    var g = golden("an_order_ages_out_after_120_seconds")
    var hosts = List[HostSpec]()
    _put(hosts, "s1", "storage", beat("1.0"))
    _put(hosts, "s2", "storage", beat("1.0"))
    var f = fleet(NOW, hosts)
    var d = desired("2.0", 0, 1)
    var times = List[Int]()
    times.append(1_000)
    times.append(1_000)
    times.append(1_010)
    times.append(1_119)
    times.append(1_120)
    var asked = _hosts("s1", "s2", "s1", "s2", "s2")
    var lines = List[String]()
    for i in range(len(times)):
        var at = secs(times[i])
        f.record_in(String(LEGACY), id("s1"), role("storage"), beat("1.0"), at)
        f.record_in(String(LEGACY), id("s2"), role("storage"), beat("1.0"), at)
        var line = run(f, d, _hosts(asked[i]), at, True)
        lines.append("t=" + String(at) + " " + line[0])
    g.expect(lines)
    g.done()


def test_thirty_seconds_of_quiet() raises:
    """No order in the first 30 s after the coordinator starts."""
    var g = golden("thirty_seconds_of_quiet")
    var f = Fleet(secs(970), QUIET_START)
    f.record_in(String(LEGACY), id("d1"), role("daemon"), beat("1.0"), secs(999))
    var d = desired("2.0", 1, 1)
    g.expect(run(f, d, _hosts("d1"), secs(999), False))
    g.expect(run(f, d, _hosts("d1"), secs(1_000), False))
    g.done()


def test_a_rollback_follows_the_same_rules() raises:
    """A rollback is an older desired version under the same rules: the first stage holds one host whatever its role,
    and the minimum of the role holds an order as it holds an update."""
    var g = golden("a_rollback_follows_the_same_rules")
    var hosts = List[HostSpec]()
    _put(hosts, "s1", "storage", beat("2.0"))
    _put(hosts, "s2", "storage", beat("2.0"))
    _put(hosts, "s3", "storage", beat("2.0"))
    _put(hosts, "f1", "frontend", beat("2.0"))
    _put(hosts, "f2", "frontend", beat("2.0"))
    var f = fleet(NOW, hosts)
    g.expect(run(f, desired("1.0", 2, 1), _hosts("s1", "s2", "s3", "f1", "f2"), NOW, True))
    var pair = List[HostSpec]()
    _put(pair, "s1", "storage", beat("2.0"))
    _put(pair, "s2", "storage", beat("2.0"))
    var thin = fleet(NOW, pair)
    g.expect(run(thin, desired("1.0", 2, 1), _hosts("s1", "s2"), NOW, True))
    g.done()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
