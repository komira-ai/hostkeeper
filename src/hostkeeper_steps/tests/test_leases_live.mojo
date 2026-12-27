# =============================================================================
# test_leases_live.mojo -- a hook that defers `prepare` with the reason `leases_live` (a Mac holding live leases): the runner ends
# the order as deferred, with the hook's retry time and reason, and never cuts over.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/leases_live.rs, every test of it. The fixture hook's `HookMode::DeferLeasesLive`
# (hostkeeper-testkit: exit 75, the last line below) is the constant `_LEASES_LIVE_LINE` with the code `_LEASES_LIVE_CODE`; the
# Rust `switch` closure that logs each direction is the rig's `ScriptedSwitch`, which notes `switch <toward>`.
#
# Fixture read, staged from //crates/hostkeeper-steps:tests/fixtures/before-order-try under golden/before-order-try:
# golden/before-order-try/finished.json.
# =============================================================================

from json import JsonValue
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step, Verdict

from hostkeeper_steps._json import parse, req_object, req_string
from hostkeeper_steps._sys import join, read_text, write_atomic
from hostkeeper_steps.fakes import Flag, Notes, Reply, scratch
from hostkeeper_steps.order import MAX_RETRY_SECS
from hostkeeper_steps.record import RECORD_FILE, Finished, Loaded, State
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.rig import Rig, ScriptedSwitch, check_finished, expect_slept, expect_steps, say, strings_text

comptime _LEASES_LIVE_CODE = 75
comptime _LEASES_LIVE_LINE = '{"class":"environment","reason":"leases_live","retry_after_secs":60}'
comptime _HUGE_LEASES_LIVE_LINE = '{"class":"environment","reason":"leases_live","retry_after_secs":1000000000}'


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "ll_" + name)


def _recorded(rig: Rig) raises -> Finished:
    """What the order ended as, from the record on disk."""
    var loaded = rig.store().load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    var rec = loaded.record.take()
    assert_equal(rec.state.kind, State.FINISHED)
    return Finished(rec.state.verdict.copy(), rec.state.reason.copy())


def _sorted_keys(value: JsonValue) -> List[String]:
    """The keys of a JSON object, sorted."""
    var keys = List[String]()
    for i in range(len(value.obj_keys)):
        keys.append(value.obj_keys[i].copy())
    for i in range(1, len(keys)):
        var j = i
        while j > 0 and keys[j] < keys[j - 1]:
            var held = keys[j].copy()
            keys[j] = keys[j - 1].copy()
            keys[j - 1] = held^
            j -= 1
    return keys^


def _deferred(retry: UInt64) -> Finished:
    """A deferral with the retry time `retry` and the reason `leases_live`."""
    return Finished(Verdict.deferred(Optional[UInt64](retry)), Optional[String]("leases_live"))


# Proves a hook deferral with leases live is a deferred order with the hook's retry time: the order ends deferred with the retry
# of 60 seconds and the reason `leases_live`, only `prepare` and the `rollback` that follows a deferred `prepare` run, the switch
# is made back and never toward the target, and the record on disk holds the same verdict. Catches a deferral for live leases that
# cuts over anyway, loses the hook's retry time or its reason, or leaves the service switched toward the target.
def test_a_hook_deferral_with_leases_live_is_a_deferred_order_with_the_hooks_retry_time() raises:
    var rig = _rig("defers")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, Reply.exit(_LEASES_LIVE_CODE, Optional[String](String(_LEASES_LIVE_LINE))))
    var log = Notes()
    var runner = rig.runner_switched(ScriptedSwitch(log, Flag(False)))
    var got = runner.run(rig.order())
    var want = _deferred(60)
    check_finished(got, want)
    expect_steps(rig.fake, "prepare rollback")
    assert_equal(strings_text(log.lines()), "switch Back")
    check_finished(_recorded(rig), want)


# Proves a retry time that the runner does not rewrite in the verdict: a `retry_after_secs` above the longest wait
# (`MAX_RETRY_SECS`) is clamped only where the runner itself waits, so the deferred verdict keeps what the hook said, the runner
# sleeps nothing, and the record holds the same value. Catches a retry time the runner rewrites in the verdict.
def test_a_leases_live_retry_is_recorded_as_the_hook_gave_it() raises:
    var rig = _rig("retry")
    if rig.place_is_open():
        return
    var asked = UInt64(1000000000)
    assert_true(asked > MAX_RETRY_SECS)
    say(rig.fake, Step.PREPARE, Reply.exit(_LEASES_LIVE_CODE, Optional[String](String(_HUGE_LEASES_LIVE_LINE))))
    var got = rig.runner().run(rig.order())
    var want = _deferred(asked)
    check_finished(got, want)
    expect_slept(rig.clock, "")
    check_finished(_recorded(rig), want)


# Proves the formats are unchanged by the new reason token: the record a release wrote before (the committed `before-order-try`
# fixture) is read and written back byte for byte, and the record this release writes for a `leases_live` deferral has the same
# keys, at the top and in `progress`, as that record (plus `order_try`, which a release since added), the token being a value of
# the existing `reason` field. Catches a field added to or renamed in the step record by the macOS work (the `leases_live` token,
# the quarantine and signature checks, the start log beside the record).
def test_new_reason_tokens_and_verification_leave_every_written_format_unchanged() raises:
    var fixture = read_text("golden/before-order-try/finished.json")
    var dir = scratch(test_tmpdir(), "ll_formats_unchanged")
    write_atomic(dir, RECORD_FILE, fixture.as_bytes())
    var store = RecordStore(dir)
    var loaded = store.load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    store.save(loaded.record.value())
    var written = read_text(join(dir, RECORD_FILE))
    var trimmed = fixture.copy()
    while trimmed.endswith("\n"):
        var n = trimmed.byte_length() - 1
        var cut = String(trimmed[byte=:n])
        trimmed = cut^
    assert_equal(written, trimmed)

    var rig = _rig("formats")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, Reply.exit(_LEASES_LIVE_CODE, Optional[String](String(_LEASES_LIVE_LINE))))
    _ = rig.runner().run(rig.order())
    var now = parse(read_text(join(rig.store().dir(), RECORD_FILE)))
    var before = parse(fixture)
    var allowed = _sorted_keys(before)
    allowed.append("order_try")
    var top = _sorted_keys(now)
    for i in range(len(top)):
        var found = False
        for k in range(len(allowed)):
            if allowed[k] == top[i]:
                found = True
        assert_true(found, top[i] + " is not within the keys of the earlier record")
    assert_equal(
        strings_text(_sorted_keys(req_object(now, "progress", "struct Progress"))),
        strings_text(_sorted_keys(req_object(before, "progress", "struct Progress"))),
    )
    var state_now = req_object(now, "state", "struct State")
    assert_equal(
        strings_text(_sorted_keys(state_now)), strings_text(_sorted_keys(req_object(before, "state", "struct State")))
    )
    assert_equal(req_string(state_now, "reason"), "leases_live")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
