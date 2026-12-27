# =============================================================================
# test_record_ops.mojo -- what the store does under its lock, the test seams, and
# the record's JSON where it is refused or additive.
# =============================================================================
#
# New in the Mojo port. In Rust the compound operations of `RecordStore` (`close_halted`,
# `mark_forced`, `verdict_acknowledged`, `settle_awaiting_restart`, `pend_activate`,
# `settle_activate`, `clear_updater_old`) are tested through the runner, the daemon and the
# self-update (abort.rs, selfupdate_settle.rs, selfupdate_activate.rs, force.rs,
# clear_record.rs in the daemon); test_runner*.mojo and test_selfupdate*.mojo port those. Here each is held on its own
# to the rule the Rust documents: what it does to the record, that it writes once or not at
# all (the gate counts the writes), and that the lock is free again when it returns, with a
# result or an error. The record's own pure methods, the data seams (`CrashGate`,
# `WriteFault`), the guard of the lock, `RecordError`, and the cases of the JSON that serde
# refuses or ignores are held here too.
#
# The port of `only_the_deferrals_of_an_old_updater_are_cleared` of crates/hostkeeper-steps/tests/selfupdate_settle.rs is
# `test_clear_updater_old_removes_only_a_deferral_a_newer_updater_clears` (every row, and the file gone when cleared) with
# `test_a_record_that_is_not_cleared_keeps_its_bytes` (the bytes of the file are the same where a row is not cleared).
#
# Changes from the Rust: the lock is a `RecordLock` that a test can try; a write is counted by a
# `CrashGate.never()` the store is given, which also keeps what the disk held.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._json import parse
from hostkeeper_steps._sys import IoError, join, lstat, read_text, write_atomic
from hostkeeper_steps.clock import BootId, Stamp
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.record import (
    RECORD_FILE,
    SCHEMA,
    Activated,
    AwaitingRestart,
    CrashPoint,
    Deferrals,
    Finished,
    HookDetail,
    HookSel,
    Loaded,
    PendingActivate,
    Progress,
    Record,
    Settlement,
    State,
)
from hostkeeper_steps.force import ForcePhase, ForceRecord, ForceVerdict
from hostkeeper_steps.record_json import newer_schema, record_from_json, record_to_json
from hostkeeper_steps.record_store import CrashGate, RecordError, RecordLock, RecordStore, WriteFault


def _stamp(boot: String, secs: UInt64) -> Stamp:
    var id = Optional[BootId]()
    try:
        id = Optional[BootId](BootId.new("a test", boot))
    except:
        pass
    return Stamp(id^, secs)


def _record(var state: State) -> Record:
    var rec = Record(
        SCHEMA,
        "svc",
        "2.0.0",
        "abc",
        "0123",
        None,
        4,
        "/state/params.toml",
        Step.CLEANUP,
        1,
        state^,
        HookSel.NEW,
        Progress(),
    )
    rec.order_try = Optional[UInt64](UInt64(3))
    return rec^


def _some(text: String) -> Optional[String]:
    return Optional[String](text)


def _none() -> Optional[String]:
    return Optional[String]()


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


struct _Rig(Movable):
    """A state directory, a store that counts its writes through a gate, and a plain store to set up and look at the disk."""

    var dir: String
    var gate: CrashGate
    var store: RecordStore

    def __init__(out self, name: String) raises:
        var dir = scratch(test_tmpdir(), "ops_" + name)
        var gate = CrashGate.never()
        self.store = RecordStore(dir).with_crash_gate(gate)
        self.gate = gate^
        self.dir = dir^

    def put(self, rec: Record) raises:
        """Writes `rec` as the record, without a write the gate counts."""
        RecordStore(self.dir).save(rec)

    def disk(self) raises -> Record:
        """The record on disk."""
        var loaded = RecordStore(self.dir).load()
        assert_equal(loaded.kind, Loaded.CURRENT)
        return loaded.record.take()

    def writes(self) -> Int:
        """How many writes the store has begun."""
        return self.gate.before_writes()

    def newer(self) raises:
        """Puts a record of a newer schema."""
        _put(join(self.dir, RECORD_FILE), '{"schema": 2, "x": 1}')


def _lock_is_free(store: RecordStore) -> Bool:
    """Whether the store's lock can be taken, and gives it back."""
    var lock = store.lock()
    if not lock.try_lock():
        return False
    lock.unlock()
    return True


