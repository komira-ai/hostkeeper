# =============================================================================
# test_testing_packages_pinned.mojo -- the fake package source's fetch by pin (`FakePackages.pinned`): what it serves, the failure
# a test sets, and the write that cannot be made.
# =============================================================================
#
# The port of the behaviour of `FakePackages` of crates/hostkeeper-daemon/src/testing.rs that a test of the daemon relies on. The
# Rust has no test of the fake itself; these are the tests of a harness double, each asserting what the double gives back.
#
# Not ported: `FakeNotifier` (test_testing_doubles.mojo and the notify tests call it). Deviations from the Rust: `FakePackages.new()`
# takes the root directory of the packages as text, and the scratch directory is the harness's `Scratch`.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_package.fakes import bytes_of, sha256_hex
from hostkeeper_proto.release import Location, Target
from hostkeeper_steps._sys import join, lstat, read_file, write_private
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon._sys import write_plain
from hostkeeper_daemon.packages import PackageError
from hostkeeper_daemon.testing_packages import FakePackages
from hostkeeper_daemon_health.testing_scratch import Scratch


def _entry(digest: String) -> Target:
    """An entry of a `macos-pkg` whose pin is `digest`."""
    return Target("macos-pkg", List[Location](), digest.copy(), UInt64(0), None, None, None, None)


def _one(a: String) -> List[String]:
    """The list of the one text `a`."""
    var out = List[String]()
    out.append(a.copy())
    return out^


def _two(a: String, b: String) -> List[String]:
    """The list of the texts `a` and `b`."""
    var out = _one(a)
    out.append(b.copy())
    return out^


def _failed(fake: FakePackages, service: String, digest: String) raises -> PackageError:
    """The error the fetch of the artifact of `service` pinned by `digest` raises; the test stops if it raises none."""
    var parsed = ServiceName.parse(service)
    try:
        _ = fake.pinned(parsed, _entry(digest))
    except e:
        return e.copy()
    raise Error("the fake served " + service + ":" + digest)


# Proves the fake serves the bytes it was given for a service and pin: they are written to a staging file named by the pin under the
# service's directory of the root, the ask and its entry are recorded, the file is gone when the answer is dropped, and the same
# pin for another service is `digest_mismatch` naming the pin. Catches a fetch that writes other bytes or to another path, loses
# the ask, leaves the file behind, or serves one service's artifact to another.
def test_the_fake_serves_the_bytes_of_its_pin_and_no_other_services() raises:
    var root = Scratch.new("fake-packages-serves")
    var bytes = bytes_of("the pkg")
    var digest = sha256_hex(bytes)
    var fake = FakePackages.new(root.path)
    fake.serves("web", "1.0.0", digest, bytes)
    var pinned = fake.pinned(ServiceName.parse("web"), _entry(digest))
    var staged = join(join(root.path, "web"), ".fetch-pinned-" + digest)
    assert_equal(pinned.path(), staged)
    assert_true(read_file(staged) == bytes, "the staged bytes are the bytes served")
    assert_equal(fake.fetched(), _one("web:" + digest))
    assert_equal(len(fake.entries()), 1)
    assert_equal(fake.entries()[0].digest, digest)
    _ = pinned^
    assert_false(Bool(lstat(staged)), "the staging file goes with the answer")
    var other = _failed(fake, "db", digest)
    assert_true(other.kind == PackageError.DIGEST_MISMATCH, String(other))
    assert_equal(String(other), "the package is not the digest the order names: no artifact of " + digest)
    assert_equal(fake.asked(), _two("web:" + digest, "db:" + digest))
    _ = root^


# Proves a failure a test sets for a service and pin wins over the bytes it serves, for that pin alone: the fetch raises the error
# it was given, and the same service at another pin is served. Catches a failure that is ignored, or that spreads to another pin.
def test_a_failure_set_for_a_pin_wins_over_its_bytes_and_spares_the_others() raises:
    var root = Scratch.new("fake-packages-fails")
    var bytes = bytes_of("one")
    var again = bytes_of("two")
    var fake = FakePackages.new(root.path)
    fake.add_pinned("web", sha256_hex(bytes), bytes)
    fake.add_pinned("web", sha256_hex(again), again)
    fake.fail("web", sha256_hex(bytes), PackageError.no_space("the disk is full"))
    var error = _failed(fake, "web", sha256_hex(bytes))
    assert_true(error.kind == PackageError.NO_SPACE, String(error))
    assert_equal(String(error), "there is no space to stage the package: the disk is full")
    var served = fake.pinned(ServiceName.parse("web"), _entry(sha256_hex(again)))
    var served_path = served.path()
    var served_bytes = read_file(served_path)
    _ = served^
    assert_true(served_bytes == again, "the other pin is served")
    assert_equal(len(fake.asked()), 2)
    _ = root^


# Proves a staging file that cannot be written is `other` with the write's own text: the root of the packages is a file, so no
# directory of the service can be made and the write fails. Catches a fake that answers with a path it did not write.
def test_a_staging_file_that_cannot_be_written_is_other_with_the_writes_text() raises:
    var root = Scratch.new("fake-packages-unwritable")
    var blocked = join(root.path, "not-a-directory")
    write_private(blocked, bytes_of("x"))
    var bytes = bytes_of("the pkg")
    var digest = sha256_hex(bytes)
    var fake = FakePackages.new(blocked)
    fake.add_pinned("web", digest, bytes)
    var error = _failed(fake, "web", digest)
    var cause = String()
    try:
        write_plain(join(join(blocked, "web"), ".fetch-pinned-" + digest), Span(bytes))
    except e:
        cause = String(e)
    assert_true(cause.byte_length() > 0, "the write the fake makes succeeded")
    assert_true(error.kind == PackageError.OTHER, String(error))
    assert_equal(error.text, cause)
    _ = root^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
