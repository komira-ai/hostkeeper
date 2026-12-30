# =============================================================================
# test_heard_halt.mojo -- the halt generation each heartbeat reply names for a service (`Daemon.heard_halt`), as the coordinator
# sends it to every host after any clear: a service that holds no halt keeps no `held-halt` file, whatever it hears, and a file
# left with no halt is removed; a halt held under no generation is held under the one the reply before named (the one heard when no
# reply came before since the start), and lifted, its file removed, only by a greater one.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/heard_halt.rs, whole:
# a_service_that_holds_no_halt_keeps_no_held_halt_file_whatever_it_hears,
# a_held_halt_file_of_no_halt_is_removed_by_the_next_reply, a_halt_is_held_under_the_generation_before_it_and_its_lift_removes_the_file,
# a_halt_before_any_clear_is_lifted_by_the_first_clear, a_halt_heard_first_after_a_start_is_held_under_that_generation,
# a_halt_held_under_zero_is_lifted_by_generation_one, a_generation_heard_while_the_service_is_locked_is_judged_at_the_next_reply,
# a_held_halt_that_cannot_be_written_is_written_from_the_next_reply,
# a_lift_that_died_before_removing_the_file_is_finished_by_the_next_reply and
# a_record_that_cannot_be_read_leaves_the_file_as_it_is.
#
# Not ported: nothing. The Rust file reaches `Daemon::heard_halt` in three of its tests through `DaemonHalts` (the heartbeat loop's
# adapter of the links row, H18): the first, the busy one and the unwritable one. Here they call `Daemon.heard_halt` itself, and what
# the adapter does with its answer (it drops a `Heard`, and turns a `Refused` into an `io::Error` of the refusal's detail) is read
# off the daemon's answer: the unwritable test asserts the refusal's token and the detail's text, and the busy test asserts that
# `Busy` is an answer and no refusal. The assertions on the `DaemonHalts` wrapper itself belong to H18's link_adapters test.
#
# The last test uses the rig of a native host too (the Rust `Rig`): its daemon has no service installed.
#
# How the Rust seams read here:
#
#   * `Heard` has comptime constants (`Heard.HELD`, ...) and `heard_halt` raises `Refused`, so `Ok(Heard::Held)` is a call that
#     returns `Heard.HELD` and `expect_err` is a call that raises.
#   * The crash gate `|point| matches!(point, CrashPoint::AfterWrite(_))` is `CrashGate.across(CrashPoint.after_write(1))` through
#     `StoreSeam.crashing`: the first write the daemon makes to a step record (the lift's write that clears the halt) is durable and
#     the updater is dead from then on.
#   * The guard of the service's lock is ended with `release()`, where Rust drops it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict, VerdictKind

from hostkeeper_daemon.halt import HELD_HALT_FILE, HaltStore
from hostkeeper_daemon.locks import Holder
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Refused, Reply
from hostkeeper_daemon.testing_assert import name, succeeded
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.verbs_clear_halt import Heard
from hostkeeper_steps._sys import lstat, mkdir, read_text, remove_tree, write_private
from hostkeeper_steps.order import REASON_HALT_CLEARED
from hostkeeper_steps.record import RECORD_FILE, CrashPoint, State
from hostkeeper_steps.record_store import CrashGate

# The release `web` runs before the update that halts.
comptime BASE = "1.9.0"


def _before(generation: Int) -> Optional[UInt64]:
    """The generation the reply before named."""
    return Optional[UInt64](UInt64(generation))


def _nothing_before() -> Optional[UInt64]:
    """No reply before since the daemon started."""
    return Optional[UInt64]()


def _installed(farm: StdHost) raises -> TestDaemon:
    """`web` installed at `BASE`, with 2.0.0 and 2.1.0 published to order next."""
    _ = farm.publish("web", BASE)
    _ = farm.publish("web", "2.0.0")
    _ = farm.publish("web", "2.1.0")
    var daemon = farm.daemon()
    assert_equal(daemon.order(farm.install("web", BASE, 1)), succeeded())
    return daemon^


