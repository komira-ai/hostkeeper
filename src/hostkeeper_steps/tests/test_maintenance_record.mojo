# =============================================================================
# test_maintenance_record.mojo -- the maintenance record's file: what this version writes reads back equal, a newer schema is
# refused untouched, a record that does not read is set aside only by `clear_record`, and a record that breaks a rule is
# neither written nor read.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/maintenance_run/record.rs, every test of it (the eleven first below), with two
# tests and a row new in the Mojo port (the last three).
#
# Changes from the Rust: the store's test seam is the step record's `CrashGate` (data, `CrashGate.at(points)`), not a closure;
# a record is written as JSON text in the tests that need a file that breaks a rule (the Rust edits a `serde_json::Value`);
# the crash test builds the later record by setting the fields a turn's first step sets, where the Rust runs the machine (the
# machine's tests are `test_maintenance_machine`); a corrupt JSON text is refused with komira's `end of input` where serde
# says `EOF while parsing a value`.
#
# Tests (each proves, and catches):
#   test_a_record_written_by_this_version_reads_back_equal -- a record with every member set and one with none round-trip equal
#     through the store, and the file holds exactly the bytes the writer gives, with no key for a member that is not set.
#     Catches a member lost or changed on the way to disk and back, a key written for a member that is not set, and a file not at
#     its name.
#   test_the_record_of_the_documented_schema_reads -- a record with every key, and a key of a later release, reads; the boot
#     id, the drained services and the reasons come back as written. Catches the keys of the file renamed, and an unknown key
#     refused.
#   test_a_newer_schema_record_is_refused_and_left_untouched -- a record of schema 2 loads as newer; a save and a clear_record
#     of it are refused naming the schema and the file keeps its bytes and is not set aside. Catches a newer record read as this
#     schema, written over, or set aside.
#   test_a_corrupt_record_is_set_aside_only_by_clear_record -- a text that is not JSON is corrupt; a save does not write over
#     it; clear_record renames it to the `.corrupt` file with its bytes, returns why (komira's `end of input`), and a new turn
#     can then be saved. Catches a record that does not read written over, so that what broke is lost.
#   test_clear_record_refuses_an_absent_record_and_one_that_reads -- an absent record and one that reads are each refused by
#     name and left as they were. Catches clear_record touching a record that is fine.
#   test_a_record_that_cannot_be_read_is_an_io_error_and_not_set_aside -- a directory in the record's place is an `IO` error to
#     load and to clear, and stays where it is. Catches a read that fails for a reason of the directory taken for a corrupt
#     record, and so set aside.
#   test_a_file_that_breaks_a_rule_of_the_record_is_corrupt -- each rule of `check` (an empty id, no kind, kinds out of order or
#     repeated, a service twice, drained not the first of services) read from a file is corrupt, and the message names what
#     broke, word for word. Catches a file that breaks a rule read as a record.
#   test_a_file_with_a_value_that_is_not_one_is_corrupt -- a boot id of white space, a service name that is not one, a kind or
#     a step that is not one, and a file with no schema are each corrupt. Catches a value that is not one accepted, or refused
#     without saying which.
#   test_a_record_that_breaks_a_rule_is_neither_made_nor_written -- `MaintenanceRecord.new()` refuses an empty id, no kind, a kind
#     twice (after sorting) and a service twice; a save of a record that breaks a rule is `INVALID` and writes nothing. Catches
#     a save that writes a record it could not read back.
#   test_the_store_of_a_state_directory_is_the_maintenance_directory_beside_it -- `beside` is `maintenance` in the parent of the
#     state directory (in the root for a state directory in the root; relative for a relative one), and `record_path` is the
#     record's file in it. Catches the directory placed in the state directory, where a service's directory of the same name
#     could meet it.
#   test_a_crash_before_a_write_keeps_the_old_record_and_after_it_the_new -- a gate stopped before the write leaves the old
#     record; one stopped after it leaves the new; the gate's seen points are `BeforeWrite(n)` and `AfterWrite(n)`; a later
#     write of the same store passes. Catches a save that touches the file before its write point, or does not leave the new
#     record once past it.
#   test_a_copy_of_a_store_counts_the_writes_of_the_store -- (new) the writes of a store and of its copy are numbered as one, so
#     a gate that stops at the second write stops the copy's. Catches a copy that starts its own count, which would let a crash
#     test of a daemon that hands the store around stop at no write.
#   test_a_record_file_that_is_not_utf8_is_corrupt -- (new) the bytes of a file that is not UTF-8 are refused as corrupt with
#     `invalid unicode code point`, as the step record's store does. Catches a lossy decode that reads a damaged file.
#   test_a_second_corrupt_record_replaces_the_first_set_aside -- (new) a record set aside when an earlier one is already in the
#     `.corrupt` file replaces it. Catches a rename that fails over an earlier file and leaves the new turn unwritable.
# =============================================================================

