# =============================================================================
# test_ports_seam.mojo -- the test seam on the step record stores (`StoreSeam`): a watching seam leaves another service's store
# alone, and the file change of `on_made` opens up the directory of a plain file, or reports a failure and goes on.
# =============================================================================
#
# Not a port of a Rust test: the Rust seam is a closure the self-update tests give (tests/selfupdate*.rs), and the cases here are the
# ones those tests never take: the Mojo seam is data with a `kind`, and each of its arms is a line the package's gate measures.
# `FileChange` of a failing path writes its failure to standard error and changes nothing (the Rust closure `expect`s); these tests
# do not read standard error, they assert that the store comes back as it was made and that no file appears.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, lstat, mkdir, mkdir_p, read_text, symlink
from hostkeeper_steps.record import State
from hostkeeper_steps.record_store import CrashGate, RecordStore

from hostkeeper_daemon.ports import FileChange, StoreSeam
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon.testing_selfupdate import record_of


# Proves a seam that watches one service puts its gate on that service's store alone: a record written through the store made for
# another service never reaches the gate, one written through the watched service's store does, once. Catches a watching seam that
# gates every store, which would count (or stop) the writes of services nobody watches.
def test_a_watching_seam_leaves_the_store_of_another_service_alone() raises:
    var scratch = Scratch.new("ports-seam-watching")
    mkdir_p(scratch.join("alpha"))
    mkdir_p(scratch.join("beta"))
    var gate = CrashGate.never()
    var seam = StoreSeam.watching(name("alpha"), gate.copy())
    var other = seam.apply(name("beta"), RecordStore(scratch.join("beta")))
    other.save(record_of("beta", State.pending()))
    assert_equal(gate.calls(), 0, "the store of beta is not watched")
    var watched = seam.apply(name("alpha"), RecordStore(scratch.join("alpha")))
    watched.save(record_of("alpha", State.pending()))
    assert_equal(gate.before_writes(), 1, "the store of alpha is watched")
    _ = scratch^


# Proves the change of `on_made` made at the first store of the service writes a file that sits outside a version's `tree/` and
# opens up the directory that holds it first: a directory closed to its owner (0500) is writable afterwards, and the file holds the
# text. Catches a change that does not open up the directory it writes in, which a closed sealed version would refuse.
def test_a_change_to_a_file_beside_a_closed_directory_opens_the_directory_up() raises:
    var scratch = Scratch.new("ports-seam-open-up")
    var closed = scratch.join("version")
    mkdir_p(scratch.join("alpha"))
    mkdir(closed)
    chmod(closed, 0o500)
    var target = closed + "/changed"
    var seam = StoreSeam.on_made("alpha", 1, FileChange(target, String("new text"), True))
    var made = seam.apply(name("alpha"), RecordStore(scratch.join("alpha")))
    assert_equal(made.dir(), scratch.join("alpha"))
    assert_equal(read_text(target), String("new text"))
    assert_equal(Int(lstat(closed).value().mode) & 0o700, 0o700, "the directory is open to its owner")
    # The second store made for the service changes nothing more.
    var again = seam.apply(name("alpha"), RecordStore(scratch.join("alpha")))
    assert_equal(again.dir(), scratch.join("alpha"))
    _ = scratch^


# Proves a change whose path cannot be reached (a link that leads to itself stands in the way) is reported and goes no further: the
# store is still made, and no file appears. Catches a seam that raises, or that ends the daemon, when the file a test names cannot be
# changed.
def test_a_change_whose_path_cannot_be_reached_leaves_the_store_as_it_was_made() raises:
    var scratch = Scratch.new("ports-seam-unreachable")
    mkdir_p(scratch.join("alpha"))
    symlink(String("loop"), scratch.join("loop"))
    var seam = StoreSeam.on_made("alpha", 1, FileChange(scratch.join("loop/inside/file"), String("x"), True))
    var made = seam.apply(name("alpha"), RecordStore(scratch.join("alpha")))
    assert_equal(made.dir(), scratch.join("alpha"))
    assert_false(Bool(lstat(scratch.join("alpha/file"))), "nothing was written beside the store")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
