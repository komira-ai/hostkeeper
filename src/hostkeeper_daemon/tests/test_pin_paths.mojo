# =============================================================================
# test_pin_paths.mojo -- where a pin is, for the state directories a host can have, and how an absent pin is written.
# =============================================================================
#
# Not a port of a Rust test: crates/hostkeeper-daemon/src/pin.rs has no unit tests, and tests/pin.rs reaches `path` and `look` only
# through `hostkeeper pin` on one spelling of the state directory. The cases below assert what the Rust functions do for the same
# inputs: `path` is `state_dir.with_file_name("pins").join(service)`, which `Path::with_file_name` gives for a path with a
# trailing `/`, a name with no parent, a name directly under the root and the root itself; `look` reads through `File::open` and
# `read_to_end`.
# Not ported: nothing; test_pin.mojo ports all nine tests of tests/pin.rs.
#
# Not tested: a pin that opens and fails its read. No file a test owns fails a read, and a host file that does (one of the
# kernel's) is not one a unit test touches.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon.pin import Look, path
from hostkeeper_daemon.testing_assert import name


# Proves the path of a pin is `pins/<service>` beside the state directory, whatever the spelling of the state directory: a state
# directory written with a trailing `/` (or several) names the same pins directory as without; one directly under the root has the
# pins directory directly under the root; one that is a bare name has `pins` beside it as a relative path; the root itself has
# `/pins`.
# Catches a pin that is looked for under the state directory, or in a directory made of a trailing slash.
def test_the_pin_is_in_pins_beside_the_state_directory_however_it_is_spelled() raises:
    var web = name("web")
    assert_equal(path("/var/lib/updater/state", web), "/var/lib/updater/pins/web")
    assert_equal(path("/var/lib/updater/state/", web), "/var/lib/updater/pins/web")
    assert_equal(path("/var/lib/updater/state///", web), "/var/lib/updater/pins/web")
    assert_equal(path("/state", web), "/pins/web")
    assert_equal(path("/state/", web), "/pins/web")
    assert_equal(path("state", web), "pins/web")
    assert_equal(path("/", web), "/pins/web")
    assert_equal(path("//", web), "/pins/web")


# Proves an absent pin is written as the Rust `Debug` writes it: `Absent`.
# Catches a log or an alert that shows an absent pin as something else.
def test_an_absent_pin_is_written_as_absent() raises:
    assert_equal(String(Look.absent()), "Absent")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
