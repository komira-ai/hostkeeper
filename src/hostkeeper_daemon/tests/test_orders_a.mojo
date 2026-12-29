# =============================================================================
# test_orders_a.mojo -- orders end to end through `Daemon.order`, first half: decoding, the daemon's own checks, the locks, the try
# rules and the halt, on fakes of the daemon's ports.
# =============================================================================
#
# The port of the first twelve tests of crates/hostkeeper-daemon/tests/orders.rs (the other eleven are test_orders_b.mojo; the Rust
# file is 816 lines, so the port is split in two files):
# an_unspecified_or_malformed_order_is_refused_naming_the_field, min_hostkeeper_above_the_running_daemon_is_refused,
# an_update_below_the_running_version_is_refused_but_force_rollback_is_accepted, a_second_order_while_one_runs_is_busy,
# a_second_order_for_the_same_package_is_a_resend_not_a_second_run, resend_after_daemon_death_returns_the_recorded_verdict,
# same_try_with_a_different_version_is_try_conflict, same_try_with_a_different_digest_is_try_conflict, a_lower_try_is_stale_try,
# a_higher_try_runs_once_the_last_order_ended, a_higher_try_during_an_unfinished_different_package_is_busy and
# a_halt_record_holds_every_later_order_for_the_service_and_no_other.
#
# Not ported: nothing.
#
# How the Rust seams read here:
#
#   * `Arc<Daemon>` and `Arc::clone` are the daemon handle itself: copies of a `Daemon` share their state, so a thread of the test
#     (`spawn_order`) is given the handle and the test goes on with it. `thread::spawn(..)` and `join` are `spawn_order` and
#     `Spawned.result`; `gate.entered(&first)` is `gate.entered(first)`, which raises `Missed` naming the order's outcome when the
#     order ended before the step was entered.
#   * The table of the first test is a `List[OrderRow]` (the Rust tuple of an order, the field it names and the rule it breaks), and
#     `with_verb(order::Verb::X(..))` is one of the verb-only order builders of `testing_orders`.
#   * `drop(first)` (the daemon that ran the order goes away before the second one starts) is `_ = first^`.
#   * `Reply::Finished { .. resent: true }` is `Reply.finished(verdict, None, True)` (`_resent` here).
#   * A test that waits is never given a time: the waits name the party that would end them (the spawned order).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_daemon.order_types import ACTION_RULE, DIGEST_RULE, NO_TRY, NO_VERB, SERVICE_RULE, VERSION_RULE
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_host import StdHost, pv
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import (
    BASE,
    abort_verb_order,
    bare_order,
    clear_halt_order,
    clear_record_order,
    d,
    digest,
    force_order_with,
    force_rollback_order,
    install_order_with,
    maintain_default_order,
    uninstall_order,
    update_order,
    with_entry,
)
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_proto.agent import Order
from hostkeeper_steps._sys import lstat
from hostkeeper_steps.record import RECORD_FILE


struct OrderRow(Copyable, Movable):
    """A row of the malformed-order table: an order, the field of it that is refused and the rule that field breaks."""

    var order: Order
    var field: String
    var rule: String

    def __init__(out self, var order: Order, field: String, rule: String):
        self.order = order^
        self.field = field
        self.rule = rule


def _resent(var verdict: Verdict) -> Reply:
    """The answer to an order that already ended with `verdict`, as it is sent again."""
    return Reply.finished(verdict^, Optional[String](), True)


def _unresent(var verdict: Verdict) -> Reply:
    """The answer to an order that ended with `verdict` just now."""
    return Reply.finished(verdict^, Optional[String](), False)


def _no_record(rig: StdHost, service: String) raises -> Bool:
    """No step record of `service` is on the host."""
    return not Bool(lstat(rig.state + "/" + service + "/" + RECORD_FILE))


