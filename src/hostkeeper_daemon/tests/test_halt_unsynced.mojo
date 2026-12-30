# =============================================================================
# test_halt_unsynced.mojo -- a held halt generation that is removed but whose directory cannot be flushed afterwards is an error.
# =============================================================================
#
# The port of the part of crates/hostkeeper-daemon/tests/halt.rs that `remove` ends with: the directory fsync after the unlink, whose
# failure is `HaltError::Io` (a_held_halt_is_read_as_written_or_absent_and_removed covers the unlink's own failure; test_halt.mojo
# ports it).
#
# Not in the Rust: the Rust test has no case for the directory fsync of `remove`. This one makes it fail the way a host can: the
# service's directory is made mode 0300 (write and search, no read), so the unlink of the file is allowed and opening the directory
# to flush it is not. No test here needs root: root would be allowed to open the directory.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps._sys import IoError, chmod, lstat

from hostkeeper_daemon.halt import HELD_HALT_FILE, HaltError, HaltStore
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon_health.testing_scratch import Scratch


def _remove_error(store: HaltStore, service: ServiceName) -> Optional[HaltError]:
    """The error `store.remove(service)` raises, none when it removes."""
    try:
        store.remove(service)
    except e:
        return Optional[HaltError](e.copy())
    return None


# Proves a halt whose file is unlinked but whose directory cannot be opened to be flushed is reported, not taken as lifted
# durably: the error is the `Io` kind, names the service and the operating system's permission refusal, and the file is gone all
# the same (the unlink happened). Catches a lift that is reported as done when its removal was never made durable, or an error
# of the directory flush that is dropped.
def test_a_removal_whose_directory_cannot_be_flushed_is_an_error() raises:
    var scratch = Scratch.new("halt_unsynced")
    var state = scratch.join("state")
    var store = HaltStore(state)
    var web = name("web")
    store.raise_to(web, 3)
    var dir = state + "/web"
    chmod(dir, 0o300)
    var error = _remove_error(store, web)
    chmod(dir, 0o700)
    assert_true(Bool(error), "the directory flush fails")
    assert_equal(error.value().kind, HaltError.IO)
    assert_equal(error.value().service, "web")
    assert_equal(error.value().source.kind, IoError.PERMISSION_DENIED)
    assert_true(
        String(error.value()).startswith("the held halt generation of web cannot be read or written: "), String(error.value())
    )
    assert_false(Bool(lstat(dir + "/" + HELD_HALT_FILE)), "the file is unlinked")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