def _halted(farm: StdHost) raises -> TestDaemon:
    """`web` halted by its hook (an update to 2.0.0 whose `prepare` exits 76), held under no generation yet."""
    var daemon = _installed(farm)
    farm.launcher.exits("web", Step.PREPARE, 76)
    var halt = daemon.order(farm.update("web", "2.0.0", 2))
    assert_true(halt.kind == Reply.FINISHED and halt.verdict.kind == VerdictKind.HALT, String(halt))
    return daemon^


def _held_file(farm: StdHost, service: String) -> Optional[String]:
    """The text of `service`'s `held-halt` file; `None` when there is none."""
    try:
        return Optional[String](read_text(farm.state + "/" + service + "/" + HELD_HALT_FILE))
    except:
        return Optional[String]()


def _no_file(farm: StdHost, service: String) -> Bool:
    """Whether `service` has no `held-halt` file."""
    return not Bool(_held_file(farm, service))


def _file_is(farm: StdHost, service: String, text: String) -> Bool:
    """Whether `service`'s `held-halt` file reads exactly `text`."""
    var held = _held_file(farm, service)
    return Bool(held) and held.value() == text


def _record_state(farm: StdHost) raises -> State:
    """The state of `web`'s step record."""
    return farm.record("web").state.copy()


def _refusal_of(
    daemon: TestDaemon, service: String, before: Optional[UInt64], generation: UInt64
) raises -> Refused:
    """The refusal `heard_halt` raises; an answer is an error of the test."""
    var refusal = Optional[Refused]()
    try:
        _ = daemon.heard_halt(name(service), before, generation)
    except refused:
        refusal = Optional[Refused](refused.copy())
    if not refusal:
        raise Error("heard_halt answered where a refusal was expected")
    return refusal.take()


# Proves a reply's halt generation of a service that holds no halt writes no `held-halt` file, for every service the reply names.
# (In Rust also through the heartbeat loop's adapter: that half is H18's.) Catches every host writing the generation of a clear
# meant for another host's halt, so each host is left with a `held-halt` file that outlives any halt (a clear of tierstore's halt
# on one host wrote one on every host).
def test_a_service_that_holds_no_halt_keeps_no_held_halt_file_whatever_it_hears() raises:
    var farm = StdHost.new("heard-no-halt")
    var daemon = _installed(farm)
    var generations = List[Int]()
    generations.append(4)
    generations.append(5)
    generations.append(11)
    for i in range(len(generations)):
        var generation = UInt64(generations[i])
        assert_equal(daemon.heard_halt(name("web"), _nothing_before(), generation), Heard.UNCHANGED)
        assert_equal(daemon.heard_halt(name("api"), _nothing_before(), generation), Heard.UNCHANGED)
    assert_true(_no_file(farm, "web"))
    assert_true(_no_file(farm, "api"))
    assert_false(Bool(lstat(farm.state + "/api")))
    assert_equal(daemon.heard_halt(name("web"), _nothing_before(), 12), Heard.UNCHANGED)
    assert_true(_no_file(farm, "web"))


# Proves a `held-halt` file of a service that holds no halt is removed by the next reply that names the service, whether the
# generation heard is below, equal to or above the file's. Catches a file left from a lift that did not finish, or written for no
# halt by an earlier daemon, kept until a later halt is held under it, so that halt is held under a generation the coordinator never
# issued.
def test_a_held_halt_file_of_no_halt_is_removed_by_the_next_reply() raises:
    var heards = List[Int]()
    heards.append(11)
    heards.append(15)
    heards.append(16)
    for i in range(len(heards)):
        var heard = heards[i]
        var farm = StdHost.new("heard-orphan-" + String(heard))
        var daemon = _installed(farm)
        HaltStore(farm.state).raise_to(name("web"), 15)
        assert_equal(daemon.heard_halt(name("web"), _nothing_before(), UInt64(heard)), Heard.REMOVED, String(heard))
        assert_true(_no_file(farm, "web"), String(heard))
        assert_equal(daemon.heard_halt(name("web"), _nothing_before(), UInt64(heard)), Heard.UNCHANGED, String(heard))