from runtime_paths import test_tmpdir
from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps._sys import join, lstat, mkdir, read_file, read_text, write_atomic
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.maintenance_json import record_to_pretty
from hostkeeper_steps.maintenance_record import (
    InvalidRecord,
    Kind,
    MAINTENANCE_CORRUPT_FILE,
    MAINTENANCE_DIR,
    MAINTENANCE_RECORD_FILE,
    MAINTENANCE_SCHEMA,
    MaintenanceRecord,
    RunStep,
)
from hostkeeper_steps.maintenance_rig import boot, full_record, kinds_of, record, services
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceRecordError, MaintenanceStore
from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _write_file(dir: String, text: String) raises:
    """Puts `text` in the record's file of `dir`."""
    _put(join(dir, MAINTENANCE_RECORD_FILE), text)


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _current(store: MaintenanceStore) raises -> MaintenanceRecord:
    """The record the store loads, which must be a current one."""
    var loaded = store.load()
    assert_equal(loaded.kind, MaintenanceLoaded.CURRENT)
    return loaded.record.take()


def _load_error(store: MaintenanceStore) raises -> MaintenanceRecordError:
    """What loading fails with; raises when it loads."""
    try:
        _ = store.load()
    except e:
        return e^
    raise Error("the record loaded")


def _save_error(store: MaintenanceStore, rec: MaintenanceRecord) raises -> MaintenanceRecordError:
    """What saving `rec` fails with; raises when it is saved."""
    try:
        store.save(rec)
    except e:
        return e^
    raise Error("the record was saved")


def _clear_error(store: MaintenanceStore) raises -> MaintenanceRecordError:
    """What `clear_record` fails with; raises when it clears."""
    try:
        _ = store.clear_record()
    except e:
        return e^
    raise Error("the record was cleared")


def _corrupt_why(store: MaintenanceStore) raises -> String:
    """Why the record does not read: the text of a `CORRUPT` refusal."""
    var failure = _load_error(store)
    assert_equal(failure.kind, MaintenanceRecordError.CORRUPT)
    return failure.text.copy()


def _refused(run: String, order: String, kinds: List[Kind], names: List[String]) raises -> InvalidRecord:
    """The rule `MaintenanceRecord.new()` refuses the turn for; raises when it is made."""
    var planned = services(names)
    try:
        _ = MaintenanceRecord.new(run, order, UInt64(1), kinds, planned^)
    except e:
        return e^
    raise Error("the record was made")


