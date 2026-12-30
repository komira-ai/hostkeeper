# =============================================================================
# test_clear_halt.mojo -- `clear_halt`: a halt lifted only by a strictly greater halt generation, the halt record cleared before the
# held-halt file is removed, the generation a halt is held under kept across a restart, nothing written for a service that holds
# no halt, a running step `busy`, and the heartbeat's halt generations lifting a halt the same way.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/clear_halt.rs, every test of it:
# clear_halt_lifts_only_a_strictly_greater_generation, the_generation_a_halt_is_held_under_survives_a_restart,
# a_crash_between_clearing_the_record_and_writing_the_generation_is_lifted_by_the_resend,
# clear_halt_on_a_service_with_a_running_step_is_busy, clear_halt_with_a_garbage_held_halt_file_names_the_error_and_lifts_nothing,
# clear_halt_without_a_halt_record_writes_no_generation, clear_halt_of_a_record_that_cannot_be_cleared_names_why_and_writes_nothing,
# a_clear_halt_order_lifts_the_halt_and_a_stale_one_is_refused, a_halt_generation_from_the_heartbeat_lifts_the_halt_record and
# the_locks_of_clear_halt_and_clear_record_name_themselves.
#
# Not ported as written: `a_halt_generation_from_the_heartbeat_lifts_the_halt_record` drives the Rust `DaemonHalts` adapter of the
# heartbeat loop (`link_adapters`, the Links row of step H18). Here it is the same three generations given to `Daemon.heard_halt`,
# which is all `DaemonHalts.heard` does (it maps the answer to `()` and a refusal to an I/O error); the assertion of the wrapper
# itself waits for H18, and is added to this file then.
#
# What the Rust gets from `Deref` and from closures is, here: the host's fields (`host.state`, `host.launcher`) and `host.record`;
# the closure of `with_stores` that makes a gate is `crash_after_writing` (dies after a write of the record whose text holds the
# cleared record's reason); the `Result` of `clear_halt` is a `_Answer`. The thread of the Rust busy test is `spawn_order`.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict

from hostkeeper_steps._sys import join, mkdir_p, read_file
from hostkeeper_steps.order import REASON_HALT_CLEARED
from hostkeeper_steps.record import RECORD_FILE, State

from hostkeeper_daemon.halt import HELD_HALT_FILE, HaltStore
from hostkeeper_daemon.locks import Holder
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Refused, Reply
from hostkeeper_daemon.testing_assert import name, succeeded
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_orders import clear_halt_order_of
from hostkeeper_daemon.testing_seams import crash_after_writing
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_daemon.verbs_clear_halt import Heard, Lifted

comptime BASE = "1.9.0"
"""The release `web` runs before the update that halts."""


def _cleared() -> State:
    """The state of a halt record cleared by `clear_halt`."""
    return State.finished(Verdict.deferred(None), Optional[String](String(REASON_HALT_CLEARED)))


def _cleared_reply() -> Reply:
    """The answer of an order that lifted the halt: the record's `halt_cleared`."""
    return Reply.finished(Verdict.deferred(None), Optional[String](String(REASON_HALT_CLEARED)), False)


def _as_bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _bytes(host: StdHost, file: String) -> Optional[List[UInt8]]:
    """The bytes of a file of `web`'s state directory, none when it is absent."""
    try:
        return Optional[List[UInt8]](read_file(join(join(host.state, "web"), file)))
    except:
        return None


def _same(a: Optional[List[UInt8]], b: Optional[List[UInt8]]) -> Bool:
    """Whether the two are both absent or both the same bytes."""
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def _held(host: StdHost, text: String) -> Bool:
    """Whether the held-halt file of `web` holds exactly `text`."""
    return _same(_bytes(host, HELD_HALT_FILE), Optional[List[UInt8]](_as_bytes(text)))


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


struct _Answer(Movable):
    """What `clear_halt` answered: the lift or the refusal (the Rust `Result<Lifted, Refused>`)."""

    var lifted: Optional[Lifted]
    var refused: Optional[Refused]

    def __init__(out self, var lifted: Optional[Lifted], var refused: Optional[Refused]):
        self.lifted = lifted^
        self.refused = refused^


def _ask(daemon: TestDaemon, service: String, generation: UInt64) raises -> _Answer:
    """`daemon.clear_halt(service, generation)` as a value."""
    var who = name(service)
    try:
        var lifted = daemon.clear_halt(who, generation)
        return _Answer(Optional[Lifted](lifted^), Optional[Refused]())
    except e:
        return _Answer(Optional[Lifted](), Optional[Refused](e.copy()))