# Proves every row of the table (a missing verb, a try of 0, a service name that is empty, has a blank, is 256 bytes or holds a
# `/`, `+`, a leading `-`, a version that starts with `.`, is empty, is 256 bytes or holds a `/`, a digest of 63 digits, of upper
# case digits or empty, and every verb that names a package or a service) is refused `invalid_order` with the text "the order's
# <field> <rule>", and that the `maintain` with no action is refused naming `maintain.action`; and that nothing was asked of the
# package manager and the state directory was never made. Catches a malformed order that reaches the package manager or a lock.
def test_an_unspecified_or_malformed_order_is_refused_naming_the_field() raises:
    var rig = StdHost.new("malformed")
    var daemon = rig.daemon()
    var ok = d()
    var long_version = "1" * 256
    var long_service = "s" * 256
    var upper = "AB" * 32
    var short = "a" * 63
    var rows = List[OrderRow]()
    rows.append(OrderRow(bare_order(), "verb", NO_VERB))
    rows.append(OrderRow(update_order("web", "2.0.0", ok, 0), "try", NO_TRY))
    rows.append(OrderRow(update_order("we b", "2.0.0", ok, 1), "update.service", SERVICE_RULE))
    rows.append(OrderRow(update_order("", "2.0.0", ok, 1), "update.service", SERVICE_RULE))
    rows.append(OrderRow(update_order(long_service, "2.0.0", ok, 1), "update.service", SERVICE_RULE))
    rows.append(OrderRow(update_order("web", ".2.0", ok, 1), "update.version", VERSION_RULE))
    rows.append(OrderRow(update_order("web", long_version, ok, 1), "update.version", VERSION_RULE))
    rows.append(OrderRow(update_order("web", "", ok, 1), "update.version", VERSION_RULE))
    rows.append(OrderRow(update_order("web", "2.0/0", ok, 1), "update.version", VERSION_RULE))
    rows.append(OrderRow(update_order("web", "2.0.0", short, 1), "update.package_digest", DIGEST_RULE))
    rows.append(OrderRow(update_order("web", "2.0.0", upper, 1), "update.package_digest", DIGEST_RULE))
    rows.append(OrderRow(update_order("web", "2.0.0", "", 1), "update.package_digest", DIGEST_RULE))
    rows.append(OrderRow(force_rollback_order("w/b", "1.0.0", ok, 1), "force_rollback.service", SERVICE_RULE))
    rows.append(OrderRow(install_order_with("web", "2.0.0", short), "install.package_digest", DIGEST_RULE))
    rows.append(OrderRow(force_order_with("web", ".1", ok, 1), "force.version", VERSION_RULE))
    rows.append(OrderRow(uninstall_order("", 1), "uninstall.service", SERVICE_RULE))
    rows.append(OrderRow(abort_verb_order("a b"), "abort.service", SERVICE_RULE))
    rows.append(OrderRow(clear_halt_order("x+y", 1), "clear_halt.service", SERVICE_RULE))
    rows.append(OrderRow(clear_record_order("-web"), "clear_record.service", SERVICE_RULE))
    # A `maintain` with no action is refused naming it: it is none of `RUN`, `RETRY` and `PUT_BACK`.
    rows.append(OrderRow(maintain_default_order(), "maintain.action", ACTION_RULE))
    for row in rows:
        assert_equal(
            daemon.order(row.order),
            Reply.refused(Refusal.INVALID_ORDER, "the order's " + row.field + " " + row.rule),
            msg=row.field,
        )
    assert_equal(len(rig.tools()), 0)
    assert_false(Bool(lstat(rig.state)))


# Proves a package whose `min_hostkeeper` is above the daemon's own version (0.2.0 over 0.1.0) is refused `daemon_too_old`, and that
# nothing ran, nothing was asked of the package manager and no step record was written. Catches a package that needs a newer daemon
# being run, staged or written.
def test_min_hostkeeper_above_the_running_daemon_is_refused() raises:
    var rig = StdHost.new("too-old")
    rig.seeded("web", BASE)
    var daemon = rig.daemon()
    var text = manifest_text("web", "2.0.0").replace('min_hostkeeper = "0.1.0"', 'min_hostkeeper = "0.2.0"')
    rig.manifest("web", "2.0.0", text)
    var reply = daemon.order(rig.update("web", "2.0.0", 1))
    assert_true(reply.refusal() == Optional(Refusal.DAEMON_TOO_OLD), msg=String(reply))
    assert_equal(len(rig.launcher.runs()), 0)
    assert_equal(len(rig.tools()), 0)
    assert_true(_no_record(rig, "web"))


# Proves with 1.10.0 running that an `update` to 1.9.0 is refused `below_running` with the text "1.9.0 is below 1.10.0" and asks
# nothing of the package manager, and that a `force_rollback` of the same package runs (its first step is `prepare`). Catches a
# downgrade rule that ignores the verb, or that compares versions as text (as text 1.9.0 sorts above 1.10.0).
def test_an_update_below_the_running_version_is_refused_but_force_rollback_is_accepted() raises:
    var rig = StdHost.new("below")
    var daemon = rig.daemon()
    rig.seeded("web", "1.10.0")
    rig.add("web", "1.9.0")
    assert_equal(
        daemon.order(rig.update("web", "1.9.0", 1)),
        Reply.refused(Refusal.BELOW_RUNNING, "1.9.0 is below 1.10.0"),
    )
    assert_equal(len(rig.tools()), 0)
    assert_equal(daemon.order(rig.force_rollback("web", "1.9.0", 2)), succeeded())
    assert_equal(rig.launcher.steps("web")[0], Step.PREPARE)


