# =============================================================================
# test_runner_orders.mojo -- the order as the runner reads it: its names, its try, its previous release and its bounds, and what
# the hook is told.
# =============================================================================
#
# Held here beside their own files, as a second form of the same behaviour: the tests of
# crates/hostkeeper-steps/tests/runner_names.rs (`an_order_with_unusable_names_is_refused`,
# `a_service_name_too_long_for_its_step_units_is_refused`, `a_service_name_may_hold_dashes_underscores_and_dots` and
# `an_order_with_half_of_the_previous_release_is_refused_before_anything_is_written`), of order_try.rs
# (`another_try_of_an_update_that_ended_runs_again`), of runner_hook_args.rs (the previous release's own hook) and of
# runner_forced.rs (`the_update_after_a_force_tells_the_hook_on_every_step`). The port of each of those Rust files is whole in
# test_runner_names.mojo, test_order_try.mojo, test_runner_hook_args.mojo and test_runner_forced.mojo (the runs of a release
# path that is not UTF-8 are `test_an_order_with_a_release_path_that_is_not_utf8_is_refused` of test_runner_names.mojo).
#
# New in the Mojo port: `a_bound_is_the_steps_own_the_ceiling_for_a_prepare_of_zero_and_none_otherwise` asks `Bounds.bound`
# directly, and `an_order_with_a_previous_release_is_not_the_first_install_that_ended` the answer of `same_update` for a record
# with no previous release.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._sys import join, lstat, unlink
from hostkeeper_steps.fakes import FAIL, Notes, Reply, RunHook
from hostkeeper_steps.launcher import StepCall
from hostkeeper_steps.order import PreviousHook, RunError, UpdateOrder
from hostkeeper_steps.order_util import path_str
from hostkeeper_steps.record import Loaded
from hostkeeper_steps.rig import (
    Rig,
    check_finished,
    expect_steps,
    failed,
    ok_finished,
    put,
    repeat,
    run_error,
    say,
    strings_text,
    units_of,
)


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "runo_" + name)


# Proves a service name outside the rule (empty, white space, a `/`, a non-ASCII letter, a leading `-` or `.`, a `+`, 256 bytes)
# is a bad order, refused before anything runs. Catches an order whose names could reach a unit name or a path unchecked.
def test_an_order_with_unusable_names_is_refused() raises:
    var rig = _rig("bad_names")
    if rig.place_is_open():
        return
    var names = List[String]()
    names.append("")
    names.append("a b")
    names.append("a/b")
    names.append("ünï")
    names.append("-a")
    names.append(".a")
    names.append("..")
    names.append("a+b")
    names.append(repeat("a", 256))
    for i in range(len(names)):
        var order = rig.order()
        order.service = names[i].copy()
        var err = run_error(rig.runner(), order)
        assert_equal(err.kind, RunError.BAD_ORDER)
        assert_equal(err.text, "the service name")
        assert_true("not valid" in String(err))
    assert_equal(len(rig.fake.events()), 0)


# Proves a release path that is not UTF-8 is a bad order, whatever the reason would otherwise be, and a path that is text is given
# back as it is. Catches a release path that is not UTF-8 reaching the params file and the artifact argument, which must be the
# same string.
def test_a_release_path_that_is_not_utf8_is_a_bad_order() raises:
    var raw: List[UInt8] = [UInt8(0x2F), UInt8(0x61), UInt8(0xFF)]
    var odd = String(unsafe_from_utf8=Span(raw))
    var kind = -1
    var text = String()
    var shown = String()
    try:
        _ = path_str(odd)
    except e:
        kind = e.kind
        text = e.text.copy()
        shown = String(e)
    assert_equal(kind, RunError.BAD_ORDER)
    assert_equal(text, "a release path that is not UTF-8")
    assert_equal(shown, "the order is not valid: a release path that is not UTF-8")
    assert_equal(path_str("/a/b"), "/a/b")


