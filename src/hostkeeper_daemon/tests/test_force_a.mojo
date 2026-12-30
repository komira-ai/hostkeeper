# =============================================================================
# test_force_a.mojo -- the hookless `force` on a host (design section 5.6, the host's half): what it refuses and when, the checks it
# skips, a running step it stops, the order of its parts and the units it starts.
# =============================================================================
#
# The port of the first twelve tests of crates/hostkeeper-daemon/tests/force.rs, whose 952 lines are split in two (the last
# eleven are in test_force_b.mojo): force_is_refused_for_hostkeeper_and_without_a_registered_digest,
# force_skips_only_busy_and_the_standing_halt, force_to_an_older_version_is_accepted_with_no_local_floor,
# force_fetches_and_verifies_before_it_stops_anything, force_over_a_standing_halt_lifts_the_halt,
# a_halt_lift_that_cannot_be_written_stops_the_force, force_stops_a_running_step_and_closes_its_record_forced_over,
# force_interrupts_a_running_prepare_and_the_runner_launches_no_rollback, force_does_not_wait_for_another_services_step,
# force_takes_the_service_lock_only_and_a_second_order_for_the_service_is_busy_not_queued,
# force_runs_the_steps_in_the_documented_order and force_starts_exactly_the_units_the_target_lists. Every test of the Rust
# file is ported, in test_force_a.mojo or test_force_b.mojo; none is left out.
#
# Changes from the Rust: a daemon is a handle (no `Arc`); the launcher's and the clock's gates are `Gate`s that a test releases
# by hand; a thread of the test is `spawn_order`; the placed log is read through the functions of testing_force; the rig's
# fake host answers the package manager as the Rust `NativeHost` does. No test asserts a time: a wait is a `Signal` or a
# `Gate` that names the order that would end it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.checks import Check, Checks
from hostkeeper_daemon.order_types import DIGEST_RULE
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import lines, name, snapshot_paths, succeeded
from hostkeeper_daemon.testing_force import (
    UNIT,
    WEB,
    asked_active,
    calls,
    failed,
    link_of,
    placed_count,
    started,
    token_of,
)
from hostkeeper_daemon.testing_host import StdHost, runs, unit
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import d, digest, force_order, with_entry
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_hook import Class, Phase, Step, VerdictKind
from hostkeeper_steps._sys import join, lstat, mkdir_p, read_file, write_private
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.record import PARAMS_FILE, RECORD_FILE
from hostkeeper_steps.record_store import CrashGate


def _web(host: StdHost, version: String) raises:
    """`version` of `web`, with the manifest every rule accepts, published in the host's repository."""
    _ = host.pin(WEB, version)


def _exists(path: String) raises -> Bool:
    """Whether anything is at `path`, a link included."""
    return Bool(lstat(path))


def _keep(host: StdHost) raises:
    """Uses the host's scratch directory last: Mojo drops a value after its last use, and the directory goes with it, so a test
    that runs an order on the host (or a thread of one) ends with this call, as the Rust `TempDir` lives to the end of the test."""
    assert_true(_exists(host.rig.dir.path), msg="the host's scratch directory is still there")


def _is_halt(reply: Reply) -> Bool:
    """Whether `reply` is a finished order whose verdict is `Halt`."""
    return reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.HALT


def _refused_with(reply: Reply, refusal: Refusal) -> Bool:
    """Whether `reply` is a refusal (or an interruption) of the kind `refusal`."""
    var got = reply.refusal()
    return Bool(got) and got.value() == refusal


def _is_halt_of(host: StdHost, service: String) raises -> Bool:
    """Whether the step record of `service` ended `Halt`."""
    return host.verdict(service).kind == VerdictKind.HALT