# Proves a halt held under no generation, heard after a reply that named the same generation (4), is held under it (its file
# written), and stands through that generation again and a lower one, refusing orders `halted`; a greater one lifts it: the record
# becomes the `halt_cleared` deferral, the file is removed, and the next order runs; a generation heard after that writes nothing.
# Catches a halt lifted by the generation it came under, and a lift that leaves its `held-halt` file behind.
def test_a_halt_is_held_under_the_generation_before_it_and_its_lift_removes_the_file() raises:
    var farm = StdHost.new("heard-halt")
    var daemon = _halted(farm)
    assert_true(_no_file(farm, "web"))
    assert_equal(daemon.heard_halt(name("web"), _before(4), 4), Heard.HELD)
    assert_true(_file_is(farm, "web", "4\n"))
    assert_equal(daemon.heard_halt(name("web"), _before(4), 4), Heard.UNCHANGED)
    assert_equal(daemon.heard_halt(name("web"), _before(4), 3), Heard.UNCHANGED)
    assert_true(_file_is(farm, "web", "4\n"))
    var refused = daemon.order(farm.update("web", "2.1.0", 3))
    assert_true(refused.refusal() == Optional(Refusal.HALTED), String(refused))

    assert_equal(daemon.heard_halt(name("web"), _before(4), 5), Heard.LIFTED)
    var cleared = State.finished(Verdict.deferred(None), Optional[String](String(REASON_HALT_CLEARED)))
    assert_true(_record_state(farm) == cleared)
    assert_true(_no_file(farm, "web"))
    assert_equal(daemon.order(farm.update("web", "2.1.0", 4)), succeeded())
    assert_equal(daemon.heard_halt(name("web"), _before(5), 6), Heard.UNCHANGED)
    assert_true(_no_file(farm, "web"))


# Proves a halt that came while the service had no generation (0, which a reply leaves out) is lifted by the first reply that names
# generation 1, the first clear of the service: no file is written, and the next order runs. Catches the first clear of a service
# taken as the generation a halt is held under, so the halt stands until a second clear.
def test_a_halt_before_any_clear_is_lifted_by_the_first_clear() raises:
    var farm = StdHost.new("heard-first-clear")
    var daemon = _halted(farm)
    assert_equal(daemon.heard_halt(name("web"), _before(0), 1), Heard.LIFTED)
    assert_true(_no_file(farm, "web"))
    assert_equal(daemon.order(farm.update("web", "2.1.0", 3)), succeeded())
    # The host's scratch directory goes with the last use of `farm`, which would be the order's argument above.
    _ = farm^


# Proves a halt heard with no reply before it since the daemon started is held under the generation heard (5), not lifted by it;
# the next one (6) lifts it. Catches a halt lifted at a daemon's start by a clear issued before it was known, or held for good.
def test_a_halt_heard_first_after_a_start_is_held_under_that_generation() raises:
    var farm = StdHost.new("heard-start")
    var daemon = _halted(farm)
    assert_equal(daemon.heard_halt(name("web"), _nothing_before(), 5), Heard.HELD)
    assert_true(_file_is(farm, "web", "5\n"))
    assert_equal(daemon.heard_halt(name("web"), _before(5), 6), Heard.LIFTED)
    assert_true(_no_file(farm, "web"))


# Proves a halt heard as generation 0 after a reply of 0 is held under 0 (its file reads 0), and generation 1 lifts it. Catches a
# halt held under 0 written as no halt, or lifted by 0.
def test_a_halt_held_under_zero_is_lifted_by_generation_one() raises:
    var farm = StdHost.new("heard-zero")
    var daemon = _halted(farm)
    assert_equal(daemon.heard_halt(name("web"), _before(0), 0), Heard.HELD)
    assert_true(_file_is(farm, "web", "0\n"))
    assert_equal(daemon.heard_halt(name("web"), _before(0), 0), Heard.UNCHANGED)
    assert_equal(daemon.heard_halt(name("web"), _before(0), 1), Heard.LIFTED)
    assert_true(_no_file(farm, "web"))