# Proves a service name that keeps the rule but is too long for the units its steps run in (`updater-<service>-<step>-
# <generation>.service` is at most 255 bytes for the longest step, `rollback`, and the largest generation) is refused with its
# text, before anything runs: 209 bytes run, 210 and 255 do not. Catches a length bound that holds only for a short generation.
def test_a_service_name_too_long_for_its_step_units_is_refused() raises:
    var rig = _rig("long_name")
    if rig.place_is_open():
        return
    var lengths = List[Int]()
    lengths.append(210)
    lengths.append(255)
    for i in range(len(lengths)):
        var service = repeat("a", lengths[i])
        var order = rig.order()
        order.service = service.copy()
        var err = run_error(rig.runner(), order)
        assert_equal(err.kind, RunError.UNIT_NAME_TOO_LONG)
        assert_equal(err.text, service)
        assert_equal(
            String(err),
            'the service name "'
            + service
            + '" is too long for the units its steps run in: `updater-<service>-<step>-<generation>.service` would pass 255'
            + " bytes",
        )
    assert_equal(len(rig.fake.events()), 0)
    var longest = "updater-" + repeat("a", 209) + "-rollback-18446744073709551615.service"
    assert_equal(longest.byte_length(), 255)
    var rig2 = _rig("longest_name")
    var order2 = rig2.order()
    order2.service = repeat("a", 209)
    check_finished(rig2.runner().run(order2), ok_finished())


# Proves a service name with `-`, `_` or `.` is accepted and carries into the unit names. Catches a name of the rule refused.
def test_a_service_name_may_hold_dashes_underscores_and_dots() raises:
    var rig = _rig("name_dash")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.service = "my-svc_1"
    check_finished(rig.runner().run(order), ok_finished())
    assert_equal(rig.fake.runs()[0].unit, "updater-my-svc_1-prepare-1")
    var rig2 = _rig("name_dot")
    var order2 = rig2.order()
    order2.service = "my.svc"
    check_finished(rig2.runner().run(order2), ok_finished())
    assert_equal(rig2.fake.runs()[0].unit, "updater-my.svc-prepare-1")


# Proves an order with only one of the previous release and the previous version is a bad order naming the pair, and no params
# file, no step record and no step comes of it; and that an update with both and a first install with neither run to success.
# Catches half of a pair written to the params file, which every step would then fail on.
def test_an_order_with_half_of_the_previous_release_is_refused_before_anything_is_written() raises:
    var rig = _rig("half_previous")
    if rig.place_is_open():
        return
    var release_alone = rig.order()
    release_alone.previous_version = None
    var version_alone = rig.order()
    version_alone.previous = None
    var orders = List[UpdateOrder]()
    orders.append(release_alone^)
    orders.append(version_alone^)
    for i in range(len(orders)):
        var err = run_error(rig.runner(), orders[i])
        assert_equal(err.kind, RunError.BAD_ORDER)
        assert_equal(String(err), "the order is not valid: the previous release or version alone")
        assert_false(Bool(lstat(rig.store().params_path())))
        assert_true(rig.store().load().kind == Loaded.ABSENT)
    assert_equal(len(rig.fake.events()), 0)

    check_finished(rig.runner().run(rig.order()), ok_finished())
    var rig2 = _rig("neither_previous")
    check_finished(rig2.runner().run(rig2.first_install()), ok_finished())


