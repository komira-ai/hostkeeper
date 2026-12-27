# =============================================================================
# test_kbf_tag.mojo -- the step record held to the bytes of kbf at the tag
# `v0.0.64` (commit `8f90d0604794f3fee057e71647c7e1c1e034fa2e`), the source of
# the Rust crate. The port of the record parts of crates/hostkeeper-steps/tests/
# kbf_tag.rs.
# =============================================================================
#
# Ported: reads_step_record_written_by_kbf_tag, reads_a_kbf_record_without_the_
# defaulted_reason, reads_a_kbf_record_with_an_unknown_field, writes_the_bytes_kbf_tag_
# wrote, kbf_tag_reader_contract_documented, reads_and_writes_the_record_kbf_ci_
# pinned_at_the_tag, the_state_and_verdict_forms_kbf_ci_pinned_at_the_tag, and the
# store's part of a_newer_kbf_record_is_read_only (the record reads as newer, and its
# file keeps its bytes and is alone in its directory); and of constants_match_kbf_at_
# the_tag the record's own constants and unit names.
#
# In test_runner_record.mojo (they run the runner): the runner's part of a_newer_kbf_record_is_read_only (`run`,
# `last_result` and `clear_halt` refuse a newer record with `RecordNewer(2)`, and no step
# runs); the runner's constants of constants_match_kbf_at_the_tag (`UPDATER_PROTOCOL`,
# `DEFAULT_RETRY_SECS`, `WATCH_POLL_SECS`, `MAX_RETRY_SECS`, `REASON_ARTIFACT_CHANGED`,
# `REASON_HALT_CLEARED`); and its `Layout` part (`current_path`, `previous_path`, `stage`
# and `switch`), with the self-update.
#
# Files read: golden/kbf-v0.0.64/ (staged from //crates/hostkeeper-steps:tests/fixtures/
# kbf-v0.0.64: README.md, done.json, finished.json, kbf-ci-pinned.json, newer-schema.json,
# pending.json, reason-absent.json, running.json, unknown-field.json) and golden/MIGRATION.md
# (staged from //:MIGRATION.md).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._json import parse
from hostkeeper_steps._sys import join, list_names, read_file, read_text
from hostkeeper_steps.clock import BootId, Stamp
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.record import (
    PARAMS_FILE,
    RECORD_FILE,
    REASON_UPDATER_OLD,
    SCHEMA,
    HookSel,
    Loaded,
    Progress,
    Record,
    State,
    unit_name,
)
from hostkeeper_steps.record_json import (
    record_from_json,
    record_to_json,
    state_from_value,
    state_to_value,
    verdict_from_value,
    verdict_to_value,
)
from hostkeeper_steps.record_store import RecordStore

comptime _TAG = "v0.0.64"
comptime _COMMIT = "8f90d0604794f3fee057e71647c7e1c1e034fa2e"
comptime _FIXTURES = "golden/kbf-v0.0.64"


def _fixture(name: String) raises -> String:
    return read_text(join(_FIXTURES, name + ".json"))


def _stamp(boot: String, secs: UInt64) -> Stamp:
    var id = Optional[BootId]()
    try:
        id = Optional[BootId](BootId.new("a test", boot))
    except:
        pass
    return Stamp(id^, secs)


def _repeat(pair: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += pair
    return out^


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _base(service: String, version: String, generation: UInt64, step: Step) -> Record:
    return Record(
        1,
        service.copy(),
        version.copy(),
        _repeat("ab", 32),
        _repeat("cd", 32),
        Optional[String](_repeat("ef", 32)),
        generation,
        "/var/lib/updater/state/" + service + "/params.toml",
        step,
        1,
        State.pending(),
        HookSel.NEW,
        Progress(),
    )


def _expected(name: String) raises -> Record:
    """The record each state fixture holds, built field by field."""
    if name == "pending":
        var rec = _base("web", "2.0.0", 1, Step.PREPARE)
        rec.previous_digest = None
        return rec^
    if name == "running":
        var rec = _base("web", "2.0.0", 3, Step.VERIFY)
        rec.state = State.running(_stamp("boot-one", 4200), 1600)
        rec.progress.verify_started = Optional[Stamp](_stamp("boot-one", 4100))
        return rec^
    if name == "done":
        var rec = _base("api", "1.4.2", 12, Step.ROLLBACK)
        rec.attempt = 2
        rec.state = State.done(Optional[Int32](Int32(75)), Optional[String]('{"retry_after_secs":100}'))
        rec.hook = HookSel.PREVIOUS
        rec.progress.committed = True
        rec.progress.then = Optional[Verdict](Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT))
        rec.progress.retry = 2
        rec.progress.reason = Optional[String]("remote_down")
        return rec^
    if name == "finished":
        var rec = _base("api", "1.4.2", 13, Step.VERIFY)
        rec.state = State.finished(Verdict.succeeded(True), Optional[String]())
        rec.progress.promotion_pending = True
        rec.progress.verify_started = Optional[Stamp](_stamp("boot-two", 90))
        rec.progress.watching = Optional[Stamp](_stamp("boot-two", 95))
        return rec^
    raise Error("no state fixture named " + name)


