# =============================================================================
# test_orders_b.mojo -- orders end to end through `Daemon.order`, second half: the steps of an update, the step runner's verdicts,
# the locks while a step cannot be stopped, the records the daemon cannot read, the release an order replaces, the repository's
# own verdict, the params a manifest declares and the held halt.
# =============================================================================
#
# The port of the last eleven tests of crates/hostkeeper-daemon/tests/orders.rs (the first twelve are test_orders_a.mojo; the Rust
# file is 816 lines, so the port is split in two files):
# an_update_runs_the_five_steps_of_the_new_packages_hook_in_order, a_failed_prepare_reports_failed_before_commit_and_runs_rollback,
# exit_75_reports_deferred_and_exit_76_reports_halt, an_unstoppable_step_keeps_the_service_lock_and_the_daemon_serving,
# lock_order_is_service_then_step, a_record_that_cannot_be_read_stops_the_services_orders,
# the_release_an_order_replaces_is_current_or_previous, a_state_directory_that_cannot_be_written_refuses_the_order,
# a_version_the_repository_does_not_list_is_deferred_and_writes_no_record,
# declared_params_refuse_what_a_params_file_may_not_hold and a_held_halt_that_cannot_be_read_stops_that_services_orders.
#
# Not ported: nothing.
#
# How the Rust seams read here:
#
#   * `Arc<Daemon>` and `Arc::clone` are the daemon handle itself (copies of a `Daemon` share their state); `thread::spawn(..)` and
#     `join` are `spawn_order` and `Spawned.result`; `gate.entered(&first)` is `gate.entered(first)`.
#   * The Rust test of the unstoppable step builds a daemon from `rig.ports()` with a frozen clock and a dead-man polling every
#     second: here the same ports are edited field by field (`ports.clock`, `ports.poll_secs`) and given to `rig.daemon_with_ports`.
#     The dead-man's sleeps are counted on the test clock (`clock.sleeps(2)`), never timed.
#   * `hook_path(package)` is `testing_versions.hook_path`; `rig.store.link(..)` is `rig.link(..)`; `rig.seeded(..)`/`rig.add(..)`
#     give no path, the version directory is `rig.version_dir(..)`; the launcher's `runs()` of the Rust file (what each step was run
#     with) is `rig.launcher.ran()`.
#   * `toml::Table` of `declared_params` is the table `toml.parse_toml` gives; the Rust `params.get_u64("bound")` is the integer the
#     params hold under that key.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from toml import parse_toml

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name, succeeded
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_host import StdHost, pv
from hostkeeper_daemon.testing_orders import d, update_order, with_entry
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_daemon.testing_versions import hook_path
from hostkeeper_daemon.verbs_prepare import declared_params
from hostkeeper_steps._sys import lstat, mkdir, mkdir_p, symlink, write_private
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.record import RECORD_FILE


def _resent(var verdict: Verdict) -> Reply:
    """The answer to an order that already ended with `verdict`, as it is sent again."""
    return Reply.finished(verdict^, Optional[String](), True)


def _unresent(var verdict: Verdict) -> Reply:
    """The answer to an order that ended with `verdict` just now."""
    return Reply.finished(verdict^, Optional[String](), False)


def _no_record(rig: StdHost, service: String) raises -> Bool:
    """No step record of `service` is on the host."""
    return not Bool(lstat(rig.state + "/" + service + "/" + RECORD_FILE))