# Proves that while another holds the service's lock, a reply's generation changes nothing and is no error (`Heard.BUSY`, an answer
# and no refusal); the next reply after the lock is let go holds the halt. Catches a reply that writes under another's lock, or that
# drops the generation for good.
def test_a_generation_heard_while_the_service_is_locked_is_judged_at_the_next_reply() raises:
    var farm = StdHost.new("heard-busy")
    var daemon = _halted(farm)
    var guard = daemon.ctx.locks.take_for(name("web"), Holder.clear_record())
    assert_equal(daemon.heard_halt(name("web"), _nothing_before(), 4), Heard.BUSY)
    assert_equal(daemon.heard_halt(name("web"), _nothing_before(), 4), Heard.BUSY, "busy is no error")
    assert_true(_no_file(farm, "web"))
    guard^.release()
    assert_equal(daemon.heard_halt(name("web"), _nothing_before(), 4), Heard.HELD)
    assert_true(_file_is(farm, "web", "4\n"))


# Proves a `held-halt` file that cannot be written when a halt is first held is the error the loop logs, with the store's text (the
# refusal `store_failed` whose detail starts with it), and nothing is held; the next reply holds it once it can. Catches a halt held
# under a generation that was never written, which a restart would hold under the next one heard instead.
def test_a_held_halt_that_cannot_be_written_is_written_from_the_next_reply() raises:
    var farm = StdHost.new("heard-unwritable")
    var daemon = _halted(farm)
    var blocker = farm.state + "/web/" + HELD_HALT_FILE + ".tmp"
    mkdir(blocker)
    var error = _refusal_of(daemon, "web", _nothing_before(), 1)
    assert_equal(error.refusal, Refusal.STORE_FAILED)
    var text = "the held halt generation of web cannot be read or written: "
    assert_true(error.detail.startswith(text), error.detail)
    assert_true(_no_file(farm, "web"))
    remove_tree(blocker)
    assert_equal(daemon.heard_halt(name("web"), _nothing_before(), 1), Heard.HELD)
    assert_true(_file_is(farm, "web", "1\n"))


# Proves a lift from a reply whose daemon dies once the record's write is durable and before the file is removed leaves the file of
# no halt, which the next daemon's next reply removes. Catches a lift that removes the file first, which would leave a halt held
# under no generation, or a file left for good by a lift that did not finish.
def test_a_lift_that_died_before_removing_the_file_is_finished_by_the_next_reply() raises:
    var farm = StdHost.new("heard-crash")
    var first = _halted(farm)
    assert_equal(first.heard_halt(name("web"), _nothing_before(), 3), Heard.HELD)
    _ = first^
    var dies = farm.daemon().with_stores(StoreSeam.crashing(CrashGate.across(CrashPoint.after_write(1))))
    var died = _refusal_of(dies, "web", _nothing_before(), 4)
    assert_equal(died.refusal, Refusal.STORE_FAILED)
    assert_true(_file_is(farm, "web", "3\n"))
    _ = dies^

    var daemon = farm.daemon()
    assert_equal(daemon.heard_halt(name("web"), _nothing_before(), 4), Heard.REMOVED)
    assert_true(_no_file(farm, "web"))
    assert_equal(daemon.order(farm.update("web", "2.1.0", 3)), succeeded())
    # The host's scratch directory goes with the last use of `farm`, which would be the order's argument above.
    _ = farm^


def _unreadable_record(kind: String, text: String) raises:
    """A step record that cannot be read (`text`) leaves the `held-halt` file beside it as it is, with no error."""
    var farm = StdHost.new("heard-record-" + kind)
    var daemon = farm.daemon()
    HaltStore(farm.state).raise_to(name("web"), 3)
    write_private(farm.state + "/web/" + RECORD_FILE, text.as_bytes())
    assert_equal(daemon.heard_halt(name("web"), _nothing_before(), 9), Heard.UNCHANGED, kind)
    assert_true(_file_is(farm, "web", "3\n"), kind)


# Proves a step record that cannot be read (one of a newer schema, one that does not parse) leaves the `held-halt` file beside it as
# it is, with no error. Catches a record that cannot be judged read as no halt, which would remove the generation a halt it may hold
# is held under.
def test_a_record_that_cannot_be_read_leaves_the_file_as_it_is() raises:
    _unreadable_record("newer", '{"schema": 9}')
    _unreadable_record("corrupt", "{")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