def _states() -> List[String]:
    return ["pending", "running", "done", "finished"]


def _load_current(dir: String) raises -> Record:
    var loaded = RecordStore(dir).load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    return loaded.record.take()


# Proves a reader that understands a record kbf wrote: each of the four states, with its options, hook and progress, loads as
# the record it is. Catches a reader that no longer understands a record kbf wrote.
def test_reads_step_record_written_by_kbf_tag() raises:
    for name in _states():
        var dir = scratch(test_tmpdir(), "kbf_read_" + name)
        _put(join(dir, RECORD_FILE), _fixture(name))
        assert_true(RecordStore(dir).load() == Loaded.current(_expected(name)), name)


# Proves a record whose `progress` has no `reason` (the member is defaulted) loads with `reason` none, as the canonical
# `pending` record, and saving it writes the canonical bytes, `reason` included as null. Catches a reader that rejects a
# record that lacks a defaulted member.
def test_reads_a_kbf_record_without_the_defaulted_reason() raises:
    var dir = scratch(test_tmpdir(), "kbf_reason_absent")
    var text = _fixture("reason-absent")
    assert_false("reason" in text)
    _put(join(dir, RECORD_FILE), text)
    var store = RecordStore(dir)
    var record = _load_current(dir)
    assert_false(Bool(record.progress.reason))
    assert_true(record == _expected("pending"))
    store.save(record)
    assert_equal(read_text(join(dir, RECORD_FILE)), _fixture("pending"))


# Proves a record of the same schema that carries members this reader does not know, at the top level and inside `progress`,
# loads as the canonical `pending` record, and saving it writes the canonical bytes without them. Catches a reader that
# refuses a record because of a member it does not know.
def test_reads_a_kbf_record_with_an_unknown_field() raises:
    var dir = scratch(test_tmpdir(), "kbf_unknown_field")
    var text = _fixture("unknown-field")
    assert_equal(len(text.split("added_later")) - 1, 2)
    _put(join(dir, RECORD_FILE), text)
    var store = RecordStore(dir)
    assert_true(store.load() == Loaded.current(_expected("pending")))
    store.save(_expected("pending"))
    var written = read_text(join(dir, RECORD_FILE))
    assert_false("added_later" in written)
    assert_equal(written, _fixture("pending"))


# Proves the on-disk format is the one kbf's writer wrote: saving each record writes exactly the bytes of its fixture (member
# order, names, tags, indent, no trailing newline). Catches a change of the on-disk format.
def test_writes_the_bytes_kbf_tag_wrote() raises:
    for name in _states():
        var dir = scratch(test_tmpdir(), "kbf_write_" + name)
        RecordStore(dir).save(_expected(name))
        assert_equal(read_text(join(dir, RECORD_FILE)), _fixture(name), name)


# Proves a record of a newer schema is read as newer, never rewritten or answered as if it were ours: it loads as `Newer` with
# its schema, the file keeps its bytes, and nothing else appears beside it. Catches a record of a newer schema being run over
# or rewritten.
def test_a_newer_kbf_record_is_read_only() raises:
    var dir = scratch(test_tmpdir(), "kbf_newer")
    var text = _fixture("newer-schema")
    _put(join(dir, RECORD_FILE), text)
    assert_true(RecordStore(dir).load() == Loaded.newer(2))
    assert_equal(read_text(join(dir, RECORD_FILE)), text)
    var names = list_names(dir)
    assert_equal(len(names), 1)
    assert_equal(names[0], RECORD_FILE)


def _contains_all(text: String, words: List[String]) -> Bool:
    for word in words:
        if word not in text:
            return False
    return True


# Proves the import record has not drifted from its documents: the migration note and the fixtures' README name the tag and the
# commit, the note has its section naming every state, the README lists exactly the files that exist, and the schema is the one
# they state. Catches fixtures and documents that no longer say the same thing.
def test_kbf_tag_reader_contract_documented() raises:
    var migration = read_text("golden/MIGRATION.md")
    var readme = read_text(join(_FIXTURES, "README.md"))
    assert_true(_TAG in migration)
    assert_true(_COMMIT in migration)
    assert_true(_TAG in readme)
    assert_true(_COMMIT in readme)

    var heading = "## Step records written by kbf\n"
    var parts = migration.split(heading)
    assert_true(len(parts) >= 2, "the section exists")
    var section = String(parts[1].split("\n## ")[0])
    for name in _states():
        assert_true("`" + name + "`" in section, "section names " + name)

    var files = list_names(_FIXTURES)
    var want: List[String] = [
        "README.md",
        "done.json",
        "finished.json",
        "kbf-ci-pinned.json",
        "newer-schema.json",
        "pending.json",
        "reason-absent.json",
        "running.json",
        "unknown-field.json",
    ]
    assert_equal(len(files), len(want))
    for i in range(len(want)):
        assert_equal(files[i], want[i])
    for file in files:
        assert_true("`" + file + "`" in readme or file == "README.md", file)
    assert_true("`SCHEMA` 1" in readme)
    assert_equal(SCHEMA, UInt32(1))