def _list(*items: String) -> List[String]:
    """The given strings as one list."""
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _set(*items: String) -> List[String]:
    """The given strings as a sorted list without a repeat: a set, as `FakeUnitControl.active` lists one."""
    var out = List[String]()
    for item in items:
        var seen = False
        for i in range(len(out)):
            if out[i] == item:
                seen = True
        if seen:
            continue
        var at = len(out)
        out.append(item.copy())
        while at > 0 and out[at - 1] > out[at]:
            var held = out[at - 1].copy()
            out[at - 1] = out[at].copy()
            out[at] = held^
            at -= 1
    return out^


def _seed(host: StdHost, service: String, file: String, text: String) raises:
    """Puts the file `file` holding `text` in the state directory of `service`."""
    var dir = join(host.state, service)
    mkdir_p(dir)
    write_private(join(dir, file), text.as_bytes())


def _expect_token(reply: Reply, token: String) raises:
    """The reply carries `token`: the token of a refusal, the reason of a failure."""
    var got = token_of(reply)
    assert_true(Bool(got) and got.value() == token, String(reply))


def _halted_web(host: StdHost) raises:
    """`web`, which `rig.add` put at 1.0.0 and whose `prepare` exits 76, is updated to 1.0.0 and halts; the daemon that did it ends
    with this call."""
    var boot = host.booted()
    var daemon = boot[0].copy()
    var halted = daemon.order(host.update(WEB, "1.0.0", 1))
    assert_true(_is_halt(halted), String(halted))


# Proves a force of `hostkeeper` itself, one without a digest, or one whose service's halt generation or step record cannot be
# read is refused with its token, and nothing is asked, placed or written. Catches such a force reaching the package manager, a
# lock or the disk.
def test_force_is_refused_for_hostkeeper_and_without_a_registered_digest() raises:
    var host = StdHost.new("force-refused")
    var daemon = host.daemon()
    assert_equal(
        daemon.order(host.force("hostkeeper", "2.0.0", 1, 1)),
        Reply.refused(Refusal.SELF_SERVICE, "hostkeeper updates itself by its own path, never by a force"),
    )
    assert_equal(
        daemon.order(force_order(WEB, "2.0.0", "", 1, 1)),
        Reply.refused(Refusal.INVALID_ORDER, "the order's force.package_digest " + DIGEST_RULE),
    )
    assert_false(_exists(host.state))
    _seed(host, "api", "held-halt", "two\n")
    var held = daemon.order(host.force("api", "2.0.0", 1, 1))
    assert_true(_refused_with(held, Refusal.HALT_UNREADABLE), String(held))
    _seed(host, "db", RECORD_FILE, "{")
    var record = daemon.order(host.force("db", "2.0.0", 1, 1))
    assert_true(_refused_with(record, Refusal.RECORD_UNREADABLE), String(record))
    assert_equal(len(host.tools()), 0)
    assert_equal(placed_count(host), 0)
    assert_false(Bool(daemon.ctx.locks.holder(name("hostkeeper"))))
    assert_false(Bool(daemon.ctx.locks.holder(name(WEB))))
    assert_false(Bool(daemon.ctx.locks.holder(name("api"))))
    assert_false(Bool(daemon.ctx.locks.holder(name("db"))))
    _keep(host)