# Proves while alpha's `prepare` is held another package's order for alpha is `busy` at once with the text "alpha is locked by an
# order to update it to 2.0.0", that beta's order is served (it asks for its package while alpha's step is held), that both end
# `succeeded`, and that no two steps ran at once. Catches orders that queue behind a busy service, or a lock that is global.
def test_a_second_order_while_one_runs_is_busy() raises:
    var rig = StdHost.new("busy")
    rig.add("alpha", "2.0.0")
    rig.add("alpha", "3.0.0")
    rig.add("beta", "2.0.0")
    var gate = rig.launcher.hold("alpha", Step.PREPARE)
    var daemon = rig.daemon()
    var first = spawn_order(daemon, rig.update("alpha", "2.0.0", 1))
    gate.entered(first)
    var other = daemon.order(rig.update("alpha", "3.0.0", 2))
    assert_equal(
        other,
        Reply.refused(Refusal.BUSY, "alpha is locked by an order to update it to 2.0.0"),
    )
    var asked = rig.asked()
    var second = spawn_order(daemon, rig.update("beta", "2.0.0", 1))
    assert_equal(asked.wait(second), "beta=" + pv("2.0.0"))
    gate.release()
    assert_equal(first.result(), succeeded())
    assert_equal(second.result(), succeeded())
    assert_equal(rig.launcher.most_running(), 1)


# Proves the same order sent while it runs is answered `Running`, that once it ended its steps are prepare, cutover, verify and
# cleanup, and that sent again it is answered with its recorded verdict, marked resent, and the hook ran no more. Catches a resend
# that runs the order a second time.
def test_a_second_order_for_the_same_package_is_a_resend_not_a_second_run() raises:
    var rig = StdHost.new("resend")
    rig.add("web", "2.0.0")
    var gate = rig.launcher.hold("web", Step.PREPARE)
    var daemon = rig.daemon()
    var order = rig.update("web", "2.0.0", 1)
    var first = spawn_order(daemon, order.copy())
    gate.entered(first)
    assert_equal(daemon.order(order), Reply.running())
    gate.release()
    assert_equal(first.result(), succeeded())
    var steps: List[Step] = [Step.PREPARE, Step.CUTOVER, Step.VERIFY, Step.CLEANUP]
    assert_equal(rig.launcher.steps("web"), steps)
    assert_equal(daemon.order(order), _resent(Verdict.succeeded(False)))
    assert_equal(rig.launcher.steps("web"), steps)


# Proves that after the daemon that ran an order is gone a new daemon on the same directories answers the same order (the same
# try) from the step record: the failed-before-commit verdict, marked resent, with no new run of the launcher, and the record holds
# try 4. Catches a daemon that forgets its verdicts across a restart.
def test_resend_after_daemon_death_returns_the_recorded_verdict() raises:
    var rig = StdHost.new("death")
    rig.add("web", "2.0.0")
    var order = rig.update("web", "2.0.0", 4)
    rig.launcher.exits("web", Step.PREPARE, 1)
    var first = rig.daemon()
    var reply = first.order(order)
    assert_equal(reply, _unresent(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE)))
    _ = first^
    var runs = len(rig.launcher.runs())
    var second = rig.daemon()
    assert_equal(second.order(order), _resent(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE)))
    assert_equal(len(rig.launcher.runs()), runs)
    assert_true(rig.record("web").order_try == Optional[UInt64](4))


