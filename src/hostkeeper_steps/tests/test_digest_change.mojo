# =============================================================================
# test_digest_change.mojo -- a step record written before the tree digest took its package format (kind, name, mode, size and
# bytes; no owner) names a digest no tree has any more. No release of hostkeeper wrote such a record; what the runner does with
# one is held here, so that the change cannot make a step run from a record it does not match.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/digest_change.rs: its one test is here. The Rust test sets the member of the parsed
# record and writes it back; here the digest the record holds is replaced in the file's text (`"artifact_digest": "<digest>"`,
# the layout the store writes).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_not_equal, assert_true

from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps.order import RunError
from hostkeeper_steps.record import RECORD_FILE
from hostkeeper_steps.rig import Rig, check_finished, put, run_error

# The digest the earlier format gave a tree: any digest the current format does not give it.
comptime EARLIER = "5d1b4e4f2a0c9f39b1e3c7a0d8f6e2b4a9c3d5e7f1a2b3c4d5e6f7a8b9c0d1e2"


def _age(rig: Rig) raises:
    """Writes `EARLIER` as the record's artifact digest."""
    var path = join(rig.state, String(RECORD_FILE))
    var text = read_text(path)
    var held = rig.record().artifact_digest
    assert_not_equal(held, String(EARLIER))
    var was = '"artifact_digest": "' + held + '"'
    assert_true(was in text, "the record writes its digest as a member")
    put(rig.state, String(RECORD_FILE), text.replace(was, '"artifact_digest": "' + String(EARLIER) + '"'))
    assert_equal(rig.record().artifact_digest, String(EARLIER))


# Proves a record of the earlier digest is another update: an unfinished one is not resumed or overwritten for an order whose tree
# now has another digest (the order is `Busy`, no step runs and the record stays), and after a verdict such a record is a finished
# update of another release, so the same order runs as a new update. Catches an unfinished record of the earlier digest being
# resumed, or overwritten.
def test_a_record_of_the_earlier_digest_is_another_update() raises:
    var rig = Rig.new(test_tmpdir(), "dc_unfinished")
    if rig.place_is_open():
        return
    rig.fake.lose(2)
    _ = run_error(rig.runner(), rig.order())
    _age(rig)
    var kept = read_text(join(rig.state, String(RECORD_FILE)))
    var runs = len(rig.fake.runs())
    var err = run_error(rig.runner(), rig.order())
    assert_equal(err.kind, RunError.BUSY)
    assert_equal(len(rig.fake.runs()), runs)
    assert_equal(read_text(join(rig.state, String(RECORD_FILE))), kept)

    var rig2 = Rig.new(test_tmpdir(), "dc_finished")
    var first = rig2.runner().run(rig2.order())
    _age(rig2)
    var before = len(rig2.fake.runs())
    check_finished(rig2.runner().run(rig2.order()), first)
    assert_true(len(rig2.fake.runs()) > before, "the order ran again as a new update")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