# Proves a force makes the checks it must and skips the two it must: the list skips exactly `busy` and the halt; each other
# check refuses a force with its token and places nothing; and a force runs past an unfinished hooked update of another package
# and past a standing halt, both of which refuse an `update`. Catches a refactor that makes a force skip a check it must make, or
# make one it must skip.
def test_force_skips_only_busy_and_the_standing_halt() raises:
    for check in Check.all():
        var skipped = check == Check.BUSY or check == Check.HALT
        assert_equal(Checks.for_force().skips(check), skipped)
        assert_false(Checks.hooked().skips(check))
    var skipped = Checks.for_force().skipped()
    assert_equal(len(skipped), 2)
    assert_true(skipped[0] == Check.BUSY)
    assert_true(skipped[1] == Check.HALT)
    assert_equal(len(Checks.hooked().skipped()), 0)

    var host = StdHost.new("force-checks")
    var daemon = host.daemon()
    var too_new = manifest_text(WEB, "2.4.0").replace('min_hostkeeper = "0.1.0"', 'min_hostkeeper = "0.2.0"')
    host.manifest(WEB, "2.4.0", too_new)
    var elsewhere = host.entry(WEB, "2.5.0")
    elsewhere.repository = Optional[String]("elsewhere")
    _expect_token(daemon.order(force_order("we b", "2.0.0", d(), 1, 0)), "invalid_order")
    _expect_token(daemon.order(force_order(WEB, "2.0.0", digest("AB"), 1, 0)), "invalid_order")
    _expect_token(daemon.order(host.force(WEB, "2.4.0", 1, 0)), "daemon_too_old")
    _expect_token(
        daemon.order(with_entry(force_order(WEB, "2.5.0", elsewhere.digest, 1, 0), elsewhere)), "repository_unknown"
    )
    assert_equal(placed_count(host), 0)
    assert_false(_exists(join(join(host.state, WEB), RECORD_FILE)))

    # Busy: the unfinished update holds every other update off, and the force stops it.
    var busy_host = StdHost.new("force-busy")
    busy_host.add(WEB, "1.0.0")
    _web(busy_host, "3.0.0")
    var busy_boot = busy_host.booted()
    var busy_daemon = busy_boot[0].copy()
    busy_host.launcher.lose(WEB, Step.PREPARE)
    var lost = busy_daemon.order(busy_host.update(WEB, "1.0.0", 1))
    assert_true(_refused_with(lost, Refusal.LAUNCHER_FAILED), String(lost))
    var busy = busy_daemon.order(busy_host.update(WEB, "3.0.0", 2))
    assert_true(_refused_with(busy, Refusal.BUSY), String(busy))
    assert_equal(busy_daemon.order(busy_host.force(WEB, "3.0.0", 3, 0)), succeeded())
    assert_equal(busy_host.launcher.stops(), _list("updater-web-prepare-1"))

    # The halt: a halted service refuses every update, and the force of the held generation runs.
    var halted_host = StdHost.new("force-halted")
    halted_host.add(WEB, "1.0.0")
    _web(halted_host, "3.0.0")
    var halted_boot = halted_host.booted()
    var halted_daemon = halted_boot[0].copy()
    halted_host.launcher.exits(WEB, Step.PREPARE, 76)
    var halted = halted_daemon.order(halted_host.update(WEB, "1.0.0", 1))
    assert_true(_is_halt(halted), String(halted))
    var refused = halted_daemon.order(halted_host.update(WEB, "3.0.0", 2))
    assert_true(_refused_with(refused, Refusal.HALTED), String(refused))
    assert_equal(halted_daemon.order(halted_host.force(WEB, "3.0.0", 3, 0)), succeeded())
    _keep(host)
    _keep(busy_host)
    _keep(halted_host)


# Proves a floor of the host's own is not there: with 3.0.0 running, a force to 2.0.0 runs to `Succeeded`, `previous` names 3.0.0,
# and the downgrade adds no path to the state directory or beside `placed.json`. Catches a force held to a local floor.
def test_force_to_an_older_version_is_accepted_with_no_local_floor() raises:
    var host = StdHost.new("force-older")
    var daemon = host.daemon()
    _web(host, "3.0.0")
    _web(host, "2.0.0")
    host.forced(daemon, "3.0.0", 1)
    var before = snapshot_paths(host.state)
    before.extend(snapshot_paths(host.rig.dir.join("placed")))
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    var current = link_of(host, WEB, "current")
    assert_true(Bool(current) and current.value() == "2.0.0")
    var previous = link_of(host, WEB, "previous")
    assert_true(Bool(previous) and previous.value() == "3.0.0")
    var after = snapshot_paths(host.state)
    after.extend(snapshot_paths(host.rig.dir.join("placed")))
    assert_equal(after, before)
    _keep(host)


