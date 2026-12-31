# =============================================================================
# test_repository_shared_applied.mojo -- the text of how applying a set of repositories ended (`Applied`), which the tests of the
# push print in their messages.
# =============================================================================
#
# The port of the `Debug` derive of `Applied` of crates/hostkeeper-daemon/src/repository_push.rs: `Adopted`, `Written`,
# `Refused("...")`, `Busy` and `Failed("...")`. The Rust has no test of the derive; the Mojo type writes the text by hand, so each
# variant is read here.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.repository_shared import Applied


# Proves each way a set can end writes as Rust's `Debug` does: the three that carry no text are their names, the two that carry a
# text show it as a quoted string with its quotes and newlines escaped; and two outcomes are equal only when their kind and text are.
# Catches an outcome that prints as another (a refused set read as written in a failing test's message) or one that loses its text.
def test_each_way_a_set_ends_writes_as_rusts_debug_does() raises:
    assert_equal(String(Applied.adopted()), "Adopted")
    assert_equal(String(Applied.written()), "Written")
    assert_equal(String(Applied.busy()), "Busy")
    assert_equal(String(Applied.refused("no keyring")), 'Refused("no keyring")')
    assert_equal(String(Applied.failed('a "b"\n')), 'Failed("a \\"b\\"\\n")')
    assert_true(Applied.refused("x") == Applied.refused("x"))
    assert_true(Applied.refused("x") != Applied.refused("y"))
    assert_true(Applied.refused("x") != Applied.failed("x"))
    assert_false(Applied.adopted() == Applied.written())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