# Proves `close_halted` closes the unfinished hooked update `Halt` with its reason in one write and gives the record as it now
# stands; a finished one is given as it is, not written; and an absent record, a record of a newer daemon and the journal of a
# force are not touched and give none. Catches an abort that rewrites a verdict, or touches what is not a hooked update.
def test_close_halted_closes_only_an_unfinished_hooked_update() raises:
    var rig = _Rig("close_halted")
    assert_false(Bool(rig.store.close_halted("aborted")))
    rig.newer()
    assert_false(Bool(rig.store.close_halted("aborted")))
    var journal = _record(State.pending())
    journal.force = Optional[ForceRecord](
        ForceRecord("2.0.0", "ab", None, ForcePhase.STARTED, 1, 1, None, Optional[ForceVerdict]())
    )
    rig.put(journal)
    assert_false(Bool(rig.store.close_halted("aborted")))
    assert_equal(rig.writes(), 0)
    assert_true(rig.disk() == journal)

    rig.put(_record(State.running(_stamp("b", 5), 9)))
    var closed = rig.store.close_halted("aborted")
    assert_true(Bool(closed))
    assert_true(closed.value().state == State.finished(Verdict.halt(), _some("aborted")))
    assert_true(rig.disk() == closed.value())
    assert_equal(rig.writes(), 1)
    var again = rig.store.close_halted("another")
    assert_true(again.value() == closed.value())
    assert_equal(rig.writes(), 1)
    assert_true(_lock_is_free(rig.store))


# Proves `mark_forced` flags the unfinished hooked update once: the first call writes and gives it, the second gives it without a
# write; a finished one, the journal of a force, an absent record and a newer one give none and write nothing. Catches a force
# that flags what is not a hooked update, or rewrites a record already flagged.
def test_mark_forced_flags_an_unfinished_hooked_update_once() raises:
    var rig = _Rig("mark_forced")
    assert_false(Bool(rig.store.mark_forced()))
    rig.newer()
    assert_false(Bool(rig.store.mark_forced()))
    rig.put(_record(State.finished(Verdict.halt(), None)))
    assert_false(Bool(rig.store.mark_forced()))
    var journal = _record(State.pending())
    journal.force = Optional[ForceRecord](
        ForceRecord("2.0.0", "ab", None, ForcePhase.STARTED, 1, 1, None, Optional[ForceVerdict]())
    )
    rig.put(journal)
    assert_false(Bool(rig.store.mark_forced()))
    assert_equal(rig.writes(), 0)

    rig.put(_record(State.pending()))
    var flagged = rig.store.mark_forced()
    assert_true(flagged.value().forced)
    assert_true(rig.disk().forced)
    assert_equal(rig.writes(), 1)
    var twice = rig.store.mark_forced()
    assert_true(twice.value().forced)
    assert_equal(rig.writes(), 1)
    assert_true(_lock_is_free(rig.store))


# Proves `verdict_acknowledged` clears the order id to report only for the order and the try it names: another id, another try,
# a record with no id, no try, no record and a newer record all give false and write nothing; the right pair writes once and gives
# true. Catches an acknowledgement of a verdict of another order.
def test_a_verdict_is_acknowledged_only_under_its_order_and_try() raises:
    var rig = _Rig("acknowledged")
    assert_false(rig.store.verdict_acknowledged("order-1", 3))
    rig.newer()
    assert_false(rig.store.verdict_acknowledged("order-1", 3))
    var rec = _record(State.finished(Verdict.succeeded(False), None))
    rig.put(rec)
    assert_false(rig.store.verdict_acknowledged("order-1", 3))
    rec.progress.report_order_id = _some("order-1")
    rig.put(rec)
    assert_false(rig.store.verdict_acknowledged("order-2", 3))
    assert_false(rig.store.verdict_acknowledged("order-1", 4))
    rec.order_try = None
    rig.put(rec)
    assert_false(rig.store.verdict_acknowledged("order-1", 3))
    assert_equal(rig.writes(), 0)
    rec.order_try = Optional[UInt64](UInt64(3))
    rig.put(rec)
    assert_true(rig.store.verdict_acknowledged("order-1", 3))
    assert_false(Bool(rig.disk().progress.report_order_id))
    assert_equal(rig.writes(), 1)
    assert_false(rig.store.verdict_acknowledged("order-1", 3))
    assert_true(_lock_is_free(rig.store))


def _awaiting(order_id: Optional[String]) -> Record:
    var rec = _record(State.done(Optional[Int32](Int32(0)), None))
    rec.progress.awaiting_restart = Optional[AwaitingRestart](
        AwaitingRestart("2.0.0", True, order_id.copy(), _some("2.0.0"), Optional[UInt32](UInt32(1)))
    )
    return rec^