# Proves a version is had and checked before anything is changed on the host (design section 8.10, "Force of a version not on the
# host"): a package whose index entry is not the order's pin (`package_digest_mismatch`) and one from a repository the host does
# not configure (`repository_unknown`) each fail before the commit with nothing stopped, switched or linked, `current` and the
# record as they were. Catches a change to the host made before the target is had and checked.
def test_force_fetches_and_verifies_before_it_stops_anything() raises:
    var host = StdHost.new("force-fetch")
    var daemon = host.daemon()
    _web(host, "1.0.0")
    host.forced(daemon, "1.0.0", 1)
    var record_path = join(join(host.state, WEB), RECORD_FILE)
    var record = read_file(record_path)
    var ran = len(host.tools())
    var other_bytes = host.entry(WEB, "2.0.0")
    other_bytes.digest = d()
    var other_order = with_entry(force_order(WEB, "2.0.0", d(), 2, 0), other_bytes)
    var elsewhere = host.entry(WEB, "2.1.0")
    elsewhere.repository = Optional[String]("elsewhere")
    var elsewhere_order = with_entry(force_order(WEB, "2.1.0", elsewhere.digest, 3, 0), elsewhere)
    assert_equal(
        daemon.order(other_order),
        failed(Phase.BEFORE_COMMIT, Class.RELEASE, "package_digest_mismatch"),
    )
    assert_equal(
        daemon.order(elsewhere_order),
        failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT, "repository_unknown"),
    )
    assert_equal(placed_count(host), 0)
    var tools = host.tools()
    for i in range(ran, len(tools)):
        assert_false(tools[i] == "apt-get install")
    var current = link_of(host, WEB, "current")
    assert_true(Bool(current) and current.value() == "1.0.0")
    assert_equal(host.units.active(), _set(UNIT))
    assert_equal(read_file(record_path), record)
    _keep(host)


# Proves a standing halt is lifted by a force at the right moment (design section 5.4): with `web` and `api` halted and held at
# generation 2, a force with generation 3 that fails its stage leaves the hold at 2 and the halt in place; one that passes clears
# the halt, removes its held-halt file and runs; and a force of `api` with generation 2 runs and leaves its file at 2. Catches a
# halt lifted before the pre-checks, or ignored.
def test_force_over_a_standing_halt_lifts_the_halt() raises:
    var host = StdHost.new("force-lift")
    for service in _list(WEB, "api"):
        host.add(service, "1.0.0")
        _ = host.pin(service, "3.0.0")
        host.launcher.exits(service, Step.PREPARE, 76)
    var boot = host.booted()
    var daemon = boot[0].copy()
    var halts = daemon.ctx.halts.copy()
    for service in _list(WEB, "api"):
        var halted = daemon.order(host.update(service, "1.0.0", 1))
        assert_true(_is_halt(halted), String(halted))
        halts.raise_to(name(service), 2)
    var other_bytes = host.entry(WEB, "2.0.0")
    other_bytes.digest = d()
    var other_order = with_entry(force_order(WEB, "2.0.0", d(), 2, 3), other_bytes)
    assert_equal(
        daemon.order(other_order),
        failed(Phase.BEFORE_COMMIT, Class.RELEASE, "package_digest_mismatch"),
    )
    assert_equal(halts.get(name(WEB)), 2)
    assert_true(_is_halt_of(host, WEB))
    assert_equal(daemon.order(host.force(WEB, "3.0.0", 3, 3)), succeeded())
    assert_false(Bool(halts.read(name(WEB))))
    assert_equal(daemon.order(host.force("api", "3.0.0", 2, 2)), succeeded())
    assert_equal(halts.get(name("api")), 2)
    _keep(host)


# Proves a lift whose write fails stops the force: with `web` halted and its record store failing every write, a force whose
# generation lifts the halt is refused `store_failed`, nothing is placed or switched, and the halt stands. Catches a lift whose
# failure is passed over.
def test_a_halt_lift_that_cannot_be_written_stops_the_force() raises:
    var host = StdHost.new("force-lift-fails")
    host.add(WEB, "1.0.0")
    _ = host.pin(WEB, "2.0.0")
    host.launcher.exits(WEB, Step.PREPARE, 76)
    _halted_web(host)
    var placed_before = placed_count(host)
    var failing = host.daemon().with_stores(StoreSeam.crashing(CrashGate.always()))
    var reply = failing.order(host.force(WEB, "2.0.0", 2, 1))
    assert_true(_refused_with(reply, Refusal.STORE_FAILED), String(reply))
    assert_equal(placed_count(host), placed_before)
    assert_true(_is_halt_of(host, WEB))
    _keep(host)


