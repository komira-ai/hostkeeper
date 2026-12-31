# =============================================================================
# test_runner_names.mojo -- the names an order carries, as the runner reads them.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/runner_names.rs, every test of it. A service name outside the rule of design 11.8 or
# too long for the units its steps run in is refused before anything runs, and one inside it carries into the unit names. The
# previous release and the previous version go together: an order with one alone is refused before anything is written.
#
# New in the Mojo port: the directory whose name is not UTF-8 is made through a `String` of the raw bytes (`_odd_dir`), which
# `Staged.seal` and the runner read as the Rust does an `OsStr`.
# =============================================================================

from runtime_paths import test_tmpdir
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, VerdictKind

from hostkeeper_steps._sys import join, lstat, mkdir
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.fakes import FAIL
from hostkeeper_steps.order import RunError, UpdateOrder
from hostkeeper_steps.record import Loaded
from hostkeeper_steps.rig import Rig, check_finished, ok_finished, repeat, run_error, say


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "rnm_" + name)


def _odd_dir(rig: Rig) raises -> Staged:
    """A sealed directory of the rig whose name is the one byte 0xff, which is not UTF-8."""
    var raw: List[UInt8] = [UInt8(0xFF)]
    var name = String(unsafe_from_utf8=Span(raw))
    var path = join(rig.root, name)
    mkdir(path)
    return Staged.seal(path)


# Proves a service name outside the rule (empty, white space, a `/`, a non-ASCII letter, a leading `-` or `.`, a `+`, 256 bytes)
# is a bad order, refused before anything runs. Catches an order whose names could reach a unit name or a path unchecked.
def test_an_order_with_unusable_names_is_refused() raises:
    var rig = _rig("bad_order")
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
        assert_equal(err.kind, RunError.BAD_ORDER, names[i])
        assert_true("not valid" in String(err))
    assert_equal(len(rig.fake.events()), 0)


# Proves a release path that is not UTF-8 is a bad order before anything runs: an order whose `staged`, or whose `previous`, is
# such a path. Catches a release path that is not UTF-8 reaching the params file and the artifact argument, which must be the same
# string.
def test_an_order_with_a_release_path_that_is_not_utf8_is_refused() raises:
    comptime if CompilationTarget.is_macos():
        # A Mac's file system (APFS) refuses a name that is not UTF-8, so no such directory can be made there.
        print("skipped: a Mac cannot make a directory whose name is not UTF-8")
        return
    var rig = _rig("bad_path")
    if rig.place_is_open():
        return
    var odd = _odd_dir(rig)
    var staged = rig.order()
    staged.staged = odd.copy()
    assert_equal(run_error(rig.runner(), staged).kind, RunError.BAD_ORDER)
    var previous = rig.order()
    previous.previous = Optional[Staged](odd^)
    assert_equal(run_error(rig.runner(), previous).kind, RunError.BAD_ORDER)
    assert_equal(len(rig.fake.events()), 0)


# Proves a service name that keeps its rule but is too long for the units its steps run in (`updater-<service>-<step>-
# <generation>.service` is at most 255 bytes for the longest step, `rollback`, and the largest generation) is
# `UnitNameTooLong` before anything runs, with its text: 209 bytes run and 210 bytes, or 255, do not. Catches a length bound that
# lets a unit name pass 255 bytes.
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


# Proves a service name with `-`, `_` or `.` is accepted and carries into the unit names. Catches a name of the rule of design
# 11.8 being refused.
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


# Proves the longest step unit of the longest service name fits: a 209-byte service whose update starts at the largest generation
# (its record's generation one below it) and whose `verify` fails runs `rollback`, the longest step name, in
# `updater-<service>-rollback-18446744073709551615`, whose unit with `.service` is exactly 255 bytes. Catches a length bound that
# holds only for a short generation.
def test_the_longest_step_unit_of_the_longest_service_name_fits() raises:
    var rig = _rig("longest_unit")
    if rig.place_is_open():
        return
    var service = repeat("a", 209)
    var order = rig.order()
    order.service = service.copy()
    check_finished(rig.runner().run(order), ok_finished())
    var record = rig.record()
    record.generation = ~UInt64(0) - 1
    rig.store().save(record)
    rig.fake.clear()
    say(rig.fake, Step.VERIFY, FAIL())
    order.target_version = "3.0.0"
    _ = rig.runner().run(order)
    var rollback = String()
    var found = False
    var runs = rig.fake.runs()
    for i in range(len(runs)):
        if runs[i].step == Step.ROLLBACK:
            rollback = runs[i].unit.copy()
            found = True
            break
    assert_true(found, "a failed verify runs rollback")
    assert_equal(rollback, "updater-" + service + "-rollback-18446744073709551615")
    assert_equal((rollback + ".service").byte_length(), 255)


# Proves an order with only one of the previous release and the previous version is `BadOrder`, naming the pair, and no params
# file, no step record and no step comes of it: the params file it would write holds one key of the pair, which `Params.parse`
# refuses, so every step would fail on it. Catches half of a pair written to the params file.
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
        assert_equal(err.text, "the previous release or version alone")
        assert_equal(String(err), "the order is not valid: the previous release or version alone")
        assert_false(Bool(lstat(rig.store().params_path())))
        assert_true(rig.store().load().kind == Loaded.ABSENT)
    assert_equal(len(rig.fake.events()), 0)


# Proves the pair check lets through the two orders it must: an update with both and a first install with neither run to
# success. Catches the pair check refusing either.
def test_an_update_with_both_and_a_first_install_with_neither_run() raises:
    var rig = _rig("previous_both")
    if rig.place_is_open():
        return
    var finished = rig.runner().run(rig.order())
    assert_true(finished.verdict.kind == VerdictKind.SUCCEEDED)

    var rig2 = _rig("previous_neither")
    var first = rig2.order()
    first.previous = None
    first.previous_version = None
    var finished2 = rig2.runner().run(first)
    assert_true(finished2.verdict.kind == VerdictKind.SUCCEEDED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