# Proves each settlement of the wait for the restart is one write with its own record: `Confirmed` finishes `Succeeded` with
# the promotion the wait kept, and its order id to report; `FellBack` finishes `Failed` after the commit, of the release, with
# the fallback's reason; `Activate` keeps the record unfinished with the `activate` to do (the order id with it); the wait is
# gone in all three, and the next and starts are dropped. Catches a settlement that writes twice, loses the order id, or
# finishes what it should keep open.
def test_each_settlement_of_the_wait_for_the_restart_is_one_write() raises:
    var rig = _Rig("settle_awaiting")
    assert_false(rig.store.settle_awaiting_restart(Settlement.CONFIRMED))
    rig.newer()
    assert_false(rig.store.settle_awaiting_restart(Settlement.CONFIRMED))
    rig.put(_record(State.done(Optional[Int32](Int32(0)), None)))
    assert_false(rig.store.settle_awaiting_restart(Settlement.CONFIRMED))
    assert_equal(rig.writes(), 0)

    rig.put(_awaiting(_some("order-9")))
    assert_true(rig.store.settle_awaiting_restart(Settlement.CONFIRMED))
    var confirmed = rig.disk()
    assert_true(confirmed.state == State.finished(Verdict.succeeded(True), None))
    assert_equal(confirmed.progress.report_order_id.value(), "order-9")
    assert_false(Bool(confirmed.progress.awaiting_restart))
    assert_equal(rig.writes(), 1)

    rig.put(_awaiting(_some("order-9")))
    assert_true(rig.store.settle_awaiting_restart(Settlement.FELL_BACK))
    var fell = rig.disk()
    assert_true(
        fell.state == State.finished(Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), _some("self_update_fallback"))
    )
    assert_equal(fell.progress.report_order_id.value(), "order-9")
    assert_false(Bool(fell.progress.awaiting_restart))
    assert_equal(rig.writes(), 2)

    rig.put(_awaiting(_none()))
    assert_true(rig.store.settle_awaiting_restart(Settlement.CONFIRMED))
    assert_false(Bool(rig.disk().progress.report_order_id))

    rig.put(_awaiting(_some("order-9")))
    assert_true(rig.store.settle_awaiting_restart(Settlement.ACTIVATE))
    var activating = rig.disk()
    assert_false(activating.state.is_finished())
    assert_false(Bool(activating.progress.awaiting_restart))
    assert_true(activating.progress.activate.value() == PendingActivate("2.0.0", True, _some("order-9")))
    assert_equal(rig.writes(), 4)
    assert_true(_lock_is_free(rig.store))


# Proves `pend_activate` marks the unfinished update to the version that runs as waiting for its package's `activate`, replacing
# the wait for a restart, and does not write a record that already waits for the same `activate`; a finished record, one of
# another version, none and a newer one give false. Catches an `activate` written for another update, or written again.
def test_pend_activate_marks_the_update_to_the_running_version_once() raises:
    var rig = _Rig("pend_activate")
    assert_false(rig.store.pend_activate("2.0.0", True, _some("order-1")))
    rig.newer()
    assert_false(rig.store.pend_activate("2.0.0", True, _some("order-1")))
    rig.put(_record(State.finished(Verdict.succeeded(False), None)))
    assert_false(rig.store.pend_activate("2.0.0", True, _some("order-1")))
    rig.put(_record(State.done(Optional[Int32](Int32(0)), None)))
    assert_false(rig.store.pend_activate("3.0.0", True, _some("order-1")))
    assert_equal(rig.writes(), 0)

    rig.put(_awaiting(_some("order-9")))
    assert_true(rig.store.pend_activate("2.0.0", True, _some("order-1")))
    var pended = rig.disk()
    assert_false(Bool(pended.progress.awaiting_restart))
    assert_true(pended.progress.activate.value() == PendingActivate("2.0.0", True, _some("order-1")))
    assert_equal(rig.writes(), 1)
    assert_true(rig.store.pend_activate("2.0.0", True, _some("order-1")))
    assert_equal(rig.writes(), 1)
    assert_true(rig.store.pend_activate("2.0.0", False, _some("order-1")))
    assert_equal(rig.writes(), 2)
    assert_true(rig.store.pend_activate("2.0.0", False, None))
    assert_equal(rig.writes(), 3)
    var last = rig.disk()
    assert_false(Bool(last.progress.activate.value().order_id))
    assert_true(_lock_is_free(rig.store))


# Proves `settle_activate` finishes the update as the `activate` ended in one write and keeps its order id to report: `Succeeded`
# with the promotion kept and the reason given, or `Failed` after the commit with the class and the reason of the installer; with
# no `activate` waiting, no record or a newer one it gives false. Catches a verdict that is not the activate's or an order id lost.
def test_settle_activate_finishes_the_update_as_the_activate_ended() raises:
    var rig = _Rig("settle_activate")
    assert_false(rig.store.settle_activate(Activated.succeeded(None)))
    rig.newer()
    assert_false(rig.store.settle_activate(Activated.succeeded(None)))
    rig.put(_record(State.done(Optional[Int32](Int32(0)), None)))
    assert_false(rig.store.settle_activate(Activated.succeeded(None)))
    assert_equal(rig.writes(), 0)

    var rec = _record(State.done(Optional[Int32](Int32(0)), None))
    rec.progress.activate = Optional[PendingActivate](PendingActivate("2.0.0", True, _some("order-5")))
    rig.put(rec)
    assert_true(rig.store.settle_activate(Activated.succeeded(_some("drift_repaired"))))
    var done = rig.disk()
    assert_true(done.state == State.finished(Verdict.succeeded(True), _some("drift_repaired")))
    assert_equal(done.progress.report_order_id.value(), "order-5")
    assert_false(Bool(done.progress.activate))
    assert_equal(rig.writes(), 1)

    rig.put(rec)
    assert_true(rig.store.settle_activate(Activated.failed(Class.ENVIRONMENT, "dpkg_error")))
    var failed = rig.disk()
    assert_true(
        failed.state == State.finished(Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT), _some("dpkg_error"))
    )
    assert_equal(failed.progress.report_order_id.value(), "order-5")
    assert_equal(rig.writes(), 2)
    assert_true(_lock_is_free(rig.store))


