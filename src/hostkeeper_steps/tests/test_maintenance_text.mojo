# =============================================================================
# test_maintenance_text.mojo -- the words and the equality of the maintenance values: kinds, steps, the rules a record keeps
# and the errors of its store.
# =============================================================================
#
# New in the Mojo port. In Rust the texts are `Display`/`#[error]` derives and the equality a `derive(PartialEq)`; here they are
# written by hand (`write_to`, `__eq__`) and each is held to the Rust text, word for word. This is the record and store half of
# the file: the machine's values (the launches, the endings, the actions, the events, the transition error, the outcomes) are
# held in the machine's half, below it.
#
# Tests (each proves, and catches):
#   test_the_constants_of_the_record_are_those_of_the_format -- the schema, the directory, the file names and the reason of a
#     held repair turn are the Rust constants. Catches a name that changes where a record is kept, which the Rust daemon and an
#     operator's `ls` look for.
#   test_a_kind_is_written_as_its_word_and_ordered_as_a_run_applies_it -- the six kinds write as their words, order macos, xcode,
#     linux, reboot, probe, repair, and compare equal only to themselves. Catches the order of a run changed (a new Xcode needs a
#     newer macOS; a reboot comes after the update) and a Display text that is not the serde word.
#   test_the_steps_chain_to_done_and_write_as_their_words -- stage, drain, apply, check, put_back, done follow one another and
#     `put_back` and `done` are followed by `done`. Catches a step skipped or a turn that never ends.
#   test_each_rule_of_the_record_is_written_in_the_rust_text -- the five `InvalidRecord`s write the Rust `#[error]` texts and are
#     equal only to the same rule with the same text. Catches a refusal text that differs from the Rust daemon's, which operators
#     read in the log of either.
#   test_each_error_of_the_store_is_written_in_the_rust_text -- the seven `MaintenanceRecordError`s write the Rust texts and are
#     equal only to the same kind with the same text. Catches an error that does not say what is wrong or what is left as it is.
#   test_the_loaded_record_compares_by_what_it_holds -- `absent`, `current(record)` and `newer(schema)` are equal to themselves and
#     to no other, and two currents differ by a member. Catches a store whose tests pass over a record that differs.
#   test_a_new_turn_is_at_stage_with_its_kinds_in_the_order_they_are_applied -- `MaintenanceRecord.new()` sorts the kinds it is given
#     (and keeps the list it was given), sets schema 1, the order's try, stage, nothing running, drained or noted, nothing applied
#     and no boot, and the services as they came. Catches a kind order that depends on how the order named them.
#   test_a_new_turn_that_breaks_a_rule_is_refused_by_the_first_rule_it_breaks -- an empty run id before an empty order id before no
#     kind before a kind twice before a service twice. Catches the rules checked in another order, so that a log line names
#     another cause than the Rust daemon's.
#   test_check_holds_the_kinds_in_order_and_the_drained_services_a_prefix -- `check` of an edited record: kinds out of order or
#     repeated name the kinds as they stand; drained is a prefix (empty, whole, part) or is refused (not first, longer, other).
#     Catches a drained service that was never planned, which a resume would put back.
#   test_a_turn_repairs_when_its_kinds_hold_the_repair_kind -- `repairs` is true for a record that holds `repair` and for no other.
#     Catches a repair turn taken for an update, which would stage and apply on a host held for repair.
#   test_a_kind_progress_starts_fresh -- `KindProgress.fresh` is not applied and has no reboot under way, and compares by its three
#     members. Catches a new kind that starts applied, which a retry would skip.
#   test_the_record_writes_a_debug_line_naming_the_run_and_where_it_stands -- the debug text names the run, the step and the kinds.
#     Catches a log line that does not say which turn it is about.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_record import (
    HELD_FOR_REPAIR,
    InvalidRecord,
    Kind,
    KindProgress,
    MAINTENANCE_CORRUPT_FILE,
    MAINTENANCE_DIR,
    MAINTENANCE_RECORD_FILE,
    MAINTENANCE_SCHEMA,
    MaintenanceRecord,
    RunStep,
)
from hostkeeper_steps.maintenance_rig import boot, kinds_of, record, services
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceRecordError
from hostkeeper_steps.record import CrashPoint


