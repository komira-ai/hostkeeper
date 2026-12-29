# =============================================================================
# test_checks.mojo -- the daemon's checks as functions: the version order, the tokens, the try rules on records the runner would
# not write in these tests, and the reply for each way the runner stops.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/checks.rs: versions_are_ordered_part_by_part_with_whole_numbers,
# only_an_update_below_the_running_version_is_refused, every_refusal_token_keeps_the_token_grammar,
# a_package_digest_is_64_lower_case_hex_digits, the_try_rules_in_their_order, each_way_the_runner_stops_has_its_token and
# the_try_refusals_the_coordinator_passes_over_are_the_try_rules_tokens. All seven are ported; none is left out.
#
# Deviations from the Rust, all of the shape of the language: `compare_versions` gives -1, 0 or 1 where Rust gives an `Ordering`;
# `not_below_running` raises the `Refusal` where Rust returns `Err(refusal)`; `TryRule` is a struct with a `kind` and its
# answer or refusal, so a row is compared by those fields; `RunError.unstopped` carries the launcher's error by value (Rust
# shares it in an `Arc`); `TRY_REFUSALS` is the function `TRY_REFUSALS()` of hostkeeper_wire.wire.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.manifest import ManifestRefusal
from hostkeeper_config.names import Version
from hostkeeper_hook import Step, Verdict
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.artifact import ArtifactError
from hostkeeper_steps.clock import BootId, Stamp
from hostkeeper_steps.launcher import LaunchError
from hostkeeper_steps.order import RunError
from hostkeeper_steps.record import Finished, HookSel, Progress, Record, State
from hostkeeper_steps.record_store import RecordError
from hostkeeper_wire.wire import TRY_REFUSALS

from hostkeeper_daemon.checks import OrderKey, TryRule, compare_versions, not_below_running, try_rule
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.verbs_update import interrupted


def _rep(text: String, times: Int) -> String:
    """`text` written `times` times."""
    var out = String()
    for _ in range(times):
        out += text
    return out^


# Proves versions are ordered part by part as whole numbers: each pair is in the order given from both sides, each version equals
# itself, and `1.02` equals `1.2`. Catches versions compared as text, or parts of digits compared as text.
def test_versions_are_ordered_part_by_part_with_whole_numbers() raises:
    var lows = List[String]()
    var highs = List[String]()
    lows.append("1.9.0")
    highs.append("1.10.0")
    lows.append("1.0")
    highs.append("1.0.0")
    lows.append("0.9")
    highs.append("1")
    lows.append("1.0.0")
    highs.append("1.0.0-rc1")
    lows.append("1.2.03")
    highs.append("1.2.4")
    lows.append("2")
    highs.append("10")
    lows.append("1.a")
    highs.append("1.b")
    lows.append("9")
    highs.append("a")
    lows.append("99999999999999999999998")
    highs.append("99999999999999999999999")
    for i in range(len(lows)):
        var low = lows[i]
        var high = highs[i]
        assert_equal(compare_versions(low, high), -1, low + " < " + high)
        assert_equal(compare_versions(high, low), 1, high + " > " + low)
        assert_equal(compare_versions(low, low), 0, low)
    assert_equal(compare_versions("1.02", "1.2"), 0)


def _refusal_of(verb: HookedVerb, target: String, running: Optional[String]) raises -> Optional[Refusal]:
    """The refusal `not_below_running` raises for `verb` to `target` over `running`; none when it lets the order through."""
    var held = Optional[Version]()
    if running:
        held = Optional[Version](Version.parse(running.value()))
    var parsed = Version.parse(target)
    var got = Optional[Refusal]()
    try:
        not_below_running(verb, parsed, held)
    except refusal:
        got = Optional[Refusal](refusal.copy())
    return got^


def _below_row(verb: HookedVerb, target: String, running: Optional[String], below: Bool) raises:
    """One row of the downgrade rule: a refusal `below_running` when `below`, else the order goes through."""
    var got = _refusal_of(verb, target, running)
    var label = String(verb.name(), " ", target, " over ", running.or_else("none"))
    if below:
        assert_true(Bool(got), label)
        assert_equal(got.value(), Refusal.BELOW_RUNNING, label)
    else:
        assert_false(Bool(got), label)


# Proves only an `update` below the running version is refused, with `below_running`: the same version, a higher one and a service
# that runs nothing go through, and a `force_rollback` below goes through; and the two verb names. Catches the downgrade rule
# applied to the wrong verb or to a service that runs nothing.
def test_only_an_update_below_the_running_version_is_refused() raises:
    _below_row(HookedVerb.UPDATE, "1.0.0", Optional[String]("2.0.0"), True)
    _below_row(HookedVerb.UPDATE, "2.0.0", Optional[String]("2.0.0"), False)
    _below_row(HookedVerb.UPDATE, "3.0.0", Optional[String]("2.0.0"), False)
    _below_row(HookedVerb.UPDATE, "1.0.0", Optional[String](), False)
    _below_row(HookedVerb.FORCE_ROLLBACK, "1.0.0", Optional[String]("2.0.0"), False)
    assert_equal(HookedVerb.FORCE_ROLLBACK.name(), "force_rollback")
    assert_equal(HookedVerb.INSTALL.name(), "install")