# Proves the same try of an update that ended is answered with its verdict and runs nothing, and the next try runs the update again
# in the next generation to its own verdict. Catches a new try answered with the old verdict (a first install that failed could
# then never be installed again), and a resend of the same try run twice.
def test_another_try_of_an_update_that_ended_runs_again() raises:
    var rig = _rig("try_again")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    var order = rig.order()
    order.order_try = Optional[UInt64](1)
    check_finished(rig.runner().run(order), failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    check_finished(rig.runner().run(order), failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    expect_steps(rig.fake, "prepare rollback")
    order.order_try = Optional[UInt64](2)
    check_finished(rig.runner().run(order), ok_finished())
    expect_steps(rig.fake, "prepare rollback prepare cutover verify cleanup")
    assert_equal(units_of(rig.fake.runs())[2], "updater-svc-prepare-2")


# Proves a first install that ended is not the update an order with a previous release asks for, though the service, the target and
# the tree are the same: the order runs again in the next generation. Catches a first install's verdict given for an update that
# has a release to go back to.
def test_an_order_with_a_previous_release_is_not_the_first_install_that_ended() raises:
    var rig = _rig("first_then_update")
    if rig.place_is_open():
        return
    check_finished(rig.runner().run(rig.first_install()), ok_finished())
    check_finished(rig.runner().run(rig.order()), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify cleanup prepare cutover verify cleanup")
    assert_equal(Int(rig.record().generation), 2)


# Proves the bound of a step is its own seconds, the ceiling for a `prepare` of 0, and none for a 0 of any other step. Catches a
# step with nothing left of its bound given one.
def test_a_bound_is_the_steps_own_the_ceiling_for_a_prepare_of_zero_and_none_otherwise() raises:
    var bounds = Rig.bounds()
    var own = bounds.bound(Step.PREPARE)
    assert_equal(Int(own.value().secs), 600)
    bounds.prepare_secs = 0
    var ceiling = bounds.bound(Step.PREPARE)
    assert_equal(Int(ceiling.value().secs), 3600)
    assert_false(ceiling.value().is_unbounded)
    bounds.cleanup_secs = 0
    assert_false(Bool(bounds.bound(Step.CLEANUP)))
    bounds.verify_secs = 0
    assert_false(Bool(bounds.bound(Step.VERIFY)))


comptime _AFTER_FORCE = '"updater.after_force" = true\n'


# Proves the update after a record that owes the hook the news of a force carries `updater.after_force` = true in the params file
# of every step, its hook having run each step to an exit pays the debt, and the update after it carries none. Catches the key
# left out, written on some steps and not others, or carried past the update whose hook read it.
def test_the_update_after_a_force_tells_the_hook_on_every_step() raises:
    var rig = _rig("after_force")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.order_try = Optional[UInt64](1)
    check_finished(rig.runner().run(order), ok_finished())
    var rec = rig.record()
    rec.after_force_untold = True
    rig.store().save(rec)
    rig.fake.clear()
    order.order_try = Optional[UInt64](2)
    check_finished(rig.runner().run(order), ok_finished())
    var runs = rig.fake.runs()
    assert_equal(len(runs), 4)
    for i in range(len(runs)):
        assert_true(_AFTER_FORCE in runs[i].params, "no key in the params of " + String(runs[i].step.name()))
    assert_false(rig.record().after_force_untold)

    rig.fake.clear()
    order.order_try = Optional[UInt64](3)
    check_finished(rig.runner().run(order), ok_finished())
    runs = rig.fake.runs()
    assert_equal(len(runs), 4)
    for i in range(len(runs)):
        assert_false("updater.after_force" in runs[i].params)


struct _SeeArgs(RunHook, Copyable, Movable):
    """Notes `<step>:<arguments, separated by a comma>` for each run."""

    var notes: Notes

    def __init__(out self, notes: Notes):
        self.notes = notes.copy()

    def on_run(self, call: StepCall, run: Int):
        var line = String(call.invocation.step.name()) + ":"
        for i in range(len(call.hook_args)):
            if i > 0:
                line += ","
            line += call.hook_args[i]
        self.notes.add(line)

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves the `rollback` that falls back to the previous release runs that release's own hook, program and leading arguments, when
# the order names it, though the new release's hook path is not in the old tree. Catches a fallback that runs the new release's
# program and arguments from the old release.
def test_the_rollback_fallback_runs_the_previous_releases_own_hook_when_the_order_names_it() raises:
    var rig = _rig("previous_hook")
    if rig.place_is_open():
        return
    unlink(join(rig.new_dir, "hook"))
    unlink(join(rig.old_dir, "hook"))
    put(rig.old_dir, "old-hook", "#!hook old\n")
    var order = rig.order()
    var args = List[String]()
    args.append("update-hook")
    order.hook_args = args^
    var previous_args = List[String]()
    previous_args.append("hook")
    previous_args.append("--old")
    order.previous_hook = Optional[PreviousHook](PreviousHook("old-hook", previous_args))
    var notes = Notes()
    var runner = rig.runner_hooked(_SeeArgs(notes))
    check_finished(runner.run(order), failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    assert_equal(strings_text(notes.lines()), "rollback:hook,--old")
    assert_equal(rig.fake.runs()[0].executable, join(rig.old_dir, "old-hook"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
