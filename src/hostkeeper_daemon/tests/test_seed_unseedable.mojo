# =============================================================================
# test_seed_unseedable.mojo -- the start that cannot make `current` start a binary, because of what lies where the seed writes:
# a file where a directory belongs, a directory where the link belongs, a version that is a link. Each stops the seed with an
# error that names the path, and writes no `current`.
# =============================================================================
#
# The port of the failure arms of crates/hostkeeper-daemon/src/seed.rs (`SeedError::Io` for the state directory of the service,
# the binary directory, `current` and the switch). The Rust tests of crates/hostkeeper-daemon/tests/seed.rs reach the lock, the
# missing binary and the `previous` that names this version (test_seed.mojo); these four are the Mojo package's own behaviour
# tests of the other arms, over `seed` itself.
#
# Not ported: none. Deviation: `seed` is called directly (no packaged start, no exec), since the arms are the seed's.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.seed import SeedError, seed
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.settings import EXIT_FAILED
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_steps._sys import chmod, join, lstat, mkdir_p, symlink, write_atomic, write_private

comptime VERSION = "1.0.0"


# The error `seed` stops with; the test fails when it does not stop.
def _failed(state: String, binary: String) raises -> SeedError:
    try:
        _ = seed(state, binary, VERSION)
    except e:
        return e.copy()
    raise Error("the seed did not fail")


# Whether something is at `path`, as Rust's `Path::exists` answers: a path below a file (not a directory) is not there.
def _exists(path: String) -> Bool:
    try:
        return Bool(lstat(path))
    except:
        return False


# A scratch host: its state directory (not made) and the executable binary the package installed.
def _binary(scratch: Scratch) raises -> String:
    write_atomic(scratch.path, "hostkeeper", String("the installed binary").as_bytes())
    var binary = scratch.join("hostkeeper")
    chmod(binary, 0o755)
    return binary^


# Proves a state directory of the service `hostkeeper` that is a file stops the seed: the seed names that path, says it is not a
# directory, ends with the failed status, and has made no `current`. Catches a seed that treats the unreadable `current` as absent
# and goes on to write below a file, or one that fails without naming where.
def test_a_file_where_the_service_directory_belongs_stops_the_seed_naming_it() raises:
    var scratch = Scratch.new("seed-service-file")
    var binary = _binary(scratch)
    var state = scratch.join("state")
    mkdir_p(state)
    var service = join(state, "hostkeeper")
    write_private(service, String("in the way").as_bytes())

    var error = _failed(state, binary)
    assert_equal(error.kind, SeedError.IO)
    assert_equal(error.path, service)
    assert_equal(String(error), service + ": " + service + " is not a directory")
    assert_equal(error.exit_code(), EXIT_FAILED)
    assert_false(_exists(binary_dir(state)))
    assert_true(scratch.path.byte_length() > 0)


# Proves a binary directory that is a file stops the seed after the service directory was made: the error names the binary
# directory and says it is not a directory. Catches a seed that goes on to stage into a path below a file.
def test_a_file_where_the_binary_directory_belongs_stops_the_seed_naming_it() raises:
    var scratch = Scratch.new("seed-bin-file")
    var binary = _binary(scratch)
    var state = scratch.join("state")
    var dir = binary_dir(state)
    mkdir_p(join(state, "hostkeeper"))
    write_private(dir, String("in the way").as_bytes())

    var error = _failed(state, binary)
    assert_equal(error.kind, SeedError.IO)
    assert_equal(error.path, dir)
    assert_equal(String(error), dir + ": " + dir + " is not a directory")
    assert_equal(error.exit_code(), EXIT_FAILED)
    assert_true(scratch.path.byte_length() > 0)


comptime _UNLINK_OF_A_DIRECTORY: Int = 1 if CompilationTarget.is_macos() else 21
"""What unlinking a directory fails with: `EPERM` on a Mac, `EISDIR` on Linux."""


# Proves a `current` that is a directory (it starts nothing, and cannot be unlinked) stops the seed: the error names `current` and
# carries the operating system's "is a directory" status (21; a Mac says 1); the directory is left as it was. Catches a seed that ignores the
# failed removal and stages a version beside a `current` it never moved.
def test_a_directory_where_current_belongs_stops_the_seed_naming_it() raises:
    var scratch = Scratch.new("seed-current-dir")
    var binary = _binary(scratch)
    var state = scratch.join("state")
    var current = join(binary_dir(state), "current")
    mkdir_p(current)

    var error = _failed(state, binary)
    assert_equal(error.kind, SeedError.IO)
    assert_equal(error.path, current)
    assert_equal(error.source.errno, _UNLINK_OF_A_DIRECTORY)
    assert_equal(error.exit_code(), EXIT_FAILED)
    var kept = lstat(current)
    assert_true(Bool(kept), msg="the directory is still there")
    assert_true(scratch.path.byte_length() > 0)


# Proves a version that is a link to an executable file (which starts, so the seed does not stage over it) is refused by the switch:
# the error names `current`, says the version is not an executable file, and no `current` is made. Catches a seed that points
# `current` at a link a later update would move under it, or one that reports the seed done when the switch failed.
def test_a_version_that_is_a_link_is_refused_by_the_switch() raises:
    var scratch = Scratch.new("seed-version-link")
    var binary = _binary(scratch)
    var state = scratch.join("state")
    var dir = binary_dir(state)
    mkdir_p(join(dir, "versions"))
    symlink(binary, join(join(dir, "versions"), VERSION))

    var error = _failed(state, binary)
    assert_equal(error.kind, SeedError.IO)
    assert_equal(error.path, join(dir, "current"))
    assert_equal(String(error), join(dir, "current") + ": versions/" + VERSION + " is not an executable file")
    assert_equal(error.exit_code(), EXIT_FAILED)
    assert_false(Bool(lstat(join(dir, "current"))))
    assert_true(scratch.path.byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