def _kbf_ci_record() raises -> Record:
    """The record the tag's own CI test `the_record_on_disk_has_this_shape` builds, field by field."""
    var progress = Progress()
    progress.committed = True
    progress.then = Optional[Verdict](Verdict.deferred(Optional[UInt64]()))
    progress.retry = 2
    progress.verify_started = Optional[Stamp](_stamp("b", 7))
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
        State.pending(),
        HookSel.PREVIOUS,
        progress^,
    )


# Proves the record kbf's CI pinned at the tag is the same here: the fixture holds the compact text that test asserted (no
# line feed in it), this code reads it as the same record, directly and through the store, and writes exactly those bytes from
# it. Catches a change to the record's JSON from what kbf pinned.
def test_reads_and_writes_the_record_kbf_ci_pinned_at_the_tag() raises:
    var bytes = read_file(join(_FIXTURES, "kbf-ci-pinned.json"))
    for b in bytes:
        assert_true(b != UInt8(0x0A), "no line feed")
    var text = read_text(join(_FIXTURES, "kbf-ci-pinned.json"))
    var record = _kbf_ci_record()
    assert_true(record_from_json(text) == record)
    assert_equal(record_to_json(record), text)
    var dir = scratch(test_tmpdir(), "kbf_ci_pinned")
    _put(join(dir, RECORD_FILE), text)
    assert_true(RecordStore(dir).load() == Loaded.current(record^))


# Proves the JSON strings kbf's CI test asserted for the states and the verdicts are written and read identically here.
# Catches a renamed or re-shaped state or verdict.
def test_the_state_and_verdict_forms_kbf_ci_pinned_at_the_tag() raises:
    var verdicts = List[Verdict]()
    var verdict_jsons = List[String]()
    verdicts.append(Verdict.succeeded(True))
    verdict_jsons.append('{"Succeeded":{"promotion_pending":true}}')
    verdicts.append(Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT))
    verdict_jsons.append('{"Failed":{"phase":"after_commit","class":"environment"}}')
    verdicts.append(Verdict.deferred(Optional[UInt64](UInt64(5))))
    verdict_jsons.append('{"Deferred":{"retry_after_secs":5}}')
    verdicts.append(Verdict.deferred(Optional[UInt64]()))
    verdict_jsons.append('{"Deferred":{"retry_after_secs":null}}')
    verdicts.append(Verdict.halt())
    verdict_jsons.append('"Halt"')
    for i in range(len(verdicts)):
        assert_equal(verdict_to_value(verdicts[i]).serialize(), verdict_jsons[i])
        assert_equal(verdict_from_value(parse(verdict_jsons[i])), verdicts[i])
    var states = List[State]()
    var state_jsons = List[String]()
    states.append(State.pending())
    state_jsons.append('{"state":"pending"}')
    states.append(State.running(_stamp("b", 7), 9))
    state_jsons.append('{"state":"running","started":{"boot_id":"b","mono_secs":7},"deadline_secs":9}')
    states.append(State.done(Optional[Int32](Int32(75)), Optional[String]("{}")))
    state_jsons.append('{"state":"done","code":75,"last_line":"{}"}')
    states.append(State.finished(Verdict.halt(), Optional[String]("x")))
    state_jsons.append('{"state":"finished","verdict":"Halt","reason":"x"}')
    for i in range(len(states)):
        assert_equal(state_to_value(states[i]).serialize(), state_jsons[i])
        assert_true(state_from_value(parse(state_jsons[i])) == states[i], state_jsons[i])


# Proves the names, numbers and texts of the record that a host, a unit or a file on disk sees are what kbf had at the tag: the
# schema, the file names, the reason a newer updater clears, and the unit name of every step (the literals are copied from
# kbf's source). Catches a change to a name that a host sees.
def test_constants_match_kbf_at_the_tag() raises:
    assert_equal(SCHEMA, UInt32(1))
    assert_equal(String(RECORD_FILE), "step-record.json")
    assert_equal(String(PARAMS_FILE), "params.toml")
    assert_equal(String(REASON_UPDATER_OLD), "updater_old")
    var record = _expected("running")
    record.service = "svc"
    record.generation = 7
    assert_equal(record.unit(Step.CUTOVER), "updater-svc-cutover-7")
    assert_equal(record.unit(Step.CLEANUP), "updater-svc-cleanup-7")
    var steps = Step.all()
    var want: List[String] = [
        "updater-tierstore-prepare-7",
        "updater-tierstore-cutover-7",
        "updater-tierstore-verify-7",
        "updater-tierstore-rollback-7",
        "updater-tierstore-cleanup-7",
    ]
    assert_equal(len(steps), len(want))
    for i in range(len(steps)):
        assert_equal(unit_name("tierstore", steps[i], 7), want[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
