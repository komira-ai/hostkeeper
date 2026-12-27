# =============================================================================
# test_record.mojo -- the step record: durable, versioned, and stopped at the
# points a crash can come. The port of crates/hostkeeper-steps/tests/record.rs.
# =============================================================================
#
# Ported: every test of record.rs. The fixture of `a_step_record_written_before_
# order_try_existed_still_loads` is read from `golden/before-order-try/finished.json`
# (staged from //crates/hostkeeper-steps:tests/fixtures/before-order-try).
#
# Changes from the Rust: the gate, the stopping points and the writes the store
# counts are data (`CrashGate.at()`, `file_at`, `calls`), not a closure over an atomic;
# the JSON pins read a value with `record_json` where Rust reads it with serde; the
# key-order-independent compare of a re-serialised fixture is a compare of its parsed
# values' compact text (komira's `json` keeps the order of the members, and the
# record writes them in the order the fixture has them).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._json import parse
from hostkeeper_steps._sys import IoError, chmod, join, lstat, mkdir, read_text, symlink, unlink, write_atomic
from hostkeeper_steps.clock import BootId, Stamp
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_steps.record import (
    PARAMS_FILE,
    RECORD_FILE,
    SCHEMA,
    CrashPoint,
    HookSel,
    Loaded,
    Progress,
    Record,
    State,
)
from hostkeeper_steps.record_json import (
    class_from_value,
    class_to_value,
    hook_sel_from_value,
    hook_sel_to_value,
    phase_from_value,
    phase_to_value,
    record_from_json,
    record_to_json,
    record_to_value,
    state_from_value,
    state_to_value,
    step_from_value,
    step_to_value,
    verdict_from_value,
    verdict_to_value,
)
from hostkeeper_steps.record_store import CrashGate, RecordError, RecordStore


def _stamp(boot: String, secs: UInt64) -> Stamp:
    """A stamp of the boot `boot`; an empty one is a boot that cannot be read."""
    var id = Optional[BootId]()
    try:
        id = Optional[BootId](BootId.new("a test", boot))
    except:
        pass
    return Stamp(id^, secs)


def _record() raises -> Record:
    """The record of record.rs: `svc`, its `verify` running, a `rollback` to report after."""
    var clock = FakeClock()
    var progress = Progress()
    progress.committed = True
    progress.promotion_pending = True
    progress.then = Optional[Verdict](Verdict.failed(Phase.GATE_RELEASE, Class.ENVIRONMENT))
    progress.retry = 2
    progress.verify_started = Optional[Stamp](Stamp.now(clock))
    progress.reason = Optional[String]("remote_down")
    return Record(
        SCHEMA,
        "svc",
        "2.0.0",
        "abc",
        "0123",
        Optional[String]("def"),
        7,
        "/state/params.toml",
        Step.VERIFY,
        2,
        State.running(Stamp.now(clock), 1600),
        HookSel.PREVIOUS,
        progress^,
    )


