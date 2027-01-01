# =============================================================================
# test_mirror_faults.mojo -- the mirror when its disk fails between two of its steps, and an entry whose suite is empty.
# =============================================================================
#
# Not a port of a Rust test: crates/hostkeeper-daemon/src/mirror_tests.rs makes the disk fail only at the start of an index or of
# a pool file (a file or a read-only directory in the way). The Rust code the Mojo lines below port is the same `?` of
# `CoordinatorMirror::index` and `pool`, each turned into `MirrorError::Io` with the path; here the disk is made to fail where the
# Rust `?` stands, by `testing_mirror_faults.Tamper`, a coordinator that does something to the disk after it has answered one
# request: a file put in the way, a file replaced by a directory, a file closed behind the mirror's back, the staged directory
# removed. test_mirror_a.mojo and test_mirror_b.mojo hold the ported tests.
#
# Deviations: the Rust `fchmod` of a new file cannot fail on a file just made, so its error arm is run on a descriptor that is
# not open. An entry whose suite is empty has no Rust test: it reads `dists//`, and the Mojo `_make_dirs` skips the empty
# segment where `create_dir_all` would also take it as one directory.
# Two cases are Mojo-only checks that a Mac cannot run: `Tamper.CLOSE` finds the open file by reading the directory /proc/self/fd,
# which a Mac has not, so test_a_file_that_cannot_be_synced_is_io and test_the_harness_says_when_there_is_no_file_to_close print why
# they are skipped there.
# Not ported: nothing of mirror_tests.rs is left to port here.
# =============================================================================

from libc.owned_fd import OwnedFd
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.repository_config import Repository
from hostkeeper_install.repository_mirror import MirrorError
from hostkeeper_steps._sys import IoError, join, read_file
from hostkeeper_steps.fakes import linux_only_here

from hostkeeper_daemon.mirror import CoordinatorMirror, _fchmod
from hostkeeper_daemon.mirror_index import MIRROR_FILE_MODE
from hostkeeper_daemon.testing_mirror_faults import Tamper
from hostkeeper_daemon.testing_mirror_push import (
    File,
    FILENAME,
    Origin,
    POOL_PATH,
    RELEASE,
    acme,
    bytes_of,
    exists,
    kind_of,
    listed,
    packages,
    put_file,
    release,
    sha256_hex,
    text_of,
)
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime PACKAGES_PATH = "/repositories/acme/dists/web/main/binary-amd64/Packages"
"""The request of the index file of the host's architecture."""


struct _Rig(Movable):
    """A mirror under a scratch root, reading from an origin that tampers with the disk after one request."""

    var scratch: Scratch
    var root: String
    var origin: Origin
    var mirror: CoordinatorMirror[Tamper]

    def __init__(out self, var scratch: Scratch, root: String, origin: Origin, var mirror: CoordinatorMirror[Tamper]):
        self.scratch = scratch^
        self.root = root.copy()
        self.origin = origin.copy()
        self.mirror = mirror^

    def staging(self) -> String:
        """The directory an index is filled in."""
        return join(self.root, ".acme.next")

    def index(self) -> Optional[MirrorError]:
        """`index` of the mirror for the entry `acme`: what it ended with."""
        try:
            self.mirror.index(acme(self.root), "amd64")
        except e:
            return Optional[MirrorError](e.copy())
        return None

    def pool(self, filename: String, sha256: String, size: UInt64) -> Optional[MirrorError]:
        """`pool` of the mirror for the entry `acme`: what it ended with."""
        try:
            self.mirror.pool(acme(self.root), filename, sha256, size)
        except e:
            return Optional[MirrorError](e.copy())
        return None


def _rig(name: String, on: String, kind: Int, target: String) raises -> _Rig:
    """A rig in a scratch directory called `name`: once the origin has answered the request `on` it does `kind` to `target`, a
    path below the mirror root (for `Tamper.CLOSE`, the end of the path of the open file)."""
    var scratch = Scratch.new(name)
    var root = scratch.join("mirror")
    var origin = Origin()
    var at = target.copy() if kind == Tamper.CLOSE else join(root, target)
    var mirror = CoordinatorMirror[Tamper](root, Tamper(origin, on, kind, at))
    return _Rig(scratch^, root, origin^, mirror^)


def _publish(origin: Origin, files: List[File]):
    """The origin publishes `files` under the suite `web`, and an `InRelease` listing them."""
    origin.body(RELEASE, release(files))
    for file in files:
        origin.body("/repositories/acme/dists/web/" + file.path, file.bytes)


def _only_packages() -> List[File]:
    """The one file the host reads, listed alone."""
    var out = List[File]()
    out.append(packages())
    return out^