# Proves a force stops the right unit, does not wait for the step to end by itself and closes the update the right way (design
# section 8.10, "Force during a hooked update"): the `cutover` held in the launcher is stopped by the name its record gives, the
# update ends `Failed`, `forced_over`, with no `rollback` launched and its params file gone, and the force then runs. Catches a
# force that stops the wrong unit, waits for the step to end by itself, or closes the update another way.
def test_force_stops_a_running_step_and_closes_its_record_forced_over() raises:
    var host = StdHost.new("force-over")
    host.add(WEB, "1.0.0")
    _web(host, "2.0.0")
    var boot = host.booted()
    var daemon = boot[0].copy()
    var gate = host.launcher.hold(WEB, Step.CUTOVER)
    var stops = host.launcher.stops_seen()
    var updating = spawn_order(daemon, host.update(WEB, "1.0.0", 1))
    gate.entered(updating)
    # The force's first wait for the lock is held until the update has ended, so that it stops the step once.
    var waiting = host.clock.park_next_sleep()
    var forcing = spawn_order(daemon, host.force(WEB, "2.0.0", 2, 0))
    assert_equal(stops.wait(forcing), "updater-web-cutover-1")
    waiting.entered(forcing)
    gate.release()
    assert_equal(updating.join(), failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT, "forced_over"))
    waiting.release()
    assert_equal(forcing.join(), succeeded())
    assert_equal(host.launcher.steps(WEB), [Step.PREPARE, Step.CUTOVER])
    assert_equal(host.launcher.stops(), _list("updater-web-cutover-1"))
    assert_false(_exists(join(join(host.state, WEB), PARAMS_FILE)))
    var current = link_of(host, WEB, "current")
    assert_true(Bool(current) and current.value() == "2.0.0")
    _keep(host)


# Proves the runner launches no `rollback` or `cleanup` for an update a force closed: a `prepare` held in the launcher, with no
# dead-man, is stopped by the force, and the launcher's log holds that one run and that one stop. Catches a runner that launches
# `rollback` or `cleanup` for an update a force closed.
def test_force_interrupts_a_running_prepare_and_the_runner_launches_no_rollback() raises:
    var host = StdHost.new("force-prepare")
    host.add(WEB, "1.0.0")
    _web(host, "2.0.0")
    var boot = host.booted()
    var daemon = boot[0].copy()
    var log = Notes()
    host.launcher.log_to(log.copy())
    var gate = host.launcher.hold(WEB, Step.PREPARE)
    var stops = host.launcher.stops_seen()
    var updating = spawn_order(daemon, host.update(WEB, "1.0.0", 1))
    gate.entered(updating)
    var waiting = host.clock.park_next_sleep()
    var forcing = spawn_order(daemon, host.force(WEB, "2.0.0", 2, 0))
    assert_equal(stops.wait(forcing), "updater-web-prepare-1")
    waiting.entered(forcing)
    gate.release()
    assert_equal(updating.join(), failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT, "forced_over"))
    waiting.release()
    assert_equal(forcing.join(), succeeded())
    assert_equal(lines(log), _list("run updater-web-prepare-1", "stop updater-web-prepare-1"))
    _keep(host)