# Proves every refusal's token is 1 to 64 bytes of lower-case letters, digits and `_`, that no two refusals share a token, that a
# manifest refusal of a daemon too old for the package is `daemon_too_old`, and that every other manifest refusal is
# `manifest_mismatch`. Catches a token outside the protobuf files' grammar, or two refusals sharing a token.
def test_every_refusal_token_keeps_the_token_grammar() raises:
    var seen = List[String]()
    var all = Refusal.all()
    for i in range(len(all)):
        var token = all[i].token()
        var grammar = token.byte_length() >= 1 and token.byte_length() <= 64
        for byte in token.as_bytes():
            var lower = byte >= UInt8(ord("a")) and byte <= UInt8(ord("z"))
            var digit = byte >= UInt8(ord("0")) and byte <= UInt8(ord("9"))
            if not (lower or digit or byte == UInt8(ord("_"))):
                grammar = False
        assert_true(grammar, String(all[i]) + ": " + token)
        assert_false(token in seen, token + " twice")
        seen.append(token)
    var too_old = ManifestRefusal.daemon_too_old(HostkeeperVersion.parse("9.0.0"), HostkeeperVersion.parse("0.1.0"))
    assert_equal(Refusal.of_manifest(too_old), Refusal.DAEMON_TOO_OLD)
    assert_equal(
        Refusal.of_manifest(ManifestRefusal.unreadable("it is not UTF-8 text")),
        Refusal.MANIFEST_MISMATCH,
    )


# Proves a package digest is exactly 64 lower-case hex digits and shows as it was given: an empty one, 63 digits, upper case, 65
# digits and 64 letters outside the hex are refused. Catches a digest of the wrong length or case accepted, and a good one shown
# otherwise.
def test_a_package_digest_is_64_lower_case_hex_digits() raises:
    var good = _rep("0123456789abcdef", 4)
    var made = PackageDigest.new(good)
    assert_true(Bool(made))
    assert_equal(String(made.value()), good)
    var bad = List[String]()
    bad.append(String())
    bad.append("123456789abcdef" + _rep("0123456789abcdef", 3))
    bad.append(_rep("0123456789ABCDEF", 4))
    bad.append(good + "0")
    bad.append(_rep("g", 64))
    for i in range(len(bad)):
        assert_false(Bool(PackageDigest.new(bad[i])), bad[i])


def _key(version: String, order_try: UInt64) raises -> OrderKey:
    """The key of an `update` to `version`, try `order_try`, of the package digest `ab` times 32."""
    var digest = PackageDigest.new(_rep("ab", 32))
    return OrderKey(HookedVerb.UPDATE, Version.parse(version), digest.value().copy(), order_try)


def _record(version: String, order_try: Optional[UInt64], var state: State) -> Record:
    """The record of the service `web` at its `verify`, holding `state`, as the runner would write it, for the try `order_try`."""
    var rec = Record(
        1,
        "web",
        version,
        _rep("cd", 32),
        _rep("ab", 32),
        Optional[String](),
        1,
        "/state/web/params.toml",
        Step.VERIFY,
        1,
        state^,
        HookSel.NEW,
        Progress(),
    )
    rec.order_try = order_try
    return rec^


def _ok() -> Verdict:
    """The verdict of an update that succeeded with no promotion pending."""
    return Verdict.succeeded(False)


def _done() -> State:
    """A record state: the update is over and succeeded."""
    return State.finished(_ok(), Optional[String]())


def _halted() -> State:
    """A record state: the update is over, halted."""
    return State.finished(Verdict.halt(), Optional[String]())


def _expect_run(row: Int, last: Optional[Record], key: OrderKey) raises:
    """Row `row`: the order runs."""
    var rule = try_rule(last, key)
    assert_equal(rule.kind, TryRule.RUN, "row " + String(row))


def _expect_answer(row: Int, last: Optional[Record], key: OrderKey, answer: Finished) raises:
    """Row `row`: the order is answered with `answer`, from the record."""
    var rule = try_rule(last, key)
    assert_equal(rule.kind, TryRule.ANSWER, "row " + String(row))
    assert_true(Bool(rule.answer), "row " + String(row))
    assert_true(rule.answer.value() == answer, "row " + String(row))


def _expect_refuse(row: Int, last: Optional[Record], key: OrderKey, refusal: Refusal) raises:
    """Row `row`: the order is refused with `refusal`."""
    var rule = try_rule(last, key)
    assert_equal(rule.kind, TryRule.REFUSE, "row " + String(row))
    assert_true(Bool(rule.refusal), "row " + String(row))
    assert_equal(rule.refusal.value(), refusal, "row " + String(row))