# Proves an `InRelease` that cannot be read back once it is written is an I/O failure of the stage, named with the staging
# directory: the file the mirror just wrote is replaced by a directory, and the index ends `Io` with no staging directory left,
# no mirror made and nothing else asked of the coordinator.
# Catches an index that goes on to read the listed files from a release it could not read, or reports a failing disk as an
# unreachable origin.
def test_a_release_that_cannot_be_read_back_is_io() raises:
    var rig = _rig("mirror_faults_read_back", RELEASE, Tamper.SWAP_FOR_DIRECTORY, ".acme.next/dists/web/InRelease")
    _publish(rig.origin, listed())
    var failed = rig.index()
    assert_equal(kind_of(failed), MirrorError.IO)
    assert_true(failed.value().message.startswith(rig.staging() + ": "), failed.value().message)
    assert_equal(rig.origin.count_of(RELEASE), 1)
    assert_equal(len(rig.origin.paths()), 1)
    assert_false(exists(rig.staging()))
    assert_false(exists(join(rig.root, "acme")))
    _ = rig.scratch.path


# Proves a directory of a listed file that cannot be made is an I/O failure naming the staging directory and the error: a file
# is in the place of the component `main` below the suite, so `main/binary-all/` cannot be made, and no listed file is asked of the
# coordinator.
# Catches an index that reads a listed file it has no directory for.
def test_a_listed_file_whose_directory_is_a_file_is_io() raises:
    var rig = _rig("mirror_faults_dir_is_file", RELEASE, Tamper.PLANT, ".acme.next/dists/web/main")
    _publish(rig.origin, listed())
    var failed = rig.index()
    assert_equal(kind_of(failed), MirrorError.IO)
    assert_equal(failed.value().message, rig.staging() + ": " + String(IoError.os(17)))
    assert_equal(len(rig.origin.paths()), 1)
    assert_false(exists(rig.staging()))
    _ = rig.scratch.path


# Proves a listed file that is already in its new place (a file of the stage that is not the mirror's own) is an I/O failure of the
# disk, not an unreachable origin and not read again: the new file is made exclusively, the error names the path and its cause,
# and the coordinator is not asked for the file's body past the one request that made the file appear.
# Catches an index that writes into a file it did not make.
def test_a_listed_file_that_is_already_there_is_io() raises:
    var rig = _rig("mirror_faults_in_the_way", RELEASE, Tamper.PLANT, ".acme.next/dists/web/main/binary-all/Packages.xz")
    _publish(rig.origin, listed())
    var failed = rig.index()
    assert_equal(kind_of(failed), MirrorError.IO)
    assert_equal(
        failed.value().message,
        join(rig.staging(), "dists/web/main/binary-all/Packages.xz") + ": " + String(IoError.os(17)),
    )
    assert_equal(rig.origin.count_of(RELEASE), 1)
    assert_equal(len(rig.origin.paths()), 1)
    assert_false(exists(rig.staging()))
    _ = rig.scratch.path


# Proves a file that cannot be synced to disk is an I/O failure naming the file: the descriptor of the `InRelease` being written is
# closed behind the mirror's back, so the sync fails, and the index ends `Io` with no staging directory left.
# Catches an index that takes a file it could not make durable.
def test_a_file_that_cannot_be_synced_is_io() raises:
    if linux_only_here("a file that cannot be synced", "the harness finds the open file through /proc/self/fd, which a Mac has not"):
        return
    var rig = _rig("mirror_faults_sync", RELEASE, Tamper.CLOSE, "/.acme.next/dists/web/InRelease")
    _publish(rig.origin, listed())
    var failed = rig.index()
    assert_equal(kind_of(failed), MirrorError.IO)
    assert_true(
        failed.value().message.startswith(join(rig.staging(), "dists/web/InRelease") + ": "), failed.value().message
    )
    assert_false(exists(rig.staging()))
    assert_false(exists(join(rig.root, "acme")))
    _ = rig.scratch.path


# Proves a staged directory that cannot take the mirror's place is an I/O failure naming the staging directory, and leaves no
# mirror: the one listed file is read and found right, and then the staged directory is gone, so the swap fails.
# Catches an index that reports success when the swap did not happen.
def test_a_staged_directory_that_is_gone_before_the_swap_is_io() raises:
    var rig = _rig("mirror_faults_swap", PACKAGES_PATH, Tamper.REMOVE, ".acme.next")
    _publish(rig.origin, _only_packages())
    var failed = rig.index()
    assert_equal(kind_of(failed), MirrorError.IO)
    assert_true(failed.value().message.startswith(rig.staging() + ": "), failed.value().message)
    assert_equal(rig.origin.count_of(RELEASE), 1)
    assert_false(exists(join(rig.root, "acme")))
    assert_false(exists(rig.staging()))
    _ = rig.scratch.path