def _names(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _refused(run: String, order: String, kinds: List[Kind], names: List[String]) raises -> InvalidRecord:
    """The rule `MaintenanceRecord.new()` refuses the turn for; raises when it is made."""
    var planned = services(names)
    try:
        _ = MaintenanceRecord.new(run, order, UInt64(1), kinds, planned^)
    except e:
        return e^
    raise Error("the record was made")


def _broken(rec: MaintenanceRecord) raises -> InvalidRecord:
    """The rule `check` of `rec` refuses it for; raises when it holds."""
    try:
        rec.check()
    except e:
        return e^
    raise Error("the record keeps the rules")


def _kind_words(rec: MaintenanceRecord) -> String:
    var out = String()
    for i in range(len(rec.kinds)):
        if i > 0:
            out += ","
        out += rec.kinds[i].kind.name()
    return out^


# Proves the schema, the directory, the file names and the reason of a held repair turn are the Rust constants. Catches a name that
# changes where a record is kept, which the Rust daemon and an operator look for.
def test_the_constants_of_the_record_are_those_of_the_format() raises:
    assert_equal(MAINTENANCE_SCHEMA, UInt32(1))
    assert_equal(MAINTENANCE_DIR, "maintenance")
    assert_equal(MAINTENANCE_RECORD_FILE, "maintenance-record.json")
    assert_equal(MAINTENANCE_CORRUPT_FILE, "maintenance-record.json.corrupt")
    assert_equal(HELD_FOR_REPAIR, "held_for_repair")


# Proves the six kinds write as their words, order macos, xcode, linux, reboot, probe, repair, and compare equal only to themselves.
# Catches the order of a run changed and a Display text that is not the serde word.
def test_a_kind_is_written_as_its_word_and_ordered_as_a_run_applies_it() raises:
    var words: List[String] = ["macos", "xcode", "linux", "reboot", "probe", "repair"]
    assert_equal(Kind.macos().ordinal, Kind.MACOS)
    assert_equal(Kind.xcode().ordinal, Kind.XCODE)
    assert_equal(Kind.linux().ordinal, Kind.LINUX)
    assert_equal(Kind.reboot().ordinal, Kind.REBOOT)
    assert_equal(Kind.probe().ordinal, Kind.PROBE)
    assert_equal(Kind.repair().ordinal, Kind.REPAIR)
    for i in range(6):
        assert_equal(String(Kind(i)), words[i])
        assert_equal(Kind(i).name(), words[i])
        for j in range(6):
            assert_equal(Kind(i) == Kind(j), i == j, String(i) + " == " + String(j))
            assert_equal(Kind(i) != Kind(j), i != j, String(i) + " != " + String(j))
            assert_equal(Kind(i) < Kind(j), i < j, String(i) + " < " + String(j))
            assert_equal(Kind(i) <= Kind(j), i <= j, String(i) + " <= " + String(j))


# Proves the steps follow one another stage, drain, apply, check, put_back, done, that `put_back` and `done` are followed by `done`,
# and that each writes as its serde word. Catches a step skipped or a turn that never ends.
def test_the_steps_chain_to_done_and_write_as_their_words() raises:
    var words: List[String] = ["stage", "drain", "apply", "check", "put_back", "done"]
    for i in range(6):
        assert_equal(String(RunStep(i)), words[i])
        assert_equal(RunStep(i).name(), words[i])
    assert_true(RunStep.stage().following() == RunStep.drain())
    assert_true(RunStep.drain().following() == RunStep.apply())
    assert_true(RunStep.apply().following() == RunStep.check())
    assert_true(RunStep.check().following() == RunStep.put_back())
    assert_true(RunStep.put_back().following() == RunStep.done())
    assert_true(RunStep.done().following() == RunStep.done())
    assert_true(RunStep.stage() != RunStep.done())
    assert_equal(RunStep.stage().ordinal, RunStep.STAGE)
    assert_equal(RunStep.put_back().ordinal, RunStep.PUT_BACK)
    assert_equal(RunStep.done().ordinal, RunStep.DONE)


# Proves the five `InvalidRecord`s write the Rust `#[error]` texts and are equal only to the same rule with the same text. Catches a
# refusal text that differs from the Rust daemon's, which operators read in the log of either.
def test_each_rule_of_the_record_is_written_in_the_rust_text() raises:
    assert_equal(String(InvalidRecord.empty_id("run_id")), "the maintenance record's run_id is empty")
    assert_equal(String(InvalidRecord.empty_id("order_id")), "the maintenance record's order_id is empty")
    assert_equal(String(InvalidRecord.no_kinds()), "the maintenance record names no kind")
    assert_equal(
        String(InvalidRecord.kinds("xcode, macos")),
        "the maintenance record's kinds are not each named once, macos first: xcode, macos",
    )
    assert_equal(
        String(InvalidRecord.repeated_service("js-agent")), "the maintenance record names the service js-agent twice"
    )
    assert_equal(
        String(InvalidRecord.drained_not_planned()),
        "the maintenance record's drained services are not the first of its services",
    )
    assert_true(InvalidRecord.empty_id("run_id") == InvalidRecord.empty_id("run_id"))
    assert_true(InvalidRecord.empty_id("run_id") != InvalidRecord.empty_id("order_id"))
    assert_true(InvalidRecord.kinds("a, b") != InvalidRecord.kinds("a, c"))
    assert_true(InvalidRecord.no_kinds() == InvalidRecord.no_kinds())
    assert_true(InvalidRecord.no_kinds() != InvalidRecord.drained_not_planned())
    assert_true(InvalidRecord.repeated_service("a") == InvalidRecord.repeated_service("a"))
    assert_true(InvalidRecord.repeated_service("a") != InvalidRecord.repeated_service("b"))
    assert_true(InvalidRecord.drained_not_planned() == InvalidRecord.drained_not_planned())
    assert_true(InvalidRecord.repeated_service("a") != InvalidRecord.kinds("a"))


# Proves the seven `MaintenanceRecordError`s write the Rust texts and are equal only to the same kind with the same text. Catches an
# error that does not say what is wrong or what is left as it is.
def test_each_error_of_the_store_is_written_in_the_rust_text() raises:
    var io = IoError.os(2)
    assert_equal(String(MaintenanceRecordError.from_io(io)), "cannot use the maintenance directory: " + String(io))
    assert_equal(String(MaintenanceRecordError.corrupt("bad")), "the maintenance record is not readable: bad")
    assert_equal(
        String(MaintenanceRecordError.newer(UInt64(7))),
        "the maintenance record has schema 7, of a newer hostkeeper; it is left as it is",
    )
    assert_equal(
        String(MaintenanceRecordError.invalid_record(InvalidRecord.no_kinds())),
        "the maintenance record is not written: the maintenance record names no kind",
    )
    assert_equal(
        String(MaintenanceRecordError.reads()), "the maintenance record reads; only one that does not is set aside"
    )
    assert_equal(String(MaintenanceRecordError.absent()), "there is no maintenance record")
    assert_equal(String(MaintenanceRecordError.crashed(CrashPoint.before_write(3))), "stopped at BeforeWrite(3)")
    assert_equal(String(MaintenanceRecordError.crashed(CrashPoint.after_write(1))), "stopped at AfterWrite(1)")

    assert_equal(MaintenanceRecordError.from_io(io).kind, MaintenanceRecordError.IO)
    assert_equal(MaintenanceRecordError.corrupt("bad").kind, MaintenanceRecordError.CORRUPT)
    assert_equal(MaintenanceRecordError.newer(UInt64(7)).kind, MaintenanceRecordError.NEWER)
    assert_equal(MaintenanceRecordError.invalid_record(InvalidRecord.no_kinds()).kind, MaintenanceRecordError.INVALID)
    assert_equal(MaintenanceRecordError.reads().kind, MaintenanceRecordError.READS)
    assert_equal(MaintenanceRecordError.absent().kind, MaintenanceRecordError.ABSENT)
    assert_equal(MaintenanceRecordError.crashed(CrashPoint.after_write(1)).kind, MaintenanceRecordError.CRASHED)
    assert_equal(MaintenanceRecordError.newer(UInt64(7)).schema, UInt64(7))

    assert_true(MaintenanceRecordError.corrupt("bad") == MaintenanceRecordError.corrupt("bad"))
    assert_true(MaintenanceRecordError.corrupt("bad") != MaintenanceRecordError.corrupt("worse"))
    assert_true(MaintenanceRecordError.newer(UInt64(7)) == MaintenanceRecordError.newer(UInt64(7)))
    assert_true(MaintenanceRecordError.newer(UInt64(7)) != MaintenanceRecordError.newer(UInt64(8)))
    assert_true(MaintenanceRecordError.reads() == MaintenanceRecordError.reads())
    assert_true(MaintenanceRecordError.reads() != MaintenanceRecordError.absent())
    assert_true(MaintenanceRecordError.from_io(io) == MaintenanceRecordError.from_io(IoError.os(2)))
    assert_true(MaintenanceRecordError.from_io(io) != MaintenanceRecordError.from_io(IoError.os(13)))
    assert_true(
        MaintenanceRecordError.crashed(CrashPoint.before_write(1)) != MaintenanceRecordError.crashed(CrashPoint.after_write(1))
    )
    assert_true(
        MaintenanceRecordError.invalid_record(InvalidRecord.no_kinds())
        != MaintenanceRecordError.invalid_record(InvalidRecord.drained_not_planned())
    )


# Proves `absent`, `current(record)` and `newer(schema)` are equal to themselves and to no other, and two currents differ by a
# member. Catches a store whose tests pass over a record that differs.
def test_the_loaded_record_compares_by_what_it_holds() raises:
    var rec = record(kinds_of(Kind.linux()), _names("a"))
    var other = rec.copy()
    other.running = True
    assert_true(MaintenanceLoaded.absent() == MaintenanceLoaded.absent())
    assert_true(MaintenanceLoaded.current(rec.copy()) == MaintenanceLoaded.current(rec.copy()))
    assert_true(MaintenanceLoaded.current(rec.copy()) != MaintenanceLoaded.current(other^))
    assert_true(MaintenanceLoaded.newer(UInt64(2)) == MaintenanceLoaded.newer(UInt64(2)))
    assert_true(MaintenanceLoaded.newer(UInt64(2)) != MaintenanceLoaded.newer(UInt64(3)))
    assert_true(MaintenanceLoaded.absent() != MaintenanceLoaded.newer(UInt64(2)))
    assert_true(MaintenanceLoaded.absent() != MaintenanceLoaded.current(rec.copy()))
    assert_true(MaintenanceLoaded.current(rec.copy()) != MaintenanceLoaded.newer(UInt64(1)))
    assert_equal(MaintenanceLoaded.absent().kind, MaintenanceLoaded.ABSENT)
    assert_equal(MaintenanceLoaded.current(rec.copy()).kind, MaintenanceLoaded.CURRENT)
    assert_equal(MaintenanceLoaded.newer(UInt64(2)).kind, MaintenanceLoaded.NEWER)
    assert_equal(MaintenanceLoaded.newer(UInt64(2)).schema, UInt64(2))


# Proves `MaintenanceRecord.new()` sorts the kinds it is given into the order they are applied (and leaves the list it was given as
# it was), and sets schema 1, the order's try, stage, nothing running, drained or noted, nothing applied, no boot, and the services
# as they came. Catches a kind order that depends on how the order named them.
def test_a_new_turn_is_at_stage_with_its_kinds_in_the_order_they_are_applied() raises:
    var given = kinds_of(Kind.repair(), Kind.reboot(), Kind.macos(), Kind.linux(), Kind.xcode())
    var rec = MaintenanceRecord.new("run-3", "order-4", UInt64(9), given, services(_names("b", "a")))
    assert_equal(_kind_words(rec), "macos,xcode,linux,reboot,repair")
    assert_equal(given[0].name(), "repair")
    assert_equal(given[1].name(), "reboot")
    assert_equal(rec.schema, MAINTENANCE_SCHEMA)
    assert_equal(rec.run_id, "run-3")
    assert_equal(rec.order_id, "order-4")
    assert_equal(rec.order_try, UInt64(9))
    assert_true(rec.step == RunStep.stage())
    assert_false(rec.running)
    assert_equal(len(rec.drained), 0)
    assert_false(Bool(rec.deferred))
    assert_false(Bool(rec.halted))
    assert_false(Bool(rec.put_back))
    for i in range(len(rec.kinds)):
        assert_false(rec.kinds[i].applied)
        assert_false(Bool(rec.kinds[i].reboot_under_way))
    assert_equal(len(rec.services), 2)
    assert_equal(rec.services[0].as_str(), "b")
    assert_equal(rec.services[1].as_str(), "a")
    var ordered = MaintenanceRecord.new("run-3", "order-4", UInt64(0), kinds_of(Kind.probe()), List[ServiceName]())
    assert_equal(_kind_words(ordered), "probe")
    assert_equal(ordered.order_try, UInt64(0))


# Proves a new turn that breaks several rules is refused by the first: an empty run id before an empty order id before no kind
# before a kind twice before a service twice. Catches the rules checked in another order, so that a log line names another cause
# than the Rust daemon's.
def test_a_new_turn_that_breaks_a_rule_is_refused_by_the_first_rule_it_breaks() raises:
    var twice = kinds_of(Kind.linux(), Kind.linux())
    assert_true(_refused("", "", List[Kind](), _names("a", "a")) == InvalidRecord.empty_id("run_id"))
    assert_true(_refused("run-1", "", List[Kind](), _names("a", "a")) == InvalidRecord.empty_id("order_id"))
    assert_true(_refused("run-1", "order-1", List[Kind](), _names("a", "a")) == InvalidRecord.no_kinds())
    assert_true(_refused("run-1", "order-1", twice, _names("a", "a")) == InvalidRecord.kinds("linux, linux"))
    assert_true(_refused("run-1", "order-1", kinds_of(Kind.linux()), _names("a", "b", "a")) == InvalidRecord.repeated_service("a"))
    assert_true(
        _refused("run-1", "order-1", kinds_of(Kind.xcode(), Kind.macos(), Kind.xcode()), _names("a"))
        == InvalidRecord.kinds("macos, xcode, xcode")
    )


# Proves `check` of an edited record: kinds out of order or repeated are refused naming the kinds as they stand, and the drained
# services are a prefix of the services (empty, part or the whole) or the record is refused (not the first, more than the
# services, one that is not planned). Catches a drained service that was never planned, which a resume would put back.
def test_check_holds_the_kinds_in_order_and_the_drained_services_a_prefix() raises:
    var rec = record(kinds_of(Kind.macos(), Kind.linux()), _names("a", "b", "c"))
    rec.check()
    rec.drained = services(_names("a"))
    rec.check()
    rec.drained = services(_names("a", "b", "c"))
    rec.check()
    rec.drained = services(_names("b"))
    assert_true(_broken(rec) == InvalidRecord.drained_not_planned())
    rec.drained = services(_names("a", "c"))
    assert_true(_broken(rec) == InvalidRecord.drained_not_planned())
    rec.drained = services(_names("a", "b", "c", "d"))
    assert_true(_broken(rec) == InvalidRecord.drained_not_planned())
    rec.drained = services(_names("z"))
    assert_true(_broken(rec) == InvalidRecord.drained_not_planned())
    rec.drained = List[ServiceName]()
    rec.check()

    var swapped = rec.kinds[0].copy()
    rec.kinds[0] = rec.kinds[1].copy()
    rec.kinds[1] = swapped^
    assert_true(_broken(rec) == InvalidRecord.kinds("linux, macos"))
    rec.kinds[1] = rec.kinds[0].copy()
    assert_true(_broken(rec) == InvalidRecord.kinds("linux, linux"))
    rec.kinds = List[KindProgress]()
    assert_true(_broken(rec) == InvalidRecord.no_kinds())
    rec.kinds.append(KindProgress.fresh(Kind.linux()))
    rec.run_id = String()
    assert_true(_broken(rec) == InvalidRecord.empty_id("run_id"))
    rec.run_id = "run-1"
    rec.order_id = String()
    assert_true(_broken(rec) == InvalidRecord.empty_id("order_id"))
    rec.order_id = "order-1"
    rec.services = services(_names("a", "b", "a"))
    assert_true(_broken(rec) == InvalidRecord.repeated_service("a"))


# Proves `repairs` is true for a record whose kinds hold `repair` (alone or with others) and for no other. Catches a repair turn
# taken for an update, which would stage and apply on a host that is to be held for repair.
def test_a_turn_repairs_when_its_kinds_hold_the_repair_kind() raises:
    assert_true(record(kinds_of(Kind.repair()), _names("a")).repairs())
    assert_true(record(kinds_of(Kind.linux(), Kind.repair()), _names("a")).repairs())
    assert_false(record(kinds_of(Kind.linux()), _names("a")).repairs())
    assert_false(record(kinds_of(Kind.probe()), _names("a")).repairs())
    assert_false(record(kinds_of(Kind.macos(), Kind.xcode(), Kind.linux(), Kind.reboot()), _names("a")).repairs())


# Proves `KindProgress.fresh` is not applied and has no reboot under way, and that two progresses are equal by their kind, applied
# and reboot under way. Catches a new kind that starts applied, which a retry would skip.
def test_a_kind_progress_starts_fresh() raises:
    var fresh = KindProgress.fresh(Kind.reboot())
    assert_true(fresh.kind == Kind.reboot())
    assert_false(fresh.applied)
    assert_false(Bool(fresh.reboot_under_way))
    assert_true(fresh == KindProgress.fresh(Kind.reboot()))
    assert_true(fresh != KindProgress.fresh(Kind.linux()))
    assert_true(fresh != KindProgress(Kind.reboot(), True, None))
    assert_true(fresh != KindProgress(Kind.reboot(), False, Optional[BootId](boot(1))))
    assert_true(
        KindProgress(Kind.reboot(), False, Optional[BootId](boot(1))) == KindProgress(Kind.reboot(), False, Optional[BootId](boot(1)))
    )
    assert_true(
        KindProgress(Kind.reboot(), False, Optional[BootId](boot(1))) != KindProgress(Kind.reboot(), False, Optional[BootId](boot(2)))
    )


# Proves the debug text of a record names the run, the step and the kinds. Catches a log line that does not say which turn it is
# about.
def test_the_record_writes_a_debug_line_naming_the_run_and_where_it_stands() raises:
    var rec = record(kinds_of(Kind.linux(), Kind.reboot()), _names("a"))
    var text = String(rec)
    assert_true("run-1" in text, text)
    assert_true("stage" in text, text)
    assert_true("linux" in text, text)
    assert_true("reboot" in text, text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