# Proves `clear_updater_old` removes the record, and only the record, that holds a `Deferred` verdict for a reason a newer
# updater clears (`updater_old`, `daemon_too_old`); any other reason, a `Deferred` with none, another verdict, an unfinished
# update, no record and a newer one leave it, and the file is gone when it clears. Catches a record of another order cleared.
def test_clear_updater_old_removes_only_a_deferral_a_newer_updater_clears() raises:
    var rig = _Rig("clear_updater_old")
    assert_false(rig.store.clear_updater_old())
    rig.newer()
    assert_false(rig.store.clear_updater_old())
    var path = join(rig.dir, RECORD_FILE)
    var kept = List[State]()
    kept.append(State.finished(Verdict.deferred(None), _some("rebooted")))
    kept.append(State.finished(Verdict.deferred(None), _none()))
    kept.append(State.finished(Verdict.halt(), _some("updater_old")))
    kept.append(State.finished(Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), _some("updater_old")))
    kept.append(State.pending())
    for i in range(len(kept)):
        rig.put(_record(kept[i].copy()))
        assert_false(rig.store.clear_updater_old(), String(i))
        assert_true(Bool(lstat(path)), String(i))
    var cleared: List[String] = ["updater_old", "daemon_too_old"]
    for reason in cleared:
        rig.put(_record(State.finished(Verdict.deferred(Optional[UInt64](UInt64(5))), _some(reason))))
        assert_true(rig.store.clear_updater_old(), reason)
        assert_false(Bool(lstat(path)), reason)
    assert_false(rig.store.clear_updater_old())
    assert_equal(rig.writes(), 0)
    assert_true(_lock_is_free(rig.store))


# Proves a compound operation gives the lock back when it fails: a record that cannot be read fails every one with `Corrupt`, a
# write that fails with `Io`, and the lock is free after each. Catches a lock held by an operation that raised.
def test_an_operation_that_fails_gives_the_lock_back() raises:
    var rig = _Rig("lock_on_error")
    _put(join(rig.dir, RECORD_FILE), "not json")
    var kinds = List[Int]()
    try:
        _ = rig.store.close_halted("x")
    except e:
        kinds.append(e.kind)
    try:
        _ = rig.store.mark_forced()
    except e:
        kinds.append(e.kind)
    try:
        _ = rig.store.verdict_acknowledged("o", 1)
    except e:
        kinds.append(e.kind)
    try:
        _ = rig.store.settle_awaiting_restart(Settlement.CONFIRMED)
    except e:
        kinds.append(e.kind)
    try:
        _ = rig.store.pend_activate("2.0.0", False, None)
    except e:
        kinds.append(e.kind)
    try:
        _ = rig.store.settle_activate(Activated.succeeded(None))
    except e:
        kinds.append(e.kind)
    try:
        _ = rig.store.clear_updater_old()
    except e:
        kinds.append(e.kind)
    assert_equal(len(kinds), 7)
    for kind in kinds:
        assert_equal(kind, RecordError.CORRUPT)
    assert_true(_lock_is_free(rig.store))

    rig.put(_record(State.pending()))
    var full = RecordStore(rig.dir).with_write_fault(WriteFault.every_write(28))
    var failed = False
    try:
        _ = full.mark_forced()
    except e:
        failed = e.kind == RecordError.IO and e.io.errno == 28
    assert_true(failed)
    assert_true(_lock_is_free(full))
    assert_false(rig.disk().forced)


# Proves the lock is shared by the stores that are given it and held by `hold` until the guard is gone: a store made `with_lock`
# of another's lock cannot take it while the other holds it, a store of its own can, and the lock is free again once the guard
# is destroyed. Catches stores of one state directory that do not exclude each other.
def test_the_lock_is_shared_and_held_by_the_guard() raises:
    var dir = scratch(test_tmpdir(), "ops_lock")
    var first = RecordStore(dir)
    var second = RecordStore(dir).with_lock(first.lock())
    var apart = RecordStore(dir)
    assert_true(_lock_is_free(second))
    var held = first.hold()
    assert_false(_lock_is_free(second))
    assert_false(first.lock().try_lock())
    assert_true(_lock_is_free(apart))
    _ = held^
    assert_true(_lock_is_free(second))
    assert_true(_lock_is_free(first))
    var lock = RecordLock()
    assert_true(lock.try_lock())
    assert_false(lock.try_lock())
    lock.unlock()
    assert_equal(first.dir(), dir)


