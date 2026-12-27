# =============================================================================
# test_runner_hook_args.mojo -- the hook command's leading arguments: the runner gives the order's `hook_args` to every step it
# launches.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/runner_hook_args.rs, every test of it. The Rust `rig.fake.on_run(..)` closure that
# records `(step, hook_args)` is a `RunHook` (`_Recording`) that notes each run as `<step>[<args, separated by a comma>]` on a
# `Notes` the test reads; the runner is the rig's with that hook hung on its launcher (`Rig.runner_hooked`), where Rust hangs it
# on the fake itself.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step

from hostkeeper_steps._sys import join, unlink
from hostkeeper_steps.fakes import Notes, Reply, RunHook
from hostkeeper_steps.launcher import StepCall
from hostkeeper_steps.order import PreviousHook
from hostkeeper_steps.rig import Rig, put, strings_text


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "rha_" + name)


def _args_text(args: List[String]) -> String:
    """`args`, separated by a comma."""
    var out = String()
    for i in range(len(args)):
        if i > 0:
            out += ","
        out += args[i]
    return out^


struct _Recording(RunHook, Copyable, Movable):
    """Notes each run as `<step>[<hook args>]`."""

    var notes: Notes

    def __init__(out self, notes: Notes):
        self.notes = notes.copy()

    def on_run(self, call: StepCall, run: Int):
        self.notes.add(String(call.invocation.step.name()) + "[" + _args_text(call.hook_args) + "]")

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves every step of an update reaches the launcher with the order's leading arguments: prepare, cutover, verify and cleanup
# each with `update-hook --fast`. Catches a step launched with the arguments of some steps only, or with none.
def test_every_step_is_launched_with_the_orders_hook_args() raises:
    var rig = _rig("steps")
    if rig.place_is_open():
        return
    var seen = Notes()
    var order = rig.order()
    order.hook_args.append("update-hook")
    order.hook_args.append("--fast")
    _ = rig.runner_hooked(_Recording(seen)).run(order)
    assert_equal(
        strings_text(seen.lines()),
        "prepare[update-hook,--fast]|cutover[update-hook,--fast]|verify[update-hook,--fast]|cleanup[update-hook,--fast]",
    )


# Proves an order with no leading arguments launches every step with none. Catches an argument invented for a hook whose order
# gave none.
def test_an_order_without_hook_args_launches_steps_with_none() raises:
    var rig = _rig("none")
    if rig.place_is_open():
        return
    var seen = Notes()
    _ = rig.runner_hooked(_Recording(seen)).run(rig.order())
    assert_equal(strings_text(seen.lines()), "prepare[]|cutover[]|verify[]|cleanup[]")


# Proves the `rollback` that falls back to the previous release's hook (the new one cannot start), for an order that names no
# `previous_hook`, is given the order's leading arguments and runs the previous release's `hook`. Catches a fallback that drops
# the arguments or runs the new release's hook path from the wrong tree.
def test_the_rollback_fallback_to_the_previous_release_keeps_the_hook_args() raises:
    var rig = _rig("fallback")
    if rig.place_is_open():
        return
    unlink(join(rig.new_dir, "hook"))
    var seen = Notes()
    var order = rig.order()
    order.hook_args.append("update-hook")
    _ = rig.runner_hooked(_Recording(seen)).run(order)
    assert_equal(strings_text(seen.lines()), "rollback[update-hook]")
    var runs = rig.fake.runs()
    assert_equal(runs[0].executable, join(rig.old_dir, "hook"))


# Proves the `rollback` that falls back to the previous release runs that release's own hook, program and leading arguments,
# when the order names it (`previous_hook`): the new release's hook path need not exist in the old tree. Catches a fallback that
# runs the new hook's path and arguments in the old tree.
def test_the_rollback_fallback_runs_the_previous_releases_own_hook_when_the_order_names_it() raises:
    var rig = _rig("previous_hook")
    if rig.place_is_open():
        return
    unlink(join(rig.new_dir, "hook"))
    unlink(join(rig.old_dir, "hook"))
    put(rig.old_dir, "old-hook", "#!hook old\n")
    var seen = Notes()
    var order = rig.order()
    order.hook_args.append("update-hook")
    var old_args = List[String]()
    old_args.append("hook")
    old_args.append("--old")
    order.previous_hook = Optional[PreviousHook](PreviousHook("old-hook", old_args))
    _ = rig.runner_hooked(_Recording(seen)).run(order)
    assert_equal(strings_text(seen.lines()), "rollback[hook,--old]")
    var runs = rig.fake.runs()
    assert_equal(len(runs), 1)
    assert_true(runs[0].executable == join(rig.old_dir, "old-hook"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
