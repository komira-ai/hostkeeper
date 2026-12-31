# =============================================================================
# test_verbs_clear_halt_faults.mojo -- `clear_halt` and the heartbeat's halt generations where the held-halt file cannot be read or
# removed, and the names `Heard` writes.
# =============================================================================
#
# The Rust crates/hostkeeper-daemon/tests/clear_halt.rs holds the lift, the held generation and the garbage file of a `clear_halt`
# order (test_clear_halt.mojo, test_heard_halt.mojo); its `Heard` is `#[derive(Debug)]`, which the port writes by hand
# (`Heard.write_to`), and it has no test for a held-halt file that is readable and cannot be removed, or one that cannot be read
# while a reply is judged. These tests are written for the Mojo port (the coverage gate of the package).
#
# Not ported: none (nothing here is a port of a Rust test).
#
# Deviations from the Rust: a file that cannot be removed is a file in a service's state directory whose owner has taken the write
# bit from the directory (mode 0500), which a test that is not root cannot unlink from; the test restores the mode (0700) before
# it asserts, so that its scratch directory goes. Each test needs a user that is not root, as every test of the package does.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, join, read_text, write_private

from hostkeeper_daemon.halt import HELD_HALT_FILE, HaltStore
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Refused
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.verbs_clear_halt import Heard

comptime _TEXT = "the held halt generation of web cannot be read or written: "
"""What the detail of a refusal of the held-halt file starts with."""


# Proves each answer of a reply's halt generation is written as Rust's `Debug` writes it. Catches a name that is another answer's,
# which the heartbeat loop's log would say.
def test_each_answer_of_a_heard_generation_is_written_by_its_name() raises:
    assert_equal(String(Heard.UNCHANGED), "Unchanged")
    assert_equal(String(Heard.HELD), "Held")
    assert_equal(String(Heard.LIFTED), "Lifted")
    assert_equal(String(Heard.REMOVED), "Removed")
    assert_equal(String(Heard.BUSY), "Busy")


# Proves a held-halt file that cannot be read (it holds no number) while a reply is judged changes nothing and is no error: the
# answer is `Unchanged` and the file is as it was. Catches a file that cannot be read taken for no file, which would be removed, or
# for a generation.
def test_a_held_halt_file_that_cannot_be_read_leaves_the_file_as_it_is() raises:
    var farm = StdHost.new("clear-halt-garbage-heard")
    var daemon = farm.daemon()
    HaltStore(farm.state).raise_to(name("web"), 3)
    var file = join(join(farm.state, "web"), String(HELD_HALT_FILE))
    write_private(file, "garbage\n".as_bytes())
    assert_equal(daemon.heard_halt(name("web"), Optional[UInt64](), 9), Heard.UNCHANGED)
    assert_equal(read_text(file), "garbage\n")
    _ = farm^


# Proves a held-halt file of no halt that cannot be removed (its directory is closed to writing) is the refusal `store_failed`
# whose detail starts with the store's text, and the file is still there. Catches a file that stays for good without a word.
def test_a_held_halt_file_of_no_halt_that_cannot_be_removed_is_a_store_failure() raises:
    var farm = StdHost.new("clear-halt-remove-heard")
    var daemon = farm.daemon()
    HaltStore(farm.state).raise_to(name("web"), 3)
    var dir = join(farm.state, "web")
    chmod(dir, 0o500)
    var refusal = Optional[Refused]()
    try:
        _ = daemon.heard_halt(name("web"), Optional[UInt64](), 9)
    except refused:
        refusal = Optional[Refused](refused.copy())
    chmod(dir, 0o700)
    assert_true(Bool(refusal), "the removal is refused")
    assert_equal(refusal.value().refusal, Refusal.STORE_FAILED)
    assert_true(refusal.value().detail.startswith(_TEXT), refusal.value().detail)
    assert_true(refusal.value().detail.byte_length() > String(_TEXT).byte_length(), "the reason is named")
    assert_equal(read_text(join(dir, String(HELD_HALT_FILE))), "3\n")
    _ = farm^


# Proves a `clear_halt` of a service that holds no halt, under a held-halt file that cannot be removed, is the refusal `store_failed`
# whose detail starts with the store's text, and the file is still there. Catches a lift that answers lifted over a file that
# stays, which a later halt would be held under.
def test_a_lift_whose_held_halt_file_cannot_be_removed_is_a_store_failure() raises:
    var farm = StdHost.new("clear-halt-remove-lift")
    var daemon = farm.daemon()
    HaltStore(farm.state).raise_to(name("web"), 3)
    var dir = join(farm.state, "web")
    chmod(dir, 0o500)
    var refusal = Optional[Refused]()
    try:
        _ = daemon.clear_halt(name("web"), 5)
    except refused:
        refusal = Optional[Refused](refused.copy())
    chmod(dir, 0o700)
    assert_true(Bool(refusal), "the removal is refused")
    assert_equal(refusal.value().refusal, Refusal.STORE_FAILED)
    assert_true(refusal.value().detail.startswith(_TEXT), refusal.value().detail)
    assert_true(refusal.value().detail.byte_length() > String(_TEXT).byte_length(), "the reason is named")
    assert_equal(read_text(join(dir, String(HELD_HALT_FILE))), "3\n")
    _ = farm^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