# Proves an update runs prepare, cutover, verify and cleanup and no other step; that each is the new package's hook program in its
# sealed tree, run in the unit `updater-web-<step>-1`, and that only `prepare` is given the version directory; that the release it
# replaces keeps its tree digest and is the record's previous release; that the record holds the digest of the package ordered; and
# that the status of the service names `succeeded` as its last result. Catches the daemon running anything but the new package's
# hook, in another order, or touching the release it replaces.
def test_an_update_runs_the_five_steps_of_the_new_packages_hook_in_order() raises:
    var rig = StdHost.new("five")
    rig.seeded("web", "1.0.0")
    rig.add("web", "2.0.0")
    var old = rig.version_dir("web", "1.0.0")
    var new = rig.version_dir("web", "2.0.0")
    var old_digest = tree_digest(old)
    var daemon = rig.daemon()
    assert_equal(daemon.order(rig.update("web", "2.0.0", 1)), succeeded())
    var runs = rig.launcher.ran()
    var steps = List[Step]()
    for ran in runs:
        steps.append(ran.step)
    var expected: List[Step] = [Step.PREPARE, Step.CUTOVER, Step.VERIFY, Step.CLEANUP]
    assert_equal(steps, expected)
    for ran in runs:
        var program = new + "/tree/" + hook_path("web")
        assert_equal(ran.executable, program, msg=ran.unit)
        var artifact = Optional[String]()
        if ran.step == Step.PREPARE:
            artifact = Optional[String](new)
        assert_true(ran.artifact == artifact, msg=ran.unit)
        assert_equal(ran.unit, "updater-web-" + String(ran.step.name()) + "-1")
    assert_equal(tree_digest(old), old_digest)
    var rec = rig.record("web")
    assert_true(rec.previous_digest == Optional[String](old_digest))
    assert_equal(rec.tarball_digest, rig.pin("web", "2.0.0"))
    var status = daemon.status()
    var last = status.services[0].last_result()
    assert_true(Bool(last))
    assert_equal(last.value().verdict, Verdict.succeeded(False))
    assert_true(rig.rig.dir.path.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves a `prepare` that exits 1 is rolled back (the steps are prepare, rollback) and the order's verdict is failed before the
# commit, in the class of the release. Catches a failed `prepare` that is not rolled back, or reported in another phase.
def test_a_failed_prepare_reports_failed_before_commit_and_runs_rollback() raises:
    var rig = StdHost.new("prep-fail")
    rig.seeded("web", "1.0.0")
    rig.add("web", "2.0.0")
    rig.launcher.exits("web", Step.PREPARE, 1)
    var daemon = rig.daemon()
    assert_equal(
        daemon.order(rig.update("web", "2.0.0", 1)),
        _unresent(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE)),
    )
    var steps: List[Step] = [Step.PREPARE, Step.ROLLBACK]
    assert_equal(rig.launcher.steps("web"), steps)


# Proves through the real step runner that a `prepare` that exits 75 is rolled back and deferred (no retry time), and that one that
# exits 76 halts at once with no rollback. Catches a mapping of exit codes of the daemon's own.
def test_exit_75_reports_deferred_and_exit_76_reports_halt() raises:
    var rig = StdHost.new("exits")
    rig.add("alpha", "2.0.0")
    rig.add("beta", "2.0.0")
    rig.launcher.exits("alpha", Step.PREPARE, 75)
    rig.launcher.exits("beta", Step.PREPARE, 76)
    var daemon = rig.daemon()
    var reply = daemon.order(rig.update("alpha", "2.0.0", 1))
    assert_equal(reply, _unresent(Verdict.deferred(Optional[UInt64]())))
    var alpha_steps: List[Step] = [Step.PREPARE, Step.ROLLBACK]
    assert_equal(rig.launcher.steps("alpha"), alpha_steps)
    reply = daemon.order(rig.update("beta", "2.0.0", 1))
    assert_equal(reply, _unresent(Verdict.halt()))
    var beta_steps: List[Step] = [Step.PREPARE]
    assert_equal(rig.launcher.steps("beta"), beta_steps)