# Proves the order of try 3 for version 2.1.0, sent after the one of try 3 for 2.0.0 ended, is refused `try_conflict` with the
# text "update 2.1.0 try 3 of web; the step record holds try 3", and that only the first order downloaded a package. Catches a
# same-try order with another version being run or answered from the record.
def test_same_try_with_a_different_version_is_try_conflict() raises:
    var rig = StdHost.new("conflict-v")
    rig.add("web", "2.0.0")
    rig.add("web", "2.1.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(rig.update("web", "2.0.0", 3)), succeeded())
    assert_equal(
        daemon.order(rig.update("web", "2.1.0", 3)),
        Reply.refused(Refusal.TRY_CONFLICT, "update 2.1.0 try 3 of web; the step record holds try 3"),
    )
    assert_equal(rig.downloads(), 1)


# Proves the order of try 3 for the same version with another package digest, sent after the first ended, is refused
# `try_conflict` and only the first order downloaded a package. Catches a same-try order with another digest being taken for a
# resend.
def test_same_try_with_a_different_digest_is_try_conflict() raises:
    var rig = StdHost.new("conflict-d")
    rig.add("web", "2.0.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(rig.update("web", "2.0.0", 3)), succeeded())
    var other = digest("cd")
    var entry = rig.entry("web", "2.0.0")
    entry.digest = other
    var order = with_entry(update_order("web", "2.0.0", other, 3), entry)
    var reply = daemon.order(order)
    assert_true(reply.refusal() == Optional(Refusal.TRY_CONFLICT), msg=String(reply))
    assert_equal(rig.downloads(), 1)


# Proves after try 5 ended an order of try 4 is refused `stale_try`, for another version and for the same one, and only the first
# order downloaded a package. Catches a lower try being run (a stale resend from before a coordinator restart).
def test_a_lower_try_is_stale_try() raises:
    var rig = StdHost.new("stale")
    rig.add("web", "2.0.0")
    rig.add("web", "2.1.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(rig.update("web", "2.0.0", 5)), succeeded())
    var versions: List[String] = ["2.1.0", "2.0.0"]
    for version in versions:
        var reply = daemon.order(rig.update("web", version, 4))
        assert_true(reply.refusal() == Optional(Refusal.STALE_TRY), msg=version)
    assert_equal(rig.downloads(), 1)


# Proves a higher try of another version runs once the last order ended, that the record then holds that version and its try 2,
# and that the two orders ran eight steps between them. Catches a higher try that is not run once the last order ended.
def test_a_higher_try_runs_once_the_last_order_ended() raises:
    var rig = StdHost.new("higher")
    rig.add("web", "2.0.0")
    rig.add("web", "2.1.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(rig.update("web", "2.0.0", 1)), succeeded())
    assert_equal(daemon.order(rig.update("web", "2.1.0", 2)), succeeded())
    var rec = rig.record("web")
    assert_equal(rec.target_version, "2.1.0")
    assert_true(rec.order_try == Optional[UInt64](2))
    assert_equal(len(rig.launcher.steps("web")), 8)


# Proves that after the launcher lost the `cutover` of 2.0.0 (the order is refused `launcher_failed` and its record is left
# running) a higher try of another version is `busy`, and that the same version with a higher try resumes the unfinished order,
# stopping its unit by name (`updater-web-cutover-1`) first, and runs cutover again, verify and cleanup. Catches a higher try of
# another package run over an unfinished order.
def test_a_higher_try_during_an_unfinished_different_package_is_busy() raises:
    var rig = StdHost.new("unfinished")
    rig.add("web", "2.0.0")
    rig.add("web", "3.0.0")
    rig.launcher.lose("web", Step.CUTOVER)
    var daemon = rig.daemon()
    var lost = daemon.order(rig.update("web", "2.0.0", 1))
    assert_true(lost.refusal() == Optional(Refusal.LAUNCHER_FAILED), msg=String(lost))
    var reply = daemon.order(rig.update("web", "3.0.0", 2))
    assert_true(reply.refusal() == Optional(Refusal.BUSY), msg=String(reply))
    assert_equal(daemon.order(rig.update("web", "2.0.0", 2)), succeeded())
    var stops: List[String] = ["updater-web-cutover-1"]
    assert_equal(rig.launcher.stops(), stops)
    var steps: List[Step] = [Step.PREPARE, Step.CUTOVER, Step.CUTOVER, Step.VERIFY, Step.CLEANUP]
    assert_equal(rig.launcher.steps("web"), steps)


# Proves after an update of alpha exits 76 (halt) every other order for alpha is refused `halted` (another version, the same
# package with a higher try, a `force_rollback`, and the same version with a lower try), that the resend of the halting order is
# answered with the halt, marked resent, that only `prepare` ever ran, and that beta's order still runs. Catches a halt that holds
# one version only, or every service.
def test_a_halt_record_holds_every_later_order_for_the_service_and_no_other() raises:
    var rig = StdHost.new("halt")
    rig.seeded("alpha", "1.0.0")
    rig.add("alpha", "2.0.0")
    rig.add("alpha", "2.1.0")
    rig.add("beta", "2.0.0")
    rig.launcher.exits("alpha", Step.PREPARE, 76)
    var daemon = rig.daemon()
    var halted = daemon.order(rig.update("alpha", "2.0.0", 1))
    assert_equal(halted, _unresent(Verdict.halt()))
    var later = List[Order]()
    later.append(rig.update("alpha", "2.1.0", 2))
    later.append(rig.update("alpha", "2.0.0", 2))
    later.append(rig.force_rollback("alpha", "1.0.0", 3))
    later.append(rig.update("alpha", "2.1.0", 1))
    for order in later:
        assert_true(daemon.order(order).refusal() == Optional(Refusal.HALTED), msg="a later order of alpha")
    assert_equal(daemon.order(rig.update("alpha", "2.0.0", 1)), _resent(Verdict.halt()))
    var steps: List[Step] = [Step.PREPARE]
    assert_equal(rig.launcher.steps("alpha"), steps)
    assert_equal(daemon.order(rig.update("beta", "2.0.0", 1)), succeeded())
    assert_true(rig.rig.dir.path.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