def _installed(host: StdHost) raises -> TestDaemon:
    """`web` installed at `BASE`, with 2.0.0 and 2.1.0 published to order next."""
    var versions = List[String]()
    versions.append(String(BASE))
    versions.append("2.0.0")
    versions.append("2.1.0")
    for i in range(len(versions)):
        _ = host.publish("web", versions[i])
    var daemon = host.daemon()
    assert_equal(daemon.order(host.install("web", BASE, 1)), succeeded())
    return daemon^


def _halted(host: StdHost, persisted: UInt64) raises -> TestDaemon:
    """`web` halted by its hook (an update to 2.0.0 whose `prepare` exits 76), held under halt generation `persisted` (no file for
    0), with a package 2.1.0 to order next."""
    var daemon = _installed(host)
    host.launcher.exits("web", Step.PREPARE, 76)
    var halt = daemon.order(host.update("web", "2.0.0", 2))
    assert_true(halt.kind == Reply.FINISHED and halt.verdict == Verdict.halt(), String(halt))
    if persisted > 0:
        HaltStore(host.state).raise_to(name("web"), persisted)
    return daemon^


struct _Row(Copyable, Movable):
    var persisted: UInt64
    var asked: UInt64
    var lifts: Bool

    def __init__(out self, persisted: UInt64, asked: UInt64, lifts: Bool):
        self.persisted = persisted
        self.asked = asked
        self.lifts = lifts


# Proves a halt is lifted only by a generation strictly greater than the one it is held under: each row has its own host; a lifting
# row removes the held-halt file, turns the halt record into the `halt_cleared` deferral and lets the next order run; a refused row
# is `stale_halt_generation` and leaves the held-halt file and the record byte for byte as they were, and the next order is still
# `halted`. Catches a comparison of `>=`, a generation written on a refusal, a record not cleared, or a held-halt file that
# outlives the halt.
def test_clear_halt_lifts_only_a_strictly_greater_generation() raises:
    var rows = List[_Row]()
    rows.append(_Row(0, 1, True))
    rows.append(_Row(3, 4, True))
    rows.append(_Row(3, 3, False))
    rows.append(_Row(3, 2, False))
    rows.append(_Row(0, 0, False))
    for i in range(len(rows)):
        var persisted = rows[i].persisted
        var asked = rows[i].asked
        var host = StdHost.new("clear_row_" + String(persisted) + "_" + String(asked))
        var daemon = _halted(host, persisted)
        var halt_before = _bytes(host, HELD_HALT_FILE)
        var record_before = _bytes(host, RECORD_FILE)
        var answer = _ask(daemon, "web", asked)
        var row = "held " + String(persisted) + ", asked " + String(asked)
        if rows[i].lifts:
            assert_true(Bool(answer.lifted), row)
            assert_true(answer.lifted.value() == Lifted(asked, True), row)
            assert_false(Bool(_bytes(host, HELD_HALT_FILE)), row)
            assert_true(host.record("web").state == _cleared(), row)
            assert_equal(daemon.order(host.update("web", "2.1.0", 3)), succeeded(), row)
        else:
            var detail = "web is held under halt generation " + String(persisted) + "; " + String(asked) + " does not lift it"
            assert_true(Bool(answer.refused), row)
            assert_true(answer.refused.value() == Refused(Refusal.STALE_HALT_GENERATION, detail), row)
            assert_true(_same(_bytes(host, HELD_HALT_FILE), halt_before), row)
            assert_true(_same(_bytes(host, RECORD_FILE), record_before), row)
            var held = daemon.order(host.update("web", "2.1.0", 3))
            assert_true(held.refusal() == Optional[Refusal](Refusal.HALTED), row)
        _ = host^


# Proves the generation a halt is held under survives a restart: a halt held under 3, the daemon is dropped, and a new one on the same
# directories still refuses 3 and lifts 4, which removes the file. Catches a generation kept only in memory.
def test_the_generation_a_halt_is_held_under_survives_a_restart() raises:
    var host = StdHost.new("clear_restart")
    _ = _halted(host, 3)
    var daemon = host.daemon()
    var answer = _ask(daemon, "web", 3)
    assert_true(Bool(answer.refused), "3 is held")
    assert_true(answer.refused.value().refusal == Refusal.STALE_HALT_GENERATION)
    assert_true(_held(host, "3\n"))
    var lifted = _ask(daemon, "web", 4)
    assert_true(Bool(lifted.lifted), "4 lifts")
    assert_equal(lifted.lifted.value().generation, 4)
    assert_false(Bool(_bytes(host, HELD_HALT_FILE)))
    _ = host^