def _put(path: String, text: String) raises:
    """Writes the fixture `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _load_error(store: RecordStore) -> Optional[RecordError]:
    """The error `load` fails with, none when it reads."""
    try:
        _ = store.load()
    except e:
        return Optional[RecordError](e^)
    return None


def _save_error(store: RecordStore, rec: Record) -> Optional[RecordError]:
    """The error `save` fails with, none when it writes."""
    try:
        store.save(rec)
    except e:
        return Optional[RecordError](e^)
    return None


def _attempt_on_disk(store: RecordStore) raises -> UInt32:
    """The `attempt` of the record the store reads."""
    var loaded = store.load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    return loaded.record.value().attempt


def _file_text(gate: CrashGate, point: CrashPoint) -> String:
    """The text of the record file when the store first asked the gate about `point`."""
    var got = gate.file_at(point)
    return String(unsafe_from_utf8=Span(got.value()))


# Proves a record survives the disk in every state: saved and loaded again it is equal, whatever its state, and no temporary
# file is left. Catches a record that loses a field on the way to disk and back.
def test_a_record_survives_the_disk() raises:
    var dir = scratch(test_tmpdir(), "rec_roundtrip")
    var store = RecordStore(dir)
    assert_true(store.load() == Loaded.absent())
    var rec = _record()
    var states = List[State]()
    states.append(rec.state.copy())
    states.append(State.pending())
    states.append(State.done(Optional[Int32](Int32(75)), Optional[String]("{}")))
    states.append(State.finished(Verdict.succeeded(False), Optional[String]("ok")))
    for i in range(len(states)):
        rec.state = states[i].copy()
        store.save(rec)
        assert_true(store.load() == Loaded.current(rec.copy()), "state " + String(i))
    assert_false(Bool(lstat(join(dir, "step-record.json.tmp"))))


# Proves the unit name is a function of service, step and generation. Catches a unit name that varies from run to run: resume
# stops the old unit by this name.
def test_the_unit_name_is_deterministic() raises:
    assert_equal(_record().unit(Step.CUTOVER), "updater-svc-cutover-7")
    assert_equal(_record().unit(Step.ROLLBACK), "updater-svc-rollback-7")


# Proves a record of a newer schema is reported as newer, with its schema, and its file is left as it is. Catches a record
# written by a newer binary being read as ours and then rewritten.
def test_a_newer_schema_is_reported_and_left_alone() raises:
    var dir = scratch(test_tmpdir(), "rec_newer")
    var store = RecordStore(dir)
    var text = '{"schema": 99, "something": "new"}'
    _put(join(dir, RECORD_FILE), text)
    assert_true(store.load() == Loaded.newer(99))
    assert_equal(read_text(join(dir, RECORD_FILE)), text)


# Proves a damaged record is an error, not an absent one: garbage and a record with a missing member are `Corrupt` (the
# message says "not readable"), and a file that cannot be read is an I/O error that names the state directory. Catches a
# damaged record read as an empty one, which would start an update over a half-done one.
def test_a_damaged_record_is_an_error() raises:
    var dir = scratch(test_tmpdir(), "rec_corrupt")
    var store = RecordStore(dir)
    var texts: List[String] = ["not json", '{"schema": 1}', '{"service": "x"}', "", '{"schema": 1, "service"']
    for i in range(len(texts)):
        _put(join(dir, RECORD_FILE), texts[i])
        var err = _load_error(store)
        assert_true(Bool(err), texts[i])
        assert_equal(err.value().kind, RecordError.CORRUPT)
        assert_true("not readable" in String(err.value()), texts[i])
    unlink(join(dir, RECORD_FILE))
    mkdir(join(dir, RECORD_FILE))
    var err = _load_error(store)
    assert_equal(err.value().kind, RecordError.IO)
    assert_true("state directory" in String(err.value()))


# Proves a write into a directory that is gone fails, for the record and for the params file. Catches a write that reports
# success while the state directory is missing.
def test_a_write_to_a_missing_directory_fails() raises:
    var dir = scratch(test_tmpdir(), "rec_gone")
    var store = RecordStore(join(dir, "absent"))
    var err = _save_error(store, _record())
    assert_equal(err.value().kind, RecordError.IO)
    assert_equal(err.value().io.kind, IoError.NOT_FOUND)
    var failed = False
    try:
        store.save_params("a = 1\n")
    except e:
        failed = e.kind == RecordError.IO
    assert_true(failed)


# Proves the gate stops where it says: the writes are numbered from 1, the gate is asked before and after each, and a stop
# before the write leaves the old file and a stop after it leaves the new one; the gate was asked five times. Catches a gate
# that does not stop at the point it names, or one that is not asked at every point.
def test_the_crash_gate_stops_before_and_after_a_write() raises:
    var dir = scratch(test_tmpdir(), "rec_gate")
    var points = List[CrashPoint]()
    points.append(CrashPoint.before_write(2))
    points.append(CrashPoint.after_write(3))
    var gate = CrashGate.at(points)
    var store = RecordStore(dir).with_crash_gate(gate)
    var rec = _record()
    store.save(rec)
    rec.attempt = 9
    var err = _save_error(store, rec)
    assert_true(err.value().point == CrashPoint.before_write(2))
    assert_equal(err.value().kind, RecordError.CRASHED)
    assert_true("BeforeWrite(2)" in String(err.value()))
    assert_equal(_attempt_on_disk(store), UInt32(2))
    err = _save_error(store, rec)
    assert_true(err.value().point == CrashPoint.after_write(3))
    assert_equal(err.value().kind, RecordError.CRASHED)
    assert_equal(String(err.value()), "stopped at AfterWrite(3)")
    assert_equal(_attempt_on_disk(store), UInt32(9))
    assert_equal(gate.calls(), 5)


# Proves the gate sees the record file as it was at each point: nothing before the first write, the first record after it.
# Catches a gate that is asked before the file is durable, or one that cannot tell a test what was on disk.
def test_the_gate_keeps_what_the_disk_held_at_each_point() raises:
    var dir = scratch(test_tmpdir(), "rec_gate_files")
    var gate = CrashGate.never()
    var store = RecordStore(dir).with_crash_gate(gate)
    var rec = _record()
    store.save(rec)
    rec.attempt = 5
    store.save(rec)
    assert_equal(gate.calls(), 4)
    assert_equal(gate.before_writes(), 2)
    assert_equal(_file_text(gate, CrashPoint.before_write(1)).byte_length(), 0)
    var after_first = _file_text(gate, CrashPoint.after_write(1))
    assert_true('"attempt": 2' in after_first)
    assert_equal(_file_text(gate, CrashPoint.before_write(2)), after_first)
    assert_true('"attempt": 5' in _file_text(gate, CrashPoint.after_write(2)))
    assert_false(Bool(gate.file_at(CrashPoint.after_write(3))))


# Proves the params file is written beside the record, whole. Catches a params file written anywhere but where the store says.
def test_the_params_file_is_written_where_the_store_says() raises:
    var dir = scratch(test_tmpdir(), "rec_params")
    var store = RecordStore(dir)
    store.save_params("a = 1\n")
    assert_equal(store.params_path(), join(dir, PARAMS_FILE))
    assert_equal(read_text(store.params_path()), "a = 1\n")


# Proves removing the params file reports only real errors: one there is removed, one that is not there is fine, and one that
# cannot be removed (a directory) is an error. Catches a params file left behind, or a removal that hides an error.
def test_removing_the_params_file_reports_only_real_errors() raises:
    var dir = scratch(test_tmpdir(), "rec_rm_params")
    var store = RecordStore(dir)
    store.save_params("a = 1\n")
    store.remove_params()
    assert_false(Bool(lstat(store.params_path())))
    store.remove_params()
    mkdir(store.params_path())
    var failed = False
    try:
        store.remove_params()
    except e:
        failed = e.kind == RecordError.IO
    assert_true(failed)


def _private_error(path: String) -> Optional[RecordError]:
    """The error `check_private` fails with on the store in `path`, none when it passes."""
    try:
        RecordStore(path).check_private()
    except e:
        return Optional[RecordError](e^)
    return None


# Proves only a closed directory of the user is private: a directory at mode 0700 passes; a file, a link to that directory,
# a directory open to the group, and a path that is not there do not. Catches a private-directory check that passes a file, a
# link or a directory others can enter.
def test_only_a_closed_directory_of_the_user_is_private() raises:
    var dir = scratch(test_tmpdir(), "rec_private")
    var closed = join(dir, "closed")
    mkdir(closed)
    chmod(closed, 0o700)
    assert_false(Bool(_private_error(closed)))
    var file = join(dir, "file")
    _put(file, "")
    assert_true(Bool(_private_error(file)))
    var link = join(dir, "link")
    symlink(closed, link)
    assert_true(Bool(_private_error(link)))
    chmod(closed, 0o770)
    var err = _private_error(closed)
    assert_equal(err.value().kind, RecordError.IO)
    assert_equal(err.value().io.kind, IoError.PERMISSION_DENIED)
    assert_equal(
        String(err.value()),
        "cannot use the state directory: the state directory is not a private directory of the updater",
    )
    var gone = _private_error(join(dir, "absent"))
    assert_equal(String(gone.value()), "cannot use the state directory: No such file or directory (os error 2)")


def _pinned_verdicts(mut verdicts: List[Verdict], mut jsons: List[String]):
    verdicts.append(Verdict.succeeded(True))
    jsons.append('{"Succeeded":{"promotion_pending":true}}')
    verdicts.append(Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT))
    jsons.append('{"Failed":{"phase":"after_commit","class":"environment"}}')
    verdicts.append(Verdict.deferred(Optional[UInt64](UInt64(5))))
    jsons.append('{"Deferred":{"retry_after_secs":5}}')
    verdicts.append(Verdict.deferred(Optional[UInt64]()))
    jsons.append('{"Deferred":{"retry_after_secs":null}}')
    verdicts.append(Verdict.halt())
    jsons.append('"Halt"')


def _pinned_states(mut states: List[State], mut jsons: List[String]):
    states.append(State.pending())
    jsons.append('{"state":"pending"}')
    states.append(State.running(_stamp("b", 7), 9))
    jsons.append('{"state":"running","started":{"boot_id":"b","mono_secs":7},"deadline_secs":9}')
    states.append(State.done(Optional[Int32](Int32(75)), Optional[String]("{}")))
    jsons.append('{"state":"done","code":75,"last_line":"{}"}')
    states.append(State.finished(Verdict.halt(), Optional[String]("x")))
    jsons.append('{"state":"finished","verdict":"Halt","reason":"x"}')


# Proves the JSON of the record, its states and its verdicts is as the Rust writes it and reads back to the same values: the
# five verdicts, the four states and the whole record, compact. Catches a change to the persisted schema, which an older or a
# newer updater reads.
def test_the_record_on_disk_has_this_shape() raises:
    var verdicts = List[Verdict]()
    var verdict_jsons = List[String]()
    _pinned_verdicts(verdicts, verdict_jsons)
    for i in range(len(verdicts)):
        assert_equal(verdict_to_value(verdicts[i]).serialize(), verdict_jsons[i])
        assert_equal(verdict_from_value(parse(verdict_jsons[i])), verdicts[i])
    var states = List[State]()
    var state_jsons = List[String]()
    _pinned_states(states, state_jsons)
    for i in range(len(states)):
        assert_equal(state_to_value(states[i]).serialize(), state_jsons[i])
        assert_true(state_from_value(parse(state_jsons[i])) == states[i], state_jsons[i])
    var progress = Progress()
    progress.committed = True
    progress.then = Optional[Verdict](Verdict.deferred(Optional[UInt64]()))
    progress.retry = 2
    progress.verify_started = Optional[Stamp](_stamp("b", 7))
    progress.reason = Optional[String]("remote_down")
    var rec = Record(
        SCHEMA,
        "svc",
        "2.0.0",
        "abc",
        "0123",
        Optional[String]("def"),
        7,
        "/state/params.toml",
        Step.VERIFY,
        2,
        State.pending(),
        HookSel.PREVIOUS,
        progress^,
    )
    var json = '{"schema":1,"service":"svc","target_version":"2.0.0","artifact_digest":"abc","tarball_digest":"0123","previous_digest":"def","generation":7,"params":"/state/params.toml","step":"verify","attempt":2,"state":{"state":"pending"},"hook":"previous","progress":{"committed":true,"promotion_pending":false,"then":{"Deferred":{"retry_after_secs":null}},"retry":2,"verify_started":{"boot_id":"b","mono_secs":7},"watching":null,"reason":"remote_down"}}'
    assert_equal(record_to_json(rec), json)
    assert_true(record_from_json(json) == rec)


# Proves every name in the record that is not a state or a verdict is pinned: each step, hook choice, phase and class is
# written as this string and read back from it. Catches a renamed variant (a lost `rename_all`, a new spelling), which would
# fail here and not in the updater of the next release.
def test_every_variant_name_in_the_record_is_pinned() raises:
    var steps: List[Step] = [
        Step.PREPARE,
        Step.CUTOVER,
        Step.VERIFY,
        Step.ROLLBACK,
        Step.CLEANUP,
        Step.UNINSTALL,
        Step.DRAIN,
        Step.RESUME,
    ]
    var step_names: List[String] = ["prepare", "cutover", "verify", "rollback", "cleanup", "uninstall", "drain", "resume"]
    for i in range(len(steps)):
        assert_equal(step_to_value(steps[i]).serialize(), '"' + step_names[i] + '"')
        assert_equal(step_from_value(parse('"' + step_names[i] + '"')), steps[i])
    assert_equal(hook_sel_to_value(HookSel.NEW).serialize(), '"new"')
    assert_equal(hook_sel_to_value(HookSel.PREVIOUS).serialize(), '"previous"')
    assert_true(hook_sel_from_value(parse('"new"')) == HookSel.NEW)
    assert_true(hook_sel_from_value(parse('"previous"')) == HookSel.PREVIOUS)
    var phases: List[Phase] = [
        Phase.BEFORE_COMMIT,
        Phase.GATE_RELEASE,
        Phase.GATE_ENVIRONMENT,
        Phase.AFTER_COMMIT,
        Phase.HALT,
    ]
    var phase_names: List[String] = ["before_commit", "gate_release", "gate_environment", "after_commit", "halt"]
    for i in range(len(phases)):
        assert_equal(phase_to_value(phases[i]).serialize(), '"' + phase_names[i] + '"')
        assert_equal(phase_from_value(parse('"' + phase_names[i] + '"')), phases[i])
    assert_equal(class_to_value(Class.RELEASE).serialize(), '"release"')
    assert_equal(class_to_value(Class.ENVIRONMENT).serialize(), '"environment"')
    assert_equal(class_from_value(parse('"release"')), Class.RELEASE)
    assert_equal(class_from_value(parse('"environment"')), Class.ENVIRONMENT)


# Proves a running step without the `unbounded` member reads as bounded and is written back as it was, and an unbounded one
# writes the member after `deadline_secs` and reads it back. Catches `unbounded` made required on read, or written for a
# bounded step in bytes the earlier records do not have.
def test_an_old_running_record_without_the_unbounded_field_reads_as_bounded() raises:
    var old = '{"state":"running","started":{"boot_id":"b","mono_secs":7},"deadline_secs":9}'
    var state = state_from_value(parse(old))
    assert_true(state == State.running(_stamp("b", 7), 9, False))
    assert_false(state.unbounded)
    assert_equal(state_to_value(state).serialize(), old)
    var unbounded = State.running(_stamp("b", 7), 7, True)
    var json = '{"state":"running","started":{"boot_id":"b","mono_secs":7},"deadline_secs":7,"unbounded":true}'
    assert_equal(state_to_value(unbounded).serialize(), json)
    assert_true(state_from_value(parse(json)) == unbounded)
    assert_false(state_from_value(parse(json)) == state_from_value(parse(old)))


# Proves a record of schema 1 written before `order_try` existed (a committed fixture, never regenerated) still loads, with no
# try, and is written back as the same JSON value. Catches `order_try` made a required field.
def test_a_step_record_written_before_order_try_existed_still_loads() raises:
    var dir = scratch(test_tmpdir(), "rec_before_try")
    var text = read_text("golden/before-order-try/finished.json")
    _put(join(dir, RECORD_FILE), text)
    var loaded = RecordStore(dir).load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    var rec = loaded.record.take()
    assert_false(Bool(rec.order_try))
    assert_equal(rec.target_version, "2.0.0")
    assert_true(rec.state == State.finished(Verdict.succeeded(False), Optional[String]()))
    assert_equal(record_to_value(rec).serialize(), parse(text).serialize())


# Proves the try is kept on the disk and an unknown member does not break loading: `order_try` is written as a number and read
# back, and a record that also holds a member no release writes still loads as the same record. Catches a try lost on the
# disk, or an older reader that a record with a try breaks.
def test_the_order_try_is_kept_and_an_unknown_key_does_not_break_loading() raises:
    var dir = scratch(test_tmpdir(), "rec_try")
    var store = RecordStore(dir)
    var rec = _record()
    rec.order_try = Optional[UInt64](UInt64(7))
    store.save(rec)
    var written = parse(read_text(join(dir, RECORD_FILE)))
    assert_equal(written.get("order_try").as_uint64(), UInt64(7))
    assert_true(store.load() == Loaded.current(rec.copy()))
    written.set_member("written_by_a_later_release", parse('"x"'))
    var edited = written.serialize()
    write_atomic(dir, RECORD_FILE, edited.as_bytes())
    assert_true(store.load() == Loaded.current(rec.copy()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