# Proves a gate that stops everywhere stops the first write before it touches the disk, and tells the points it was asked about;
# a gate of listed points stops only there; and a write fault fails the write it names, or every one, with its errno. Catches a
# seam that fires at the wrong write or touches the disk before it fires.
def test_the_test_seams_fire_where_they_are_told_to() raises:
    var dir = scratch(test_tmpdir(), "ops_seams")
    var always = CrashGate.always()
    var stopped = RecordStore(dir).with_crash_gate(always)
    var failure = Optional[RecordError]()
    try:
        stopped.save(_record(State.pending()))
    except e:
        failure = Optional[RecordError](e^)
    assert_equal(failure.value().kind, RecordError.CRASHED)
    assert_true(failure.value().point == CrashPoint.before_write(1))
    assert_false(Bool(lstat(join(dir, RECORD_FILE))))
    assert_equal(always.calls(), 1)
    var seen = always.seen()
    assert_equal(len(seen), 1)
    assert_true(seen[0] == CrashPoint.before_write(1))

    var fault = WriteFault.at(2, 28)
    assert_false(Bool(fault.fires(1)))
    var second = fault.fires(2)
    assert_equal(second.value().errno, 28)
    assert_equal(second.value().kind, IoError.OTHER)
    assert_false(Bool(fault.fires(3)))
    var every = WriteFault.every_write(13)
    var seventh = every.fires(7)
    assert_equal(seventh.value().errno, 13)
    assert_equal(seventh.value().kind, IoError.PERMISSION_DENIED)

    var points = List[CrashPoint]()
    points.append(CrashPoint.after_write(2))
    var gate = CrashGate.at(points)
    var store = RecordStore(dir).with_crash_gate(gate)
    store.save(_record(State.pending()))
    var crashed = False
    try:
        store.save(_record(State.pending()))
    except e:
        crashed = e.kind == RecordError.CRASHED
    assert_true(crashed)
    assert_equal(gate.calls(), 4)
    assert_false(Bool(gate.file_at(CrashPoint.before_write(3))))


# Proves a record is refused where the Rust refuses it and read where the Rust reads it: a file that is not UTF-8, a `schema` that
# is no whole number (a string, a fraction, a negative, one beyond 64 bits, `null`), a document that is no object, are `Corrupt`;
# `schema` 0 and 1 are current, a larger one up to 64 bits is newer, whatever else the file holds. Catches a record of a newer
# schema read as ours, or a damaged one taken for a newer one.
def test_the_schema_decides_between_a_record_a_newer_one_and_a_damaged_one() raises:
    var dir = scratch(test_tmpdir(), "ops_schema")
    var store = RecordStore(dir)
    var base = record_to_json(_record(State.pending()))
    var corrupt: List[String] = [
        base.replace('"schema":1', '"schema":"1"'),
        base.replace('"schema":1', '"schema":1.5'),
        base.replace('"schema":1', '"schema":-1'),
        base.replace('"schema":1', '"schema":null'),
        base.replace('"schema":1', '"schema":18446744073709551616'),
        "[1, 2]",
        '"schema"',
    ]
    for i in range(len(corrupt)):
        _put(join(dir, RECORD_FILE), corrupt[i])
        var failed = False
        try:
            _ = store.load()
        except e:
            failed = e.kind == RecordError.CORRUPT
        assert_true(failed, corrupt[i])
    _put(join(dir, RECORD_FILE), base.replace('"schema":1', '"schema":0'))
    var zero = store.load()
    assert_equal(zero.kind, Loaded.CURRENT)
    assert_equal(zero.record.value().schema, UInt32(0))
    assert_false(Bool(newer_schema(parse(base))))
    var newer: List[String] = ["2", "99", "4294967296", "18446744073709551615"]
    var wanted = List[UInt64]()
    wanted.append(UInt64(2))
    wanted.append(UInt64(99))
    wanted.append(UInt64(4294967296))
    wanted.append(~UInt64(0))
    for i in range(len(newer)):
        _put(join(dir, RECORD_FILE), base.replace('"schema":1', '"schema":' + newer[i]))
        assert_true(store.load() == Loaded.newer(wanted[i]), newer[i])
    assert_false(Bool(newer_schema(parse("[]"))))
    assert_false(Bool(newer_schema(parse('{"schema":1}'))))
    assert_false(Bool(newer_schema(parse('{"service":"x"}'))))
    assert_false(Bool(newer_schema(parse('{"schema":null}'))))
    assert_false(Bool(newer_schema(parse('{"schema":"7"}'))))
    assert_false(Bool(newer_schema(parse('{"schema":1e3}'))))
    assert_equal(newer_schema(parse('{"schema":7}')).value(), UInt64(7))
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    write_atomic(dir, RECORD_FILE, Span(bytes))
    var message = String()
    try:
        _ = store.load()
    except e:
        message = String(e)
    assert_equal(message, "the step record is not readable: invalid unicode code point")


def _bad(text: String) -> String:
    """The message the record `text` is refused with; empty when it reads."""
    try:
        _ = record_from_json(text)
    except e:
        return String(e)
    return String()