# Proves the two writes of a lift are in this order: a daemon that dies once the record's write is durable (the cleared record's
# reason is in the file) and before the held-halt file is removed keeps the file and no halt, so the same `clear_halt` sent to the
# next daemon removes it (`cleared` is then false: the record was already cleared). Catches the two writes in the other order:
# with the file removed first, the halt would stand held under no generation.
def test_a_crash_between_clearing_the_record_and_writing_the_generation_is_lifted_by_the_resend() raises:
    var host = StdHost.new("clear_crash")
    _ = _halted(host, 3)
    var dies = host.daemon().with_stores(crash_after_writing(join(join(host.state, "web"), RECORD_FILE), String(REASON_HALT_CLEARED)))
    var died = _ask(dies, "web", 4)
    assert_true(Bool(died.refused), "the daemon died")
    assert_true(died.refused.value().refusal == Refusal.STORE_FAILED)
    assert_true(_held(host, "3\n"))
    _ = dies^

    var daemon = host.daemon()
    assert_true(host.record("web").state == _cleared())
    var resent = _ask(daemon, "web", 4)
    assert_true(Bool(resent.lifted), "the resend lifts")
    assert_true(resent.lifted.value() == Lifted(4, False))
    assert_false(Bool(_bytes(host, HELD_HALT_FILE)))
    assert_true(host.record("web").state == _cleared())
    assert_equal(daemon.order(host.update("web", "2.1.0", 3)), succeeded())
    _ = host^


# Proves `clear_halt` takes the service's lock: while an order of the service runs a step, it is `busy` naming that order, and
# nothing is written (no held-halt file, the record as it was). Catches a `clear_halt` that ignores the lock.
def test_clear_halt_on_a_service_with_a_running_step_is_busy() raises:
    var host = StdHost.new("clear_busy")
    _ = host.publish("web", BASE)
    _ = host.publish("web", "2.0.0")
    var daemon = host.daemon()
    assert_equal(daemon.order(host.install("web", BASE, 1)), succeeded())
    var gate = host.launcher.hold("web", Step.PREPARE)
    var order = spawn_order(daemon, host.update("web", "2.0.0", 2))
    gate.entered(order)
    var record_before = _bytes(host, RECORD_FILE)
    var answer = _ask(daemon, "web", 1)
    assert_true(Bool(answer.refused), "busy")
    assert_true(answer.refused.value() == Refused(Refusal.BUSY, "web is locked by an order to update it to 2.0.0"))
    assert_false(Bool(_bytes(host, HELD_HALT_FILE)))
    assert_true(_same(_bytes(host, RECORD_FILE), record_before))
    gate.release()
    assert_equal(order.result(), succeeded())
    _ = host^


# Proves a held-halt file that is not a number is not read as 0: the refusal is `halt_unreadable`, naming the file's text, and neither
# the file nor the halt record changes. Catches garbage that lifts the halt.
def test_clear_halt_with_a_garbage_held_halt_file_names_the_error_and_lifts_nothing() raises:
    var host = StdHost.new("clear_garbage")
    var daemon = _halted(host, 0)
    _put(join(join(host.state, "web"), HELD_HALT_FILE), "seven\n")
    var record_before = _bytes(host, RECORD_FILE)
    var answer = _ask(daemon, "web", 9)
    assert_true(Bool(answer.refused), "garbage")
    var detail = 'the held halt generation of web is not a number: "seven\\n"'
    assert_true(answer.refused.value() == Refused(Refusal.HALT_UNREADABLE, detail))
    assert_true(_held(host, "seven\n"))
    assert_true(_same(_bytes(host, RECORD_FILE), record_before))
    _ = host^


# Proves a generation is not written for a service that holds no halt: with no record and no held-halt file, generation 2 is
# accepted with nothing cleared, and no file is written. Catches a generation written for a service that holds no halt.
def test_clear_halt_without_a_halt_record_writes_no_generation() raises:
    var host = StdHost.new("clear_no_halt")
    host.add("web", "2.0.0")
    var daemon = host.daemon()
    var answer = _ask(daemon, "web", 2)
    assert_true(Bool(answer.lifted), "lifted")
    assert_true(answer.lifted.value() == Lifted(2, False))
    assert_false(Bool(_bytes(host, HELD_HALT_FILE)))
    assert_false(Bool(_bytes(host, RECORD_FILE)))
    _ = host^