# Proves each row of the try rules: no record runs; the same try of the same package is answered from a finished record and runs
# again from an unfinished one; another package on the same try is a conflict; a lower try is stale; a higher try runs over a
# finished record and is busy over an unfinished one; an unfinished order that is only a post-success watcher is run over; a
# halted record refuses every other package (`halted`) whatever its try; a record written before the try was kept (try 0) runs
# over a finished one and is busy over an unfinished one. Catches a row answered by its neighbour's rule.
def test_the_try_rules_in_their_order() raises:
    var three = Optional[UInt64](3)
    var none = Optional[UInt64]()
    var answered = Finished(_ok(), Optional[String]())
    var watching = _record("2.0.0", three, State.pending())
    watching.progress.watching = Optional[Stamp](Stamp(Optional[BootId](BootId.new("a test", "b")), 1))

    _expect_run(0, Optional[Record](), _key("2.0.0", 1))
    _expect_answer(1, Optional[Record](_record("2.0.0", three, _done())), _key("2.0.0", 3), answered)
    _expect_run(2, Optional[Record](_record("2.0.0", three, State.pending())), _key("2.0.0", 3))
    _expect_refuse(3, Optional[Record](_record("2.0.0", three, _done())), _key("2.1.0", 3), Refusal.TRY_CONFLICT)
    _expect_refuse(4, Optional[Record](_record("2.0.0", three, _done())), _key("2.1.0", 2), Refusal.STALE_TRY)
    _expect_run(5, Optional[Record](_record("2.0.0", three, _done())), _key("2.1.0", 4))
    _expect_refuse(6, Optional[Record](_record("2.0.0", three, State.pending())), _key("2.1.0", 4), Refusal.BUSY)
    _expect_run(7, Optional[Record](_record("2.0.0", three, State.pending())), _key("2.0.0", 4))
    _expect_run(8, Optional[Record](watching^), _key("2.1.0", 4))
    _expect_refuse(9, Optional[Record](_record("2.0.0", three, _halted())), _key("2.1.0", 9), Refusal.HALTED)
    _expect_refuse(10, Optional[Record](_record("2.0.0", three, _halted())), _key("2.1.0", 3), Refusal.HALTED)
    _expect_run(11, Optional[Record](_record("2.0.0", none, _done())), _key("2.1.0", 1))
    _expect_refuse(12, Optional[Record](_record("2.0.0", none, State.pending())), _key("2.1.0", 1), Refusal.BUSY)


def _stops(error: RunError, refusal: Refusal) raises:
    """`interrupted(error)` is the interrupted reply of `refusal`, with the text of the error."""
    var detail = String(error)
    assert_equal(interrupted(error.copy()), Reply.interrupted(refusal, detail), detail)


# Proves each error of the runner is an interrupted reply with its token and its text: unstopped, a failed launch, a store that
# failed, an unreadable release, a busy service, a newer record, a failed switch, a bad order and a unit name too long. Catches a way
# the runner stops reported with another token.
def test_each_way_the_runner_stops_has_its_token() raises:
    var launch = LaunchError.launcher("gone")
    _stops(RunError.unstopped("u", launch), Refusal.UNSTOPPED)
    _stops(RunError.from_launch(launch), Refusal.LAUNCHER_FAILED)
    _stops(RunError.from_record(RecordError.corrupt("x")), Refusal.STORE_FAILED)
    _stops(RunError.unreadable(ArtifactError.from_io(IoError.other("eio"))), Refusal.RELEASE_UNREADABLE)
    _stops(RunError.busy("web", "2.0.0"), Refusal.BUSY)
    _stops(RunError.record_newer(2), Refusal.RECORD_NEWER)
    _stops(RunError.switch("cannot link /x"), Refusal.LINK_FAILED)
    _stops(RunError.bad_order("the service name"), Refusal.INVALID_ORDER)
    _stops(RunError.unit_name_too_long(_rep("a", 210)), Refusal.INVALID_ORDER)


# Proves the coordinator's list of refusals for the try alone (`hostkeeper_wire.wire.TRY_REFUSALS`, which it orders again past and
# never counts as the host failing the version) is exactly the tokens of the two try rules, `try_conflict` and `stale_try`, in that
# order, and that no other refusal's token is in it. Catches that list drifting from the tokens of the two rules that refuse an
# order for its try.
def test_the_try_refusals_the_coordinator_passes_over_are_the_try_rules_tokens() raises:
    var listed = TRY_REFUSALS()
    assert_equal(len(listed), 2)
    assert_equal(listed[0], Refusal.TRY_CONFLICT.token())
    assert_equal(listed[1], Refusal.STALE_TRY.token())
    var count = 0
    var all = Refusal.all()
    for i in range(len(all)):
        if all[i].token() in listed:
            count += 1
    assert_equal(count, 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