# Proves that when the dead-man cannot stop a step at its bound (alpha's `prepare`, 600 seconds, held past it on a clock that was
# moved on to 601) the order is interrupted `unstopped` and the service stays held as stuck; that another package's order and the
# resend of the same one are `busy`; that beta's order still runs; and that the status lists alpha and beta, alpha locked with its
# step running and beta not. Catches a daemon that exits, or lets go of the service, when the step cannot be stopped.
def test_an_unstoppable_step_keeps_the_service_lock_and_the_daemon_serving() raises:
    var rig = StdHost.new("unstopped")
    rig.add("alpha", "2.0.0")
    rig.add("alpha", "3.0.0")
    rig.add("beta", "2.0.0")
    rig.launcher.fail_stops("alpha")
    var stops = rig.launcher.stops_seen()
    var gate = rig.launcher.hold("alpha", Step.PREPARE)
    var clock = TestClock.frozen()
    var ports = rig.ports()
    ports.clock = clock.copy()
    ports.poll_secs = Optional[UInt64](1)
    var daemon = rig.daemon_with_ports(ports^)
    var first = spawn_order(daemon, rig.update("alpha", "2.0.0", 1))
    gate.entered(first)
    # Past the bound of `prepare` (600 seconds): the dead-man tries to stop the step. It ticks, then sleeps on the clock: by its
    # second sleep from here, one whole tick has looked past it.
    clock.advance(601)
    var ticked = clock.sleeps(2)
    assert_equal(stops.wait(ticked), "updater-alpha-prepare-1")
    gate.release()
    var reply = first.result()
    assert_true(reply.refusal() == Optional(Refusal.UNSTOPPED), msg=String(reply))
    var alpha = name("alpha")
    var held = daemon.ctx.locks.holder(alpha)
    assert_true(Bool(held))
    assert_true(held.value().stuck)
    var other = daemon.order(rig.update("alpha", "3.0.0", 2))
    assert_true(other.refusal() == Optional(Refusal.BUSY))
    var resend = daemon.order(rig.update("alpha", "2.0.0", 1))
    assert_true(resend.refusal() == Optional(Refusal.BUSY), msg=String(resend))
    assert_equal(daemon.order(rig.update("beta", "2.0.0", 1)), succeeded())
    var status = daemon.status()
    var names = List[String]()
    for listed in status.services:
        names.append(String(listed.service))
    var expected: List[String] = ["alpha", "beta"]
    assert_equal(names, expected)
    assert_true(status.services[0].locked and status.services[0].step_running())
    assert_false(status.services[1].step_running())
    assert_true(rig.rig.dir.path.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves that while a step of one service is held (alpha's `verify`) an order of another service gets its package (it asks for it
# outside the step lock) and then waits: its first step starts only after alpha's last, the launches are alpha four times then
# beta, both orders end `succeeded`, and no two runs overlapped. Catches two steps running at once on the host.
def test_lock_order_is_service_then_step() raises:
    var rig = StdHost.new("lock-order")
    rig.add("alpha", "2.0.0")
    rig.add("beta", "2.0.0")
    var alpha_gate = rig.launcher.hold("alpha", Step.VERIFY)
    var beta_gate = rig.launcher.hold("beta", Step.PREPARE)
    var daemon = rig.daemon()
    var alpha = spawn_order(daemon, rig.update("alpha", "2.0.0", 1))
    alpha_gate.entered(alpha)
    var asked = rig.asked()
    var beta = spawn_order(daemon, rig.update("beta", "2.0.0", 1))
    assert_equal(asked.wait(beta), "beta=" + pv("2.0.0"))
    alpha_gate.release()
    beta_gate.entered(beta)
    var services = List[String]()
    for ran in rig.launcher.ran():
        services.append(ran.service)
    var expected: List[String] = ["alpha", "alpha", "alpha", "alpha", "beta"]
    assert_equal(services, expected)
    beta_gate.release()
    assert_equal(alpha.result(), succeeded())
    assert_equal(beta.result(), succeeded())
    assert_equal(rig.launcher.most_running(), 1)
    assert_true(rig.rig.dir.path.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves an order over a step record that is not JSON (`{`), over one a newer daemon wrote (`{"schema": 2}`, which must never be
# changed) and over a record path that is a directory is refused `record_unreadable`, `record_newer` and `store_failed`, in that
# order, and that nothing was asked of the package manager and no step ran. Catches an order run over a record it cannot read.
def test_a_record_that_cannot_be_read_stops_the_services_orders() raises:
    var rig = StdHost.new("records")
    var daemon = rig.daemon()
    var services: List[String] = ["corrupt", "newer", "dir"]
    var refusals: List[Refusal] = [Refusal.RECORD_UNREADABLE, Refusal.RECORD_NEWER, Refusal.STORE_FAILED]
    for i in range(len(services)):
        var service = services[i]
        rig.add(service, "2.0.0")
        var dir = rig.state + "/" + service
        mkdir_p(dir)
        var path = dir + "/" + RECORD_FILE
        if service == "corrupt":
            write_private(path, String("{").as_bytes())
        elif service == "newer":
            write_private(path, String('{"schema": 2}').as_bytes())
        else:
            mkdir(path)
        var reply = daemon.order(rig.update(service, "2.0.0", 1))
        assert_true(reply.refusal() == Optional(refusals[i]), msg=service + ": " + String(reply))
    assert_equal(len(rig.tools()), 0)
    assert_equal(len(rig.launcher.runs()), 0)


# Proves that when `current` already names the target (the daemon switched before it stopped) the release replaced is the one
# `previous` names (the record's previous digest is the digest of 1.0.0's tree), and that when `current` names a version whose
# directory is gone (1.5.0) the order is refused `release_unreadable` before anything runs and no record is written. Catches the
# wrong release taken as the one an order replaces.
def test_the_release_an_order_replaces_is_current_or_previous() raises:
    var rig = StdHost.new("previous")
    rig.seeded("web", "1.0.0")
    var old = rig.version_dir("web", "1.0.0")
    rig.seeded("web", "2.0.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(rig.update("web", "2.0.0", 1)), succeeded())
    var rec = rig.record("web")
    assert_true(rec.previous_digest == Optional[String](tree_digest(old)))

    rig.add("api", "2.0.0")
    rig.link("api", "current", "1.5.0")
    var reply = daemon.order(rig.update("api", "2.0.0", 1))
    assert_true(reply.refusal() == Optional(Refusal.RELEASE_UNREADABLE), msg=String(reply))
    assert_true(_no_record(rig, "api"))


# Proves an order for a service whose state directory cannot be made (a dangling link is where the directory goes) is refused
# `store_failed` and no step ran. Catches an order run while the state directory cannot be written.
def test_a_state_directory_that_cannot_be_written_refuses_the_order() raises:
    var rig = StdHost.new("readonly")
    rig.add("web", "2.0.0")
    mkdir_p(rig.state)
    symlink("nowhere", rig.state + "/web")
    var reply = rig.daemon().order(rig.update("web", "2.0.0", 1))
    assert_true(reply.refusal() == Optional(Refusal.STORE_FAILED), msg=String(reply))
    assert_equal(len(rig.launcher.runs()), 0)


# Proves an order for 9.9.9, which the repository does not list, ends `Deferred` (not resent) with the reason
# `not_in_repository`, that no step record was written and no step ran. Catches a version the repository does not list reaching the
# runner.
def test_a_version_the_repository_does_not_list_is_deferred_and_writes_no_record() raises:
    var rig = StdHost.new("unlisted")
    rig.seeded("web", "1.0.0")
    var entry = rig.entry("web", "1.0.0")
    entry.digest = d()
    entry.package_version = Optional[String](pv("9.9.9"))
    var order = with_entry(update_order("web", "9.9.9", d(), 1), entry)
    var reply = rig.daemon().order(order)
    assert_true(reply.kind == Reply.FINISHED, msg="not finished: " + String(reply))
    assert_true(reply.verdict.kind == VerdictKind.DEFERRED, msg="not deferred: " + String(reply))
    assert_false(reply.resent, msg=String(reply))
    assert_true(reply.reason == Optional[String]("not_in_repository"), msg=String(reply))
    assert_true(_no_record(rig, "web"))
    assert_equal(len(rig.launcher.runs()), 0)


# Proves a manifest table that holds a key the hook's params reserve (`updater.target_version`) is refused `manifest_mismatch`, and
# that a table of scalars (`bound = 900`) passes as it is, with its integer in the params. Catches a manifest table the hook's
# params refuse being handed to the hook.
def test_declared_params_refuse_what_a_params_file_may_not_hold() raises:
    var reserved_text = String('"updater.target_version" = "1"')
    var reserved = parse_toml(reserved_text.as_bytes())
    var refusal = Optional[Refusal]()
    var raised = False
    try:
        _ = declared_params(reserved)
    except refused:
        raised = True
        refusal = refused.refusal()
    assert_true(raised, msg="a reserved key was accepted")
    assert_true(refusal == Optional(Refusal.MANIFEST_MISMATCH))
    var plain_text = String("bound = 900")
    var plain = parse_toml(plain_text.as_bytes())
    var params = declared_params(plain)
    var bound = params.get("bound")
    assert_true(Bool(bound))
    assert_true(bound.value().as_integer() == Optional[Int64](900))


# Proves a held halt file that is not a number (the text `seven` and a line feed) refuses web's order `halt_unreadable` with the
# text `the held halt generation of web is not a number: "seven\n"` (the line feed written as an escape), and that another
# service's order runs. Catches a held halt generation that
# cannot be read being taken as 0.
def test_a_held_halt_that_cannot_be_read_stops_that_services_orders() raises:
    var rig = StdHost.new("halt-garbage")
    rig.add("web", "2.0.0")
    rig.add("api", "2.0.0")
    mkdir_p(rig.state + "/web")
    write_private(rig.state + "/web/held-halt", String("seven\n").as_bytes())
    var daemon = rig.daemon()
    var reply = daemon.order(rig.update("web", "2.0.0", 1))
    assert_equal(
        reply,
        Reply.refused(
            Refusal.HALT_UNREADABLE,
            'the held halt generation of web is not a number: "seven\\n"',
        ),
    )
    assert_equal(daemon.order(rig.update("api", "2.0.0", 1)), succeeded())
    assert_true(rig.rig.dir.path.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