# Proves a record that cannot be cleared does not lift the halt anyway: a record of a newer schema is `record_newer`, one that does
# not read is `record_unreadable`, and one that cannot be read at all (a directory in its place) is `store_failed`; none writes the
# generation. Catches a lift past a record that was not cleared.
def test_clear_halt_of_a_record_that_cannot_be_cleared_names_why_and_writes_nothing() raises:
    var kinds = List[String]()
    kinds.append("newer")
    kinds.append("corrupt")
    kinds.append("directory")
    var refusals = List[Refusal]()
    refusals.append(Refusal.RECORD_NEWER)
    refusals.append(Refusal.RECORD_UNREADABLE)
    refusals.append(Refusal.STORE_FAILED)
    for i in range(len(kinds)):
        var kind = kinds[i]
        var host = StdHost.new("clear_record_" + kind)
        var daemon = host.daemon()
        var dir = join(host.state, "web")
        mkdir_p(dir)
        var record = join(dir, String(RECORD_FILE))
        if kind == "newer":
            _put(record, '{"schema": 9}')
        elif kind == "corrupt":
            _put(record, "{")
        else:
            mkdir_p(record)
        var answer = _ask(daemon, "web", 1)
        assert_true(Bool(answer.refused), kind)
        assert_true(answer.refused.value().refusal == refusals[i], kind + ": " + String(answer.refused.value()))
        assert_false(Bool(_bytes(host, HELD_HALT_FILE)), kind)
        _ = host^


# Proves the coordinator's order reaches `clear_halt`: the order lifts the halt and is answered with the record's `halt_cleared`; on a
# halt held under 1, the same generation is `stale_halt_generation`. Catches the coordinator's order not reaching `clear_halt`.
def test_a_clear_halt_order_lifts_the_halt_and_a_stale_one_is_refused() raises:
    var farm = StdHost.new("clear_order")
    var daemon = _halted(farm, 0)
    # Its own host, kept for the whole test: a host dropped removes its directories, and with them the held-halt file the stale
    # order is judged against.
    var held_farm = StdHost.new("clear_order_held")
    var held = _halted(held_farm, 1)
    assert_equal(daemon.order(clear_halt_order_of("web", 1, 1)), _cleared_reply())
    var stale = held.order(clear_halt_order_of("web", 1, 2))
    assert_true(stale.refusal() == Optional[Refusal](Refusal.STALE_HALT_GENERATION), String(stale))
    _ = farm^
    _ = held_farm^


# Proves a halt generation from the heartbeat lifts the halt record as `clear_halt` does: the halt is held under the first generation
# heard when it is held under none (`Held`, the file `2\n`), a lower generation changes nothing and is no error, and a greater one
# lifts it (`Lifted`: the record cleared, the file removed), so the next order runs. Catches a halt generation from the heartbeat
# that leaves the halt record holding every order.
def test_a_halt_generation_from_the_heartbeat_lifts_the_halt_record() raises:
    var host = StdHost.new("clear_heartbeat")
    var daemon = _halted(host, 0)
    var held = daemon.heard_halt(name("web"), Optional[UInt64](), 2)
    assert_true(held == Heard.HELD, String(held))
    assert_true(_held(host, "2\n"))
    var lower = daemon.heard_halt(name("web"), Optional[UInt64](), 1)
    assert_true(lower == Heard.UNCHANGED, String(lower))
    var lifted = daemon.heard_halt(name("web"), Optional[UInt64](), 3)
    assert_true(lifted == Heard.LIFTED, String(lifted))
    assert_true(host.record("web").state == _cleared())
    assert_false(Bool(_bytes(host, HELD_HALT_FILE)))
    assert_equal(daemon.order(host.update("web", "2.1.0", 3)), succeeded())
    _ = host^


# Proves a `busy` says what holds the service: the lock of a `clear_halt` and of a `clear_record` name themselves in a refusal's
# text. Catches a `busy` that does not say what holds the service.
def test_the_locks_of_clear_halt_and_clear_record_name_themselves() raises:
    assert_equal(String(Holder.clear_halt()), "a `clear_halt`")
    assert_equal(String(Holder.clear_record()), "a `clear_record`")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
