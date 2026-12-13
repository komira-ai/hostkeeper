# =============================================================================
# hello tests: komira's conformance harness against hello's update hook.
# =============================================================================
#
# The harness of `hostkeeper_hook.conformance` drives hello's hook through the
# updater's table on fake units and a fake server (hello/fakes.mojo), in this
# process: every step twice (idempotence), every step killed at each of its
# kill points and run again (crash and resume), success and each fault hello
# can be made to show at each step, a params file with a reserved key hello
# does not know, and each step against a record another step holds. Both as an
# update (slot `a` serving) and as a first install (nothing serving).
#
# Every test works in a folder of its own under the run's scratch directory.
# =============================================================================

from runtime_paths import test_tmpdir
from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook.conformance import (
    Conformance,
    HookCommand,
    Summary,
    check,
)

from hello.fakes import PROGRAM, HelloFake, HelloRunner


def _scratch(name: String) raises -> String:
    var path = test_tmpdir() + "/" + name
    makedirs(path, exist_ok=True)
    return path^


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += items[i]
    return out^


def _hook() -> HookCommand:
    return HookCommand(String(PROGRAM)).with_hook_args(["update-hook"])


def test_an_update_passes_every_check() raises:
    var base = _scratch("update")
    var summary: Summary
    try:
        summary = check(_hook(), HelloFake(False), HelloRunner(), base)
    except e:
        raise Error("hello's hook broke the contract: " + String(e))
    assert_true(summary.kill_points > 0)
    assert_equal(
        _joined(summary.scenarios),
        "none|prepare=Fail|cutover=Fail|verify=Fail|verify=Defer"
        "|cutover=Fail,rollback=Fail|verify=Fail,rollback=Fail",
    )
    assert_equal(
        _joined(summary.skipped),
        "prepare=Defer|prepare=Halt|cutover=Defer|cutover=Halt|verify=Halt"
        "|cleanup=Fail|cleanup=Defer|cleanup=Halt|cutover=Fail,rollback=Defer",
    )


def test_a_first_install_passes_every_check() raises:
    var harness = Conformance[HelloFake, HelloRunner](
        _hook(), HelloFake(True), HelloRunner(), _scratch("first-install")
    ).with_first_install()
    var summary: Summary
    try:
        summary = harness.check_all()
    except e:
        raise Error("hello's hook broke the contract: " + String(e))
    assert_true(summary.kill_points > 0)
    assert_equal(
        _joined(summary.scenarios),
        "none|prepare=Fail|cutover=Fail|verify=Fail|verify=Defer",
    )
    assert_equal(
        _joined(summary.skipped),
        "prepare=Defer|prepare=Halt|cutover=Defer|cutover=Halt|verify=Halt"
        "|cleanup=Fail|cleanup=Defer|cleanup=Halt|cutover=Fail,rollback=Fail"
        "|cutover=Fail,rollback=Defer|verify=Fail,rollback=Fail",
    )


def test_the_step_first_without_update_hook_passes_too() raises:
    # The launcher of a package may run `<hook> <step> ...`.
    var hook = HookCommand(String(PROGRAM)).with_hook_args(List[String]())
    var base = _scratch("step-first")
    try:
        _ = check(hook^, HelloFake(False), HelloRunner(), base)
    except e:
        raise Error("hello's hook broke the contract: " + String(e))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