# Proves a force touches no other service's step and does not wait on the step lock: with `api`'s `prepare` holding the step lock,
# a force of `web` runs to `Succeeded`, `api`'s record keeps its bytes and no unit of `api` is stopped; `api`'s update then ends
# as it would have. Catches a force that touches another service's step, or waits on the step lock.
def test_force_does_not_wait_for_another_services_step() raises:
    var host = StdHost.new("force-other")
    host.add("api", "1.0.0")
    _web(host, "2.0.0")
    var boot = host.booted()
    var daemon = boot[0].copy()
    var gate = host.launcher.hold("api", Step.PREPARE)
    var updating = spawn_order(daemon, host.update("api", "1.0.0", 1))
    gate.entered(updating)
    var record = join(join(host.state, "api"), RECORD_FILE)
    var before = read_file(record)
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 1, 0)), succeeded())
    assert_equal(read_file(record), before)
    assert_equal(len(host.launcher.stops()), 0)
    gate.release()
    assert_equal(updating.join(), succeeded())
    _keep(host)


# Proves a force keeps its service's lock to its verdict and queues nothing: while the force waits for its unit (step 15), an
# update of `web` is `busy` at once, the same force again is `running`, and an update of `api` runs to its end. Catches a force
# that lets go of its service's lock before its verdict, or queues what comes meanwhile.
def test_force_takes_the_service_lock_only_and_a_second_order_for_the_service_is_busy_not_queued() raises:
    var host = StdHost.new("force-busy-not-queued")
    _web(host, "2.0.0")
    host.add("api", "1.0.0")
    var boot = host.booted()
    var daemon = boot[0].copy()
    host.units.active_after(UNIT, 1)
    var parked = host.clock.park_next_sleep()
    var forcing = spawn_order(daemon, host.force(WEB, "2.0.0", 1, 0))
    parked.entered(forcing)
    assert_equal(
        daemon.order(host.update(WEB, "2.0.0", 2)),
        Reply.refused(Refusal.BUSY, "web is locked by an order to force it to 2.0.0"),
    )
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 1, 0)), Reply.running())
    assert_equal(daemon.order(host.update("api", "1.0.0", 1)), succeeded())
    parked.release()
    assert_equal(forcing.join(), succeeded())
    _keep(host)


# Proves the parts of a force run in the documented order: for a target that drops a `run` unit and adds one, the calls are the
# stop of the `run` units of both versions (the union, in name order), the switch of `current`, `daemon-reload`, and the starts of
# the target's. Catches a part of a force run out of its order (a start before `daemon-reload`, a stop after the switch).
def test_force_runs_the_steps_in_the_documented_order() raises:
    var host = StdHost.new("force-order")
    var daemon = host.daemon()
    var gone = unit(WEB, "gone")
    var new = unit(WEB, "new")
    host.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", _list(UNIT, gone)))
    host.manifest(WEB, "2.0.0", runs(WEB, "2.0.0", _list(UNIT, new)))
    host.forced(daemon, "1.0.0", 1)
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    assert_equal(
        calls(host),
        _list("stop " + gone, "stop " + UNIT, "switch", "reload", "start " + UNIT, "start " + new),
    )
    _keep(host)


# Proves only the target's `run` units are started: the unit the old manifest lists is not, and neither is the other unit the
# target's package ships; the one `run` unit is started and active. Catches the old manifest's `run` list used for the starts, or
# every unit of the target started.
def test_force_starts_exactly_the_units_the_target_lists() raises:
    var host = StdHost.new("force-starts")
    var daemon = host.daemon()
    var old = unit(WEB, "old")
    var extra = unit(WEB, "extra")
    host.manifest(WEB, "1.0.0", runs(WEB, "1.0.0", _list(old)))
    host.ship(WEB, "2.0.0", extra)
    host.forced(daemon, "1.0.0", 1)
    assert_equal(daemon.order(host.force(WEB, "2.0.0", 2, 0)), succeeded())
    assert_equal(started(host), _list(UNIT))
    assert_equal(host.units.active(), _set(UNIT))
    var shipped = join(join(host.version_dir(WEB, "2.0.0"), "tree/usr/lib/systemd/system"), extra)
    var found = lstat(shipped)
    assert_true(Bool(found), msg="the package ships the unit it does not run")
    assert_equal(asked_active(host, extra), 0)
    _keep(host)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