# Proves the messages of what a derive refuses: a missing member, a member of the wrong type, a number out of range, an unknown
# state, step, hook, phase, class or verdict, a state or a verdict that is no object, and a defaulted member that is `null`. The
# words are serde's. Catches a record read too leniently, or refused with a message that does not say why.
def test_a_record_is_refused_in_the_words_of_serde() raises:
    var base = record_to_json(_record(State.pending()))
    assert_equal(_bad(base), "")
    assert_equal(_bad(base.replace('"service":"svc",', "")), "missing field `service`")
    assert_equal(_bad(base.replace('"service":"svc"', '"service":7')), 'invalid type: integer `7`, expected a string')
    assert_equal(
        _bad(base.replace('"attempt":1', '"attempt":4294967296')), "invalid value: integer `4294967296`, expected u32"
    )
    assert_equal(
        _bad(base.replace('"step":"cleanup"', '"step":"frobnicate"')),
        "unknown variant `frobnicate`, expected one of `prepare`, `cutover`, `verify`, `rollback`, `cleanup`,"
        " `uninstall`, `drain`, `resume`",
    )
    assert_equal(
        _bad(base.replace('"hook":"new"', '"hook":"old"')), "unknown variant `old`, expected `new` or `previous`"
    )
    assert_equal(
        _bad(base.replace('"state":{"state":"pending"}', '"state":{"state":"quiescing"}')),
        "unknown variant `quiescing`, expected one of `pending`, `running`, `done`, `finished`",
    )
    assert_equal(
        _bad(base.replace('"state":{"state":"pending"}', '"state":{}')), "missing field `state`"
    )
    assert_equal(
        _bad(base.replace('"state":{"state":"pending"}', '"state":"pending"')),
        'invalid type: string "pending", expected internally tagged enum State',
    )
    assert_equal(
        _bad(base.replace('"state":{"state":"pending"}', '"state":{"state":"running","deadline_secs":1}')),
        "missing field `started`",
    )
    assert_equal(
        _bad(base.replace('"state":{"state":"pending"}', '"state":{"state":"finished"}')),
        "missing field `verdict`",
    )
    assert_equal(_bad(base.replace('"progress":{', '"progressed":{')), "missing field `progress`")
    assert_equal(_bad(base.replace('"retry":0', '"retry":null')), "invalid type: null, expected u32")
    assert_equal(_bad(base.replace('"committed":false', '"committed":0')), "invalid type: integer `0`, expected a boolean")
    assert_equal(
        _bad(base.replace('"then":null', '"then":"Maybe"')),
        "unknown variant `Maybe`, expected one of `Succeeded`, `Failed`, `Deferred`, `Halt`",
    )
    assert_equal(
        _bad(base.replace('"then":null', '"then":"Succeeded"')), "invalid type: unit variant, expected struct variant"
    )
    assert_equal(
        _bad(base.replace('"then":null', '"then":{"Halt":null,"Failed":{}}')),
        "invalid value: map, expected map with a single key",
    )
    assert_equal(_bad(base.replace('"then":null', '"then":{"Halt":1}')), "invalid type: integer `1`, expected unit variant")
    assert_equal(_bad(base.replace('"then":null', '"then":{"Halt":null}')), "")
    assert_equal(
        _bad(base.replace('"then":null', '"then":{"Failed":{"phase":"later","class":"release"}}')),
        "unknown variant `later`, expected one of `before_commit`, `gate_release`, `gate_environment`, `after_commit`,"
        " `halt`",
    )
    assert_equal(
        _bad(base.replace('"then":null', '"then":{"Failed":{"phase":"halt","class":"user"}}')),
        "unknown variant `user`, expected `release` or `environment`",
    )
    assert_equal(
        _bad(base.replace('"then":null', '"then":{"Failed":{"phase":"halt"}}')), "missing field `class`"
    )
    assert_equal(_bad(base.replace('"then":null', '"then":[]')), "invalid type: sequence, expected externally tagged enum Verdict")
    assert_equal(
        _bad(base.replace('"then":null', '"then":{"Deferred":7}')), "invalid type: integer `7`, expected struct variant Verdict::Deferred"
    )
    assert_equal(_bad(base.replace('"progress":{', '"progress":{"stderr_tail":null,')), "invalid type: null, expected a sequence")
    assert_equal(_bad(base.replace('"progress":{', '"progress":{"stderr_tail":[1],')), "invalid type: integer `1`, expected a string")
    assert_equal(_bad(base.replace('"schema":1,', '"schema":1,"forced":null,')), "invalid type: null, expected a boolean")
    assert_equal(_bad(base.replace('"schema":1,', '"schema":1,"after_force_untold":"yes",')), 'invalid type: string "yes", expected a boolean')
    assert_equal(_bad(base.replace('"schema":1,', '"schema":1,"force":3,')), "invalid type: integer `3`, expected struct ForceRecord")
    assert_equal(
        _bad(base.replace('"state":{"state":"pending"}', '"state":{"state":"running","started":{"boot_id":"b","mono_secs":1},"deadline_secs":2,"unbounded":null}')),
        "invalid type: null, expected a boolean",
    )