def _same_bytes(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _same_names(have: List[ServiceName], want: List[String]) -> Bool:
    if len(have) != len(want):
        return False
    for i in range(len(have)):
        if have[i].as_str() != want[i]:
            return False
    return True


def _is_there(path: String) raises -> Bool:
    return Bool(lstat(path))


# Proves a record with every member set and one with none round-trip equal through the store, that the bytes on disk are the
# writer's bytes, and that the file of a new record holds no key for a member that is not set. Catches a member lost or changed
# on the way to disk and back, a key written for a member that is not set, and a file not at its name.
def test_a_record_written_by_this_version_reads_back_equal() raises:
    var dir = scratch(test_tmpdir(), "mu_roundtrip")
    var store = MaintenanceStore(dir)
    assert_true(store.load() == MaintenanceLoaded.absent())

    var full = full_record()
    assert_true(full.kinds[0].reboot_under_way.value() == boot(1))
    store.save(full)
    assert_true(_current(store) == full)
    assert_true(_same_bytes(read_file(join(dir, MAINTENANCE_RECORD_FILE)), record_to_pretty(full)))

    var fresh = record(kinds_of(Kind.macos()), List[String]())
    store.save(fresh)
    assert_true(_current(store) == fresh)
    assert_equal(
        read_text(join(dir, MAINTENANCE_RECORD_FILE)),
        String(
            "{\n"
            '  "schema": 1,\n'
            '  "run_id": "run-1",\n'
            '  "order_id": "order-1",\n'
            '  "order_try": 1,\n'
            '  "kinds": [\n'
            "    {\n"
            '      "kind": "macos",\n'
            '      "applied": false\n'
            "    }\n"
            "  ],\n"
            '  "services": [],\n'
            '  "drained": [],\n'
            '  "step": "stage",\n'
            '  "running": false\n'
            "}"
        ),
    )
    assert_equal(fresh.schema, MAINTENANCE_SCHEMA)


# Proves a record as the module's documentation shows it, with every key and a key of a later release, reads, and that the
# boot id, the drained services and the reasons come back as written. Catches the keys of the file renamed, and an unknown key
# refused.
def test_the_record_of_the_documented_schema_reads() raises:
    var dir = scratch(test_tmpdir(), "mu_documented")
    var store = MaintenanceStore(dir)
    _write_file(
        dir,
        """{
          "schema": 1,
          "run_id": "run-7",
          "order_id": "order-12",
          "order_try": 2,
          "kinds": [
            { "kind": "linux", "applied": true },
            { "kind": "reboot", "applied": false,
              "reboot_under_way": "0b6f3f3e-2a43-4b83-9a0a-6e0f1a8d1c55" }
          ],
          "services": ["js-agent", "tierstore"],
          "drained": ["js-agent", "tierstore"],
          "step": "put_back",
          "running": true,
          "deferred": "drain tierstore: the drain deadline passed",
          "halted": "resume tierstore: exit 1",
          "put_back": "apply linux: exit 1",
          "a_key_of_a_later_release": 1
        }""",
    )
    var rec = _current(store)
    assert_equal(rec.run_id, "run-7")
    assert_equal(rec.order_id, "order-12")
    assert_equal(rec.order_try, UInt64(2))
    assert_true(rec.step == RunStep.put_back())
    assert_true(rec.running)
    assert_true(rec.kinds[0].applied)
    assert_false(Bool(rec.kinds[0].reboot_under_way))
    assert_equal(rec.kinds[1].reboot_under_way.value().as_str(), "0b6f3f3e-2a43-4b83-9a0a-6e0f1a8d1c55")
    assert_true(_same_names(rec.drained, _names("js-agent", "tierstore")))
    assert_equal(rec.deferred.value(), "drain tierstore: the drain deadline passed")
    assert_equal(rec.halted.value(), "resume tierstore: exit 1")
    assert_equal(rec.put_back.value(), "apply linux: exit 1")


# Proves a record of a newer schema loads as newer, and that a save and a clear_record of it are refused (naming the schema) with
# the file keeping its bytes and no `.corrupt` file made. Catches a record of a newer schema read as this one, written over by a
# save, or set aside by clear_record.
def test_a_newer_schema_record_is_refused_and_left_untouched() raises:
    var dir = scratch(test_tmpdir(), "mu_newer")
    var store = MaintenanceStore(dir)
    var text = String('{"schema": 2, "run_id": "run-9", "steps_of_a_later_release": []}')
    _write_file(dir, text)

    assert_true(store.load() == MaintenanceLoaded.newer(UInt64(2)))
    var saved = _save_error(store, record(kinds_of(Kind.linux()), List[String]()))
    assert_equal(saved.kind, MaintenanceRecordError.NEWER)
    assert_equal(saved.schema, UInt64(2))
    var cleared = _clear_error(store)
    assert_equal(cleared.kind, MaintenanceRecordError.NEWER)
    assert_equal(
        String(cleared), "the maintenance record has schema 2, of a newer hostkeeper; it is left as it is"
    )
    assert_equal(read_text(join(dir, MAINTENANCE_RECORD_FILE)), text)
    assert_false(_is_there(join(dir, MAINTENANCE_CORRUPT_FILE)))


# Proves a record that does not read is not written over by a save, that only clear_record sets it aside (its bytes kept under the
# `.corrupt` name, the reason returned), and that a new turn can be written after. Catches a record that does not read written
# over by a save, so that what broke is lost.
def test_a_corrupt_record_is_set_aside_only_by_clear_record() raises:
    var dir = scratch(test_tmpdir(), "mu_corrupt")
    var store = MaintenanceStore(dir)
    var text = String('{"schema": 1, "run_id": ')
    _write_file(dir, text)

    var broke = _corrupt_why(store)
    var saved = _save_error(store, record(kinds_of(Kind.linux()), List[String]()))
    assert_equal(saved.kind, MaintenanceRecordError.CORRUPT)
    assert_equal(String(saved), "the maintenance record is not readable: " + broke)
    assert_equal(read_text(join(dir, MAINTENANCE_RECORD_FILE)), text)

    var why = store.clear_record()
    assert_true("end of input" in why, why)
    assert_equal(why, broke)
    assert_false(_is_there(join(dir, MAINTENANCE_RECORD_FILE)))
    assert_equal(read_text(join(dir, MAINTENANCE_CORRUPT_FILE)), text)
    assert_true(store.load() == MaintenanceLoaded.absent())

    var fresh = record(kinds_of(Kind.linux()), List[String]())
    store.save(fresh)
    assert_true(_current(store) == fresh)


# Proves clear_record of an absent record and of one that reads are each refused by name, and leave the record and the
# directory as they were. Catches clear_record touching a record that is fine.
def test_clear_record_refuses_an_absent_record_and_one_that_reads() raises:
    var dir = scratch(test_tmpdir(), "mu_clear_refused")
    var store = MaintenanceStore(dir)
    var absent = _clear_error(store)
    assert_equal(absent.kind, MaintenanceRecordError.ABSENT)
    assert_equal(String(absent), "there is no maintenance record")

    var rec = record(kinds_of(Kind.linux()), _names("js-agent"))
    store.save(rec)
    var reads = _clear_error(store)
    assert_equal(reads.kind, MaintenanceRecordError.READS)
    assert_equal(String(reads), "the maintenance record reads; only one that does not is set aside")
    assert_true(_current(store) == rec)
    assert_false(_is_there(join(dir, MAINTENANCE_CORRUPT_FILE)))


# Proves a record that cannot be read for a reason of the directory (a directory in its place) is an `IO` error to load and to
# clear, and is not set aside. Catches such a failure read as a corrupt record, and so set aside.
def test_a_record_that_cannot_be_read_is_an_io_error_and_not_set_aside() raises:
    var dir = scratch(test_tmpdir(), "mu_io")
    var store = MaintenanceStore(dir)
    mkdir(join(dir, MAINTENANCE_RECORD_FILE))
    var loaded = _load_error(store)
    assert_equal(loaded.kind, MaintenanceRecordError.IO)
    assert_true(String(loaded).startswith("cannot use the maintenance directory: "), String(loaded))
    var cleared = _clear_error(store)
    assert_equal(cleared.kind, MaintenanceRecordError.IO)
    assert_true(lstat(join(dir, MAINTENANCE_RECORD_FILE)).value().kind == FileKind.DIRECTORY)
    assert_false(_is_there(join(dir, MAINTENANCE_CORRUPT_FILE)))


def _rules_file(
    run_id: String = '"run-1"',
    order_id: String = '"order-1"',
    kinds: String = '[{"kind":"linux","applied":false}]',
    services: String = '["js-agent","tierstore"]',
    drained: String = '["js-agent"]',
) -> String:
    """A record's JSON text, a member given as the JSON text of its value."""
    return (
        '{"schema":1,"run_id":'
        + run_id
        + ',"order_id":'
        + order_id
        + ',"order_try":1,"kinds":'
        + kinds
        + ',"services":'
        + services
        + ',"drained":'
        + drained
        + ',"step":"drain","running":false}'
    )


# Proves a file that breaks a rule of the record is corrupt and the refusal says what broke, word for word: an empty run_id, an
# empty order_id, no kind, kinds out of order, a kind twice, a service twice, a drained service that is not the first of the
# services; and that the same file with no rule broken reads. Catches a file that breaks a rule read as a record.
def test_a_file_that_breaks_a_rule_of_the_record_is_corrupt() raises:
    var dir = scratch(test_tmpdir(), "mu_rules")
    var store = MaintenanceStore(dir)
    var texts = List[String]()
    var wanted = List[String]()
    texts.append(_rules_file(run_id='""'))
    wanted.append("the maintenance record's run_id is empty")
    texts.append(_rules_file(order_id='""'))
    wanted.append("the maintenance record's order_id is empty")
    texts.append(_rules_file(kinds="[]"))
    wanted.append("the maintenance record names no kind")
    texts.append(_rules_file(kinds='[{"kind":"xcode","applied":false},{"kind":"macos","applied":false}]'))
    wanted.append("the maintenance record's kinds are not each named once, macos first: xcode, macos")
    texts.append(_rules_file(kinds='[{"kind":"linux","applied":false},{"kind":"linux","applied":false}]'))
    wanted.append("the maintenance record's kinds are not each named once, macos first: linux, linux")
    texts.append(_rules_file(services='["js-agent","js-agent"]'))
    wanted.append("the maintenance record names the service js-agent twice")
    texts.append(_rules_file(drained='["tierstore"]'))
    wanted.append("the maintenance record's drained services are not the first of its services")
    for i in range(len(texts)):
        _write_file(dir, texts[i])
        assert_equal(_corrupt_why(store), wanted[i], texts[i])
    _write_file(dir, _rules_file())
    _ = _current(store)


# Proves a boot id of white space, a service name that is not one, a kind that is not one, a step that is not one and a file with
# no schema are each corrupt, the refusal naming the value (or, for the schema, the member). Catches a value that is not one
# accepted, or refused without saying which.
def test_a_file_with_a_value_that_is_not_one_is_corrupt() raises:
    var dir = scratch(test_tmpdir(), "mu_values")
    var store = MaintenanceStore(dir)
    var base = String(
        '{"schema":1,"run_id":"run-1","order_id":"order-1","order_try":1,"kinds":[{"kind":"linux","applied":false}],'
        '"services":["js-agent"],"drained":[],"step":"stage","running":false}'
    )
    var files = List[String]()
    var named = List[String]()
    files.append(base.replace('"applied":false}', '"applied":false,"reboot_under_way":"  "}'))
    named.append("the boot id read from the maintenance record is empty")
    files.append(base.replace('["js-agent"]', '["-js-agent"]'))
    named.append("-js-agent")
    files.append(base.replace('"linux"', '"windows"'))
    named.append("windows")
    files.append(base.replace('"stage"', '"rollback"'))
    named.append("rollback")
    for i in range(len(files)):
        _write_file(dir, files[i])
        var why = _corrupt_why(store)
        assert_true(named[i] in why, why + " names " + named[i])
    _write_file(dir, base.replace('"schema":1,', ""))
    assert_equal(_corrupt_why(store), "missing field `schema`")


# Proves `MaintenanceRecord.new()` refuses an empty run id, an empty order id, no kind, a kind twice (after the kinds are put in
# the order they are applied) and a service twice, naming the rule; and that a save of a record that breaks a rule is refused as
# `INVALID` with the rule's text and writes nothing. Catches a new record taken with no id, no kind, a kind or a service twice,
# and a save that writes a record it could not read back.
def test_a_record_that_breaks_a_rule_is_neither_made_nor_written() raises:
    var linux = kinds_of(Kind.linux())
    assert_true(_refused("", "order-1", linux, _names("js-agent")) == InvalidRecord.empty_id("run_id"))
    assert_true(_refused("run-1", "", linux, _names("js-agent")) == InvalidRecord.empty_id("order_id"))
    assert_true(_refused("run-1", "order-1", List[Kind](), _names("js-agent")) == InvalidRecord.no_kinds())
    assert_true(
        _refused("run-1", "order-1", kinds_of(Kind.reboot(), Kind.linux(), Kind.reboot()), _names("js-agent"))
        == InvalidRecord.kinds("linux, reboot, reboot")
    )
    assert_true(_refused("run-1", "order-1", linux, _names("a", "a")) == InvalidRecord.repeated_service("a"))

    var dir = scratch(test_tmpdir(), "mu_invalid_save")
    var store = MaintenanceStore(dir)
    var rec = record(linux, _names("js-agent"))
    rec.drained = services(_names("tierstore"))
    var saved = _save_error(store, rec)
    assert_equal(saved.kind, MaintenanceRecordError.INVALID)
    assert_equal(
        String(saved),
        "the maintenance record is not written: the maintenance record's drained services are not the first of its services",
    )
    assert_true(store.load() == MaintenanceLoaded.absent())
    assert_false(_is_there(join(dir, MAINTENANCE_RECORD_FILE)))


# Proves the store of a state directory keeps its record in `maintenance` in the directory's parent (in the root for a state
# directory in the root, relative for a relative one, and for a bare name as `Path::parent` has it: the empty parent), and that
# `record_path` is the record's file there. Catches the record's directory placed in the state directory, where a service's
# directory of the same name could meet it.
def test_the_store_of_a_state_directory_is_the_maintenance_directory_beside_it() raises:
    var store = MaintenanceStore.beside("/var/lib/updater/state")
    assert_equal(store.dir(), "/var/lib/updater/maintenance")
    assert_equal(store.record_path(), "/var/lib/updater/maintenance/" + MAINTENANCE_RECORD_FILE)
    assert_equal(MAINTENANCE_DIR, "maintenance")
    assert_equal(MaintenanceStore.beside("/").dir(), "/maintenance")
    assert_equal(MaintenanceStore.beside("/state").dir(), "/maintenance")
    assert_equal(MaintenanceStore.beside("var/state").dir(), "var/maintenance")
    assert_equal(MaintenanceStore.beside("state").dir(), "maintenance")


# Proves a save stopped before its write point leaves the old record, one stopped after it leaves the new (the refusal's text is
# `stopped at AfterWrite(1)`), the gate is asked at `BeforeWrite(n)` then `AfterWrite(n)` of each write, and a later write of the
# same store is not stopped. Catches a save that touches the file before its write point, or does not leave the new record once
# past it.
def test_a_crash_before_a_write_keeps_the_old_record_and_after_it_the_new() raises:
    var dir = scratch(test_tmpdir(), "mu_crash_points")
    var old = record(kinds_of(Kind.linux()), _names("js-agent"))
    MaintenanceStore(dir).save(old)
    var later = old.copy()
    later.step = RunStep.drain()

    var points = List[CrashPoint]()
    points.append(CrashPoint.before_write(1))
    var before = MaintenanceStore(dir).with_crash_gate(CrashGate.at(points))
    var crashed = _save_error(before, later)
    assert_equal(crashed.kind, MaintenanceRecordError.CRASHED)
    assert_true(crashed.point == CrashPoint.before_write(1))
    assert_true(_current(before) == old)

    var after_points = List[CrashPoint]()
    after_points.append(CrashPoint.after_write(1))
    var gate = CrashGate.at(after_points)
    var after = MaintenanceStore(dir).with_crash_gate(gate)
    var stopped = _save_error(after, later)
    assert_equal(stopped.kind, MaintenanceRecordError.CRASHED)
    assert_equal(String(stopped), "stopped at AfterWrite(1)")
    assert_true(_current(after) == later)
    var deferred = later.copy()
    deferred.deferred = Optional[String]("the drain deadline passed")
    after.save(deferred)
    assert_true(_current(after) == deferred)
    var seen = gate.seen()
    assert_equal(len(seen), 4)
    assert_true(seen[0] == CrashPoint.before_write(1))
    assert_true(seen[1] == CrashPoint.after_write(1))
    assert_true(seen[2] == CrashPoint.before_write(2))
    assert_true(seen[3] == CrashPoint.after_write(2))


# New in the Mojo port. Proves a store and its copy are numbered as one: with a gate that stops before the second write, the
# first save of the store passes and the save of its copy is the one stopped. Catches a copy that starts its own count, so that a
# crash test of a daemon that hands the store around stops at no write.
def test_a_copy_of_a_store_counts_the_writes_of_the_store() raises:
    var dir = scratch(test_tmpdir(), "mu_copy_counts")
    var points = List[CrashPoint]()
    points.append(CrashPoint.before_write(2))
    var store = MaintenanceStore(dir).with_crash_gate(CrashGate.at(points))
    var copy = store.copy()
    var rec = record(kinds_of(Kind.linux()), _names("js-agent"))
    store.save(rec)
    var stopped = _save_error(copy, rec)
    assert_equal(stopped.kind, MaintenanceRecordError.CRASHED)
    assert_true(stopped.point == CrashPoint.before_write(2))


# New in the Mojo port. Proves a record file that is not UTF-8 is corrupt with `invalid unicode code point`, as the step record's
# store says. Catches a lossy decode that reads a damaged file.
def test_a_record_file_that_is_not_utf8_is_corrupt() raises:
    var dir = scratch(test_tmpdir(), "mu_not_utf8")
    var store = MaintenanceStore(dir)
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    write_atomic(dir, MAINTENANCE_RECORD_FILE, Span(bytes))
    assert_equal(_corrupt_why(store), "invalid unicode code point")
    assert_equal(
        String(_load_error(store)), "the maintenance record is not readable: invalid unicode code point"
    )


# New in the Mojo port. Proves a corrupt record set aside while an earlier one is in the `.corrupt` file replaces it, and the new
# turn can then be written. Catches a rename that refuses over an earlier file.
def test_a_second_corrupt_record_replaces_the_first_set_aside() raises:
    var dir = scratch(test_tmpdir(), "mu_corrupt_twice")
    var store = MaintenanceStore(dir)
    _write_file(dir, "first")
    _ = store.clear_record()
    assert_equal(read_text(join(dir, MAINTENANCE_CORRUPT_FILE)), "first")
    _write_file(dir, "second")
    _ = store.clear_record()
    assert_equal(read_text(join(dir, MAINTENANCE_CORRUPT_FILE)), "second")
    assert_false(_is_there(join(dir, MAINTENANCE_RECORD_FILE)))
    store.save(record(kinds_of(Kind.linux()), List[String]()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