# Proves a package file that cannot be put in its place is an I/O failure naming the place: a directory is where the file belongs,
# the file is read and found to be the pin, and the move fails; what was in the place is left as it was.
# Catches a pool read that reports success, or removes what it did not make, when it cannot put the file where the index says.
def test_a_pool_file_that_cannot_take_its_place_is_io() raises:
    var rig = _rig("mirror_faults_pool_place", String(), Tamper.PLANT, "unused")
    var deb = bytes_of("!<arch>\nhello")
    rig.origin.body(POOL_PATH, deb)
    var dest = join(join(rig.root, "acme"), FILENAME)
    put_file(join(dest, "held"), "kept")
    var failed = rig.pool(FILENAME, sha256_hex(deb), UInt64(len(deb)))
    assert_equal(kind_of(failed), MirrorError.IO)
    assert_true(failed.value().message.startswith(dest + ": "), failed.value().message)
    assert_equal(text_of(read_file(join(dest, "held"))), "kept")
    assert_equal(rig.origin.count_of(POOL_PATH), 1)
    _ = rig.scratch.path


# Proves the error of a file mode that cannot be set is an I/O error with the cause as the system gives it: a descriptor that is
# not open cannot be given a mode, and the error is that of `fchmod` (bad descriptor, 9).
# Catches a mode that is set without looking at the answer, which would leave a file readable to others.
def test_a_mode_that_cannot_be_set_is_the_error_of_fchmod() raises:
    var fd = OwnedFd(Int32(-1))
    var raised = False
    var text = String()
    try:
        _fchmod(fd, MIRROR_FILE_MODE)
    except e:
        raised = True
        text = String(e)
    assert_true(raised, "an fd that is not open has no mode")
    assert_equal(text, String(IoError.os(9)))


# Proves an entry whose suite is empty is read from `dists/` as the coordinator names it (`dists//InRelease`): the empty segment
# of the directory path is no directory to make, the release and the listed files land in `dists/` of the mirror byte for byte, and
# the coordinator is asked the paths with the empty suite.
# Catches a directory path that makes a directory of an empty segment, or fails on it.
def test_an_entry_with_an_empty_suite_is_read_from_dists_itself() raises:
    var scratch = Scratch.new("mirror_faults_empty_suite")
    var root = scratch.join("mirror")
    var origin = Origin()
    var files = _only_packages()
    origin.body("/repositories/acme/dists//InRelease", release(files))
    origin.body("/repositories/acme/dists//main/binary-amd64/Packages", packages().bytes)
    var mirror = CoordinatorMirror[Tamper](root, Tamper(origin, String(), Tamper.PLANT, root))
    var components = List[String]()
    components.append("main")
    var entry = Repository(
        "acme-web", "file:" + root + "/acme", String(), components^, "/etc/hostkeeper/repositories/acme.gpg", String()
    )
    mirror.index(entry, "amd64")
    assert_equal(len(origin.paths()), 2)
    assert_equal(origin.paths()[0], "/repositories/acme/dists//InRelease")
    assert_equal(origin.paths()[1], "/repositories/acme/dists//main/binary-amd64/Packages")
    assert_equal(text_of(read_file(join(root, "acme/dists/InRelease"))), text_of(release(files)))
    assert_equal(text_of(read_file(join(root, "acme/dists/main/binary-amd64/Packages"))), text_of(packages().bytes))
    assert_false(exists(join(root, ".acme.next")))
    _ = scratch.path


# Proves the harness says what it could not do: a `Tamper.CLOSE` whose target names no open file makes the request fail with its own
# text, which the mirror reports as an unreachable origin naming the request.
# Catches a harness that does nothing quietly and lets a test pass for the wrong reason.
def test_the_harness_says_when_there_is_no_file_to_close() raises:
    if linux_only_here("the harness with no file to close", "the harness finds the open file through /proc/self/fd, which a Mac has not"):
        return
    var rig = _rig("mirror_faults_misused", RELEASE, Tamper.CLOSE, "/no-open-file-ends-like-this")
    _publish(rig.origin, listed())
    var failed = rig.index()
    assert_equal(kind_of(failed), MirrorError.UNREACHABLE)
    assert_equal(
        failed.value().message,
        RELEASE
        + ": the fault of the harness failed: no open file ends with "
        + "/no-open-file-ends-like-this",
    )
    _ = rig.scratch.path


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