# Proves a record with every additive member set round-trips and is written as these bytes, and members this release does not
# know are ignored at every level and dropped on the next write. Catches an additive member that is lost, renamed or written in a
# different place, and a reader that refuses a member of a later release.
def test_a_record_with_every_additive_member_round_trips_and_unknown_members_are_dropped() raises:
    var rec = _record(State.running(_stamp("b", 7), 9, True))
    rec.forced = True
    rec.after_force_untold = True
    rec.force = Optional[ForceRecord](
        ForceRecord("2.0.0", "ab", None, ForcePhase.VERDICTED, 1, 2, _some("f-1"), Optional[ForceVerdict](ForceVerdict.succeeded()))
    )
    rec.progress.awaiting_restart = Optional[AwaitingRestart](
        AwaitingRestart("2.0.0", True, _some("o"), _some("2.0.0"), Optional[UInt32](UInt32(2)))
    )
    rec.progress.report_order_id = _some("o")
    rec.progress.activate = Optional[PendingActivate](PendingActivate("2.0.0", False, _some("o")))
    rec.progress.detail = Optional[HookDetail](HookDetail(_some("r"), "d"))
    rec.progress.deferrals = Optional[Deferrals](Deferrals(1, _stamp("b", 1), Class.RELEASE, None, None, 1))
    rec.progress.cause = Optional[HookDetail](HookDetail(None, "c"))
    rec.progress.stderr_tail = ["e1", "e2"]
    rec.progress.cause_stderr_tail = ["c1"]
    rec.progress.rollback_deferred = Optional[Stamp](_stamp("b", 3))
    var json = record_to_json(rec)
    assert_equal(
        json,
        '{"schema":1,"service":"svc","target_version":"2.0.0","artifact_digest":"abc","tarball_digest":"0123",'
        + '"previous_digest":null,"generation":4,"params":"/state/params.toml","step":"cleanup","attempt":1,'
        + '"state":{"state":"running","started":{"boot_id":"b","mono_secs":7},"deadline_secs":9,"unbounded":true},'
        + '"hook":"new","progress":{"committed":false,"promotion_pending":false,"then":null,"retry":0,'
        + '"verify_started":null,"watching":null,"reason":null,'
        + '"awaiting_restart":{"version":"2.0.0","verdict_promotion_pending":true,"order_id":"o","next":"2.0.0","starts":2},'
        + '"report_order_id":"o","activate":{"version":"2.0.0","verdict_promotion_pending":false,"order_id":"o"},'
        + '"detail":{"reason":"r","text":"d"},'
        + '"deferrals":{"count":1,"since":{"boot_id":"b","mono_secs":1},"class":"release","attempt":1},'
        + '"cause":{"text":"c"},"stderr_tail":["e1","e2"],"cause_stderr_tail":["c1"],'
        + '"rollback_deferred":{"boot_id":"b","mono_secs":3}},"order_try":3,"forced":true,'
        + '"force":{"target_version":"2.0.0","target_digest":"ab","from_version":null,"phase":"verdicted","order_try":1,'
        + '"halt_generation":2,"order_id":"f-1","verdict":{"verdict":"succeeded"}},"after_force_untold":true}',
    )
    assert_true(record_from_json(json) == rec)
    var noisy = (
        json.replace('"schema":1,', '"schema":1,"a":{"b":[1]},')
        .replace('"progress":{', '"progress":{"c":null,')
        .replace('"state":{"state":"running"', '"state":{"later":1,"state":"running"')
        .replace('"since":{', '"since":{"d":"e",')
        .replace('"force":{', '"force":{"f":false,')
        .replace('"cause":{', '"cause":{"g":0,')
    )
    assert_false(noisy == json)
    assert_true(record_from_json(noisy) == rec)
    assert_equal(record_to_json(record_from_json(noisy)), json)


# Proves the pure methods of the record: the unit of a step, the end of the standard error only for a verdict other than
# `Succeeded`, `after_force_next` for the journal of a force or an update that carries the key, and `close_forced_over` in the
# phase the update had reached, after the commit once a step committed. Catches a force that closes an update in the wrong phase.
def test_the_pure_methods_of_the_record() raises:
    var rec = _record(State.finished(Verdict.halt(), _some("x")))
    rec.progress.stderr_tail = ["a", "b"]
    assert_equal(len(rec.finished_stderr()), 2)
    rec.state = State.finished(Verdict.succeeded(False), None)
    assert_equal(len(rec.finished_stderr()), 0)
    rec.state = State.pending()
    assert_equal(len(rec.finished_stderr()), 0)

    assert_false(rec.after_force_next())
    rec.after_force_untold = True
    assert_true(rec.after_force_next())
    rec.after_force_untold = False
    rec.force = Optional[ForceRecord](
        ForceRecord("2.0.0", "ab", None, ForcePhase.STARTED, 1, 1, None, Optional[ForceVerdict]())
    )
    assert_true(rec.after_force_next())

    var plain = _record(State.pending())
    plain.close_forced_over()
    assert_true(plain.forced)
    assert_true(
        plain.state == State.finished(Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT), _some("forced_over"))
    )
    var committed = _record(State.pending())
    committed.progress.committed = True
    committed.close_forced_over()
    assert_true(
        committed.state
        == State.finished(Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT), _some("forced_over"))
    )
    assert_equal(committed.unit(Step.VERIFY), "updater-svc-verify-4")


