# =============================================================================
# test_testing_archive_misuse.mojo -- the failures of the archive tests' helpers when a test misuses them: the text each gives.
# =============================================================================
#
# The Rust crates/hostkeeper-daemon/tests/archive_units.rs has helpers that panic (`expect`, `panic!`, `assert_eq!`) when a test
# gives them what they do not expect; the port's `testing_archive` raises an error with the text the Rust panic prints. The module
# is library code of the package and counts for its coverage, so each of these failure paths is run by a test that misuses the
# helper and asserts the text it gives.
#
# Not ported: none (nothing here is a port of a Rust test).
#
# Deviations from the Rust: none beyond those of testing_archive.mojo.
# =============================================================================

from json import parse_json_value
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_steps._sys import mkdir_p, read_text
from hostkeeper_steps.record import Activated
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.own_package_rules import OwnActivate
from hostkeeper_daemon.testing_archive import deferred, expect_ended, link_of, paths_text
from hostkeeper_daemon.testing_native import NativeRig


# The text of the error `deferred(ended)` raises; a call that does not raise is an error of the test.
def _deferred_error(ended: Optional[OwnActivate]) raises -> String:
    try:
        _ = deferred(ended)
    except e:
        return String(e)
    raise Error("deferred did not raise")


# The text of the error `expect_ended(ended, want)` raises; a call that does not raise is an error of the test.
def _expect_error(ended: Optional[OwnActivate], want: OwnActivate) raises -> String:
    try:
        expect_ended(ended, want)
    except e:
        return String(e)
    raise Error("expect_ended did not raise")


# Proves `paths_text` of a host whose `placed.json` has no `paths` raises an error that says so and carries the record as the JSON
# writes it. Catches a missing key read as an empty table, which would let a test pass for a record the archive never wrote.
def test_paths_text_of_a_record_with_no_paths_says_so() raises:
    var nr = NativeRig.new("archive-misuse-paths")
    mkdir_p(nr.rig.state)
    nr.rig.save_placed(PlacedRecord())
    var written = parse_json_value(read_text(nr.rig.placed_record_path())).serialize()
    var raised = False
    try:
        _ = paths_text(nr.rig)
    except e:
        raised = True
        assert_equal(String(e), "placed.json has no paths: " + written)
    assert_true(raised, "paths_text raises")


# Proves `link_of` of a path with no link there answers none, not an error. Catches a missing link taken for a link to nothing.
def test_link_of_a_path_with_no_link_is_none() raises:
    var nr = NativeRig.new("archive-misuse-link")
    assert_false(Bool(link_of(nr.rig, "/units/nothing.service")))


# Proves `deferred` of no `activate` raises "not deferred: nothing waited", and of one that ended raises "not deferred: " with the
# end as the value writes it. Catches a test that takes an activate that did not wait for one that did.
def test_deferred_names_what_it_found_when_it_is_not_deferred() raises:
    assert_equal(_deferred_error(Optional[OwnActivate]()), "not deferred: nothing waited")
    var ended = OwnActivate.ended(Activated.succeeded(Optional[String]()))
    assert_equal(_deferred_error(Optional[OwnActivate](ended.copy())), "not deferred: Ended(Succeeded { reason: None })")


# Proves `expect_ended` of no `activate` raises that it did not run and names what was wanted, and of one that ended another way
# raises with both. Catches a test that takes an activate that ended otherwise for the one it wanted.
def test_expect_ended_names_both_when_the_end_is_not_the_one_wanted() raises:
    var want = OwnActivate.ended(Activated.succeeded(Optional[String]()))
    assert_equal(
        _expect_error(Optional[OwnActivate](), want),
        "the activate did not run; wanted Ended(Succeeded { reason: None })",
    )
    var other = OwnActivate.deferred("busy", "dpkg is locked")
    assert_equal(
        _expect_error(Optional[OwnActivate](other^), want),
        "the activate ended Deferred { reason: \"busy\", detail: \"dpkg is locked\" }; wanted Ended(Succeeded { reason: None })",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