# Proves the values the store and the runner pass around compare by their data and write as Rust's `Debug` writes them: the
# error of the store in its three kinds, the end of an update, the settlements, the stopping points and the hook choice. Catches
# two errors or ends that differ and compare equal, and a failure message that does not say where.
def test_the_small_values_compare_and_write_as_rust_does() raises:
    var io = RecordError.from_io(IoError.os(2))
    assert_equal(String(io), "cannot use the state directory: No such file or directory (os error 2)")
    assert_true(io == RecordError.from_io(IoError.os(2)))
    assert_true(io != RecordError.from_io(IoError.os(13)))
    assert_equal(String(RecordError.corrupt("why")), "the step record is not readable: why")
    assert_true(RecordError.corrupt("a") != RecordError.corrupt("b"))
    assert_true(RecordError.corrupt("a") != io)
    assert_equal(String(RecordError.crashed(CrashPoint.before_write(2))), "stopped at BeforeWrite(2)")
    assert_equal(String(RecordError.crashed(CrashPoint.after_write(3))), "stopped at AfterWrite(3)")
    assert_true(CrashPoint.before_write(1) != CrashPoint.after_write(1))
    assert_true(CrashPoint.before_write(1) != CrashPoint.before_write(2))

    var ended = Finished(Verdict.halt(), _some("x"))
    assert_equal(String(ended), 'Finished { verdict: Halt, reason: Some("x") }')
    assert_equal(String(Finished(Verdict.succeeded(True), None)), "Finished { verdict: Succeeded { promotion_pending: true }, reason: None }")
    assert_true(ended == Finished(Verdict.halt(), _some("x")))
    assert_true(ended != Finished(Verdict.halt(), None))
    assert_true(ended != Finished(Verdict.succeeded(False), _some("x")))

    assert_equal(String(Settlement.CONFIRMED), "Confirmed")
    assert_equal(String(Settlement.FELL_BACK), "FellBack")
    assert_equal(String(Settlement.ACTIVATE), "Activate")
    assert_true(Settlement.CONFIRMED != Settlement.FELL_BACK)
    assert_equal(String(HookSel.NEW), "New")
    assert_equal(String(HookSel.PREVIOUS), "Previous")
    assert_true(HookSel.NEW != HookSel.PREVIOUS)

    assert_true(Activated.succeeded(_some("a")) == Activated.succeeded(_some("a")))
    assert_true(Activated.succeeded(_some("a")) != Activated.succeeded(None))
    assert_true(Activated.succeeded(_some("a")) != Activated.failed(Class.RELEASE, "a"))
    assert_true(Activated.failed(Class.RELEASE, "a") != Activated.failed(Class.ENVIRONMENT, "a"))
    assert_true(Activated.failed(Class.RELEASE, "a") == Activated.failed(Class.RELEASE, "a"))

    var wait = AwaitingRestart("1", True, _some("o"), None, None)
    assert_true(wait != AwaitingRestart("1", True, _some("o"), _some("2"), None))
    assert_true(wait != AwaitingRestart("1", True, _some("o"), None, Optional[UInt32](UInt32(1))))
    assert_true(wait != AwaitingRestart("1", False, _some("o"), None, None))
    assert_true(wait != AwaitingRestart("1", True, None, None, None))
    assert_true(wait == AwaitingRestart("1", True, _some("o"), None, None))
    assert_true(Loaded.absent() == Loaded.absent())
    assert_true(Loaded.absent() != Loaded.newer(2))
    assert_true(Loaded.newer(2) != Loaded.newer(3))
    assert_true(Loaded.current(_record(State.pending())) != Loaded.current(_record(State.done(None, None))))
    assert_true(State.running(_stamp("b", 1), 2) != State.running(_stamp("b", 1), 3))
    assert_true(State.running(_stamp("b", 1), 2) != State.running(_stamp("b", 1), 2, True))
    assert_true(State.done(None, _some("l")) != State.done(None, None))
    assert_true(State.done(Optional[Int32](Int32(1)), None) != State.done(None, None))
    assert_true(State.finished(Verdict.halt(), None) != State.finished(Verdict.halt(), _some("x")))
    assert_true(State.pending() != State.done(None, None))


# Proves a deferral that is not cleared leaves the file of the record with the very bytes it had, for each state `clear_updater_old`
# refuses (another reason, none, a failure with the reason `updater_old`, an update not finished), and a cleared one leaves no
# record to load. Catches a refused clear that rewrites the record.
def test_a_record_that_is_not_cleared_keeps_its_bytes() raises:
    var rig = _Rig("clear_bytes")
    var path = join(rig.dir, RECORD_FILE)
    var kept = List[State]()
    kept.append(State.finished(Verdict.deferred(None), _some("rebooted")))
    kept.append(State.finished(Verdict.deferred(None), _none()))
    kept.append(State.finished(Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT), _some("updater_old")))
    kept.append(State.pending())
    for i in range(len(kept)):
        rig.put(_record(kept[i].copy()))
        var before = read_text(path)
        assert_false(rig.store.clear_updater_old(), String(i))
        assert_equal(read_text(path), before, String(i))
    rig.put(_record(State.finished(Verdict.deferred(None), _some("updater_old"))))
    assert_true(rig.store.clear_updater_old())
    assert_true(rig.store.load() == Loaded.absent())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
