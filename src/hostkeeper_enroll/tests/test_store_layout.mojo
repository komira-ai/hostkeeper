# =============================================================================
# test_store_layout.mojo -- the pki directory: what opening it creates, the
# schema check, what recovery does with each thing a crash can leave, how
# strictly `current` is read, and pruning.
# =============================================================================
#
# The first half of crates/hostkeeper-enroll/tests/enroll/store.rs and the unit
# tests of its src/store.rs, over the enroller of a `World` (a scratch directory,
# a fake coordinator and the fake clocks), plus the texts of the store's errors
# and the schema's reading, which the Rust crate holds through its `Display`
# derive and `str::parse`. The second half (writing generations, ownership, links
# out of the tree) is test_store_generations.mojo.
#
# Where the Mojo differs: a refusal is held by its whole text where the Rust
# matches the variant, and the variant is held by `kind`; `drop(enroller)` is
# `_ = enroller^`, which closes the lock file and so releases the flock.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.debug_text import debug_str
from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, chmod, join, lstat, mkdir, mkdir_p, read_file, read_text, symlink, unlink

from hostkeeper_enroll.enroller_types import EnrollError, Outcome
from hostkeeper_enroll.fakes import World, failure, mode_of, names, write_private, write_text
from hostkeeper_enroll.key import HostKey
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.store_types import (
    CurrentPaths,
    SCHEMA,
    StoreError,
    StoreLock,
    generation_name,
    generation_number,
)
from hostkeeper_enroll.testcerts import CertSpec, Extn, T0, TestCa, WEEK, name_of

comptime _NOT_PRIVATE = " is not the daemon's own: a directory or key must be owned by it, not a link, and closed to group and others"

comptime _EAGAIN: Int = 35 if CompilationTarget.is_macos() else 11
"""`EAGAIN` of this platform: what a lock another process holds refuses with."""


def _joined(listed: List[String]) -> String:
    var out = String()
    for i in range(len(listed)):
        if i > 0:
            out += " "
        out += listed[i]
    return out^


def _open_refused(world: World) raises -> EnrollError:
    """The refusal of opening an enroller over the world's pki directory; an error here when it opens."""
    try:
        _ = world.try_open()
    except e:
        return e.copy()
    raise Error("the enroller opened")


def _copy_generation(pki: String, source: String, target: String) raises:
    """Copies the files of one generation directory into a new one."""
    var dir = join(pki, target)
    mkdir(dir)
    chmod(dir, 0o700)
    write_text(join(dir, "cert.pem"), read_text(join(join(pki, source), "cert.pem")))
    write_text(join(dir, "ca.pem"), read_text(join(join(pki, source), "ca.pem")))
    var key = read_file(join(join(pki, source), "key"))
    write_private(join(dir, "key"), Span(key))
    write_text(join(dir, "COMPLETE"), "")


def _relink(pki: String, target: String) raises:
    """Points `current` at `target`."""
    unlink(join(pki, "current"))
    symlink(target, join(pki, "current"))


def _is_dir(path: String) -> Bool:
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        return False


# Proves a new pki directory is 0700, its lock file 0600, and it carries SCHEMA "1\n", and a directory opened to others by
# hand is closed again. Catches a pki directory opened to group or others, a lock file anyone can take, or a new directory
# without its schema.
def test_a_new_pki_directory_is_private_and_carries_its_schema() raises:
    var world = World.new("new-dir")
    var enroller = world.open()
    var pki = world.pki()
    assert_equal(_joined(world.names()), ".lock SCHEMA")
    assert_equal(read_text(join(pki, "SCHEMA")), "1\n")
    assert_equal(mode_of(pki), 0o700)
    assert_equal(mode_of(join(pki, ".lock")), 0o600)
    _ = enroller^
    # A directory made open by hand is closed again.
    chmod(pki, 0o755)
    _ = world.open()
    assert_equal(mode_of(pki), 0o700)


# Proves a SCHEMA that is not a schema number (text, zero, empty) is refused with its raw text quoted, and a SCHEMA that
# cannot be read is an I/O error that leaves it as it was. Catches a SCHEMA that is not a schema number being read as
# schema 1, or a SCHEMA that cannot be read being taken as missing and overwritten.
def test_a_schema_that_is_not_a_number_is_refused() raises:
    var texts: List[String] = ["x\n", "0\n", "", "18446744073709551616\n", "1 2\n"]
    for n in range(len(texts)):
        var world = World.new("bad-schema-" + String(n))
        mkdir_p(world.pki())
        write_text(join(world.pki(), "SCHEMA"), texts[n])
        var refused = _open_refused(world)
        assert_true(refused.kind == EnrollError.STORE, msg=String(n))
        assert_equal(
            String(refused),
            "the pki directory's SCHEMA file does not hold a schema number: " + debug_str(texts[n]),
        )
    var world = World.new("schema-dir")
    mkdir_p(join(world.pki(), "SCHEMA"))
    var refused = _open_refused(world)
    assert_true(refused.kind == EnrollError.STORE)
    assert_true(String(refused).startswith("cannot use the pki directory: "), msg=String(refused))
    assert_true(_is_dir(join(world.pki(), "SCHEMA")), msg="left as it was")


# Proves a SCHEMA of 1 is read with the white space around it or a plus sign, as `str::parse` of the trimmed text reads it,
# and a newer schema is refused by number before anything is made. Catches a SCHEMA of one that the Rust release wrote
# differently being refused, and a newer layout being touched.
def test_the_schema_is_read_as_a_number_and_a_newer_one_is_left_alone() raises:
    var accepted: List[String] = ["1", "1\n", " 1 \n", "+1\n", "01\n"]
    for n in range(len(accepted)):
        var world = World.new("schema-reads-" + String(n))
        mkdir_p(world.pki())
        write_text(join(world.pki(), "SCHEMA"), accepted[n])
        _ = world.open()
        assert_equal(read_text(join(world.pki(), "SCHEMA")), accepted[n])
    var world = World.new("schema-newer")
    mkdir_p(world.pki())
    write_text(join(world.pki(), "SCHEMA"), "2\n")
    var refused = _open_refused(world)
    assert_equal(
        String(refused),
        "the pki directory has schema 2, newer than schema 1 this release reads; it is left as it is",
    )
    assert_equal(_joined(world.names()), "SCHEMA")
    assert_equal(read_text(join(world.pki(), "SCHEMA")), "2\n")


# Proves `current` is pointed at the newest complete generation: a link to a generation that is gone is repaired, a newer
# complete generation wins, and with none complete the link goes. Catches `current` left on a generation that is gone, or on
# an older generation when a newer one was completed just before a crash, or kept when no complete generation is left.
def test_current_is_repaired_to_the_newest_complete_generation() raises:
    var world = World.new("repair")
    _ = world.enrolled()
    var pki = world.pki()

    _relink(pki, "gen-5")
    _ = world.open()
    assert_equal(world.current().value().copy(), "gen-1")

    _copy_generation(pki, "gen-1", "gen-2")
    _ = world.open()
    assert_equal(world.current().value().copy(), "gen-2")

    # No complete generation: the link goes.
    unlink(join(pki, "gen-1/COMPLETE"))
    unlink(join(pki, "gen-2/COMPLETE"))
    _ = world.open()
    assert_false(Bool(world.current()))
    assert_equal(_joined(world.names()), ".lock SCHEMA pending")


# Proves what a crash leaves is removed: a temporary link, a temporary key, and a pending key whose enrollment finished, while
# names that are not the store's are left alone. Catches the leftovers of a crash being kept.
def test_leftovers_of_a_crash_are_removed() raises:
    var world = World.new("leftovers")
    _ = world.enrolled()
    var pki = world.pki()
    symlink("gen-9", join(pki, "current.tmp"))
    write_text(join(pki, "pending/key.tmp"), "half a key")
    var held_key = read_file(join(pki, "gen-1/key"))
    write_private(join(pki, "pending/key"), Span(held_key))
    mkdir(join(pki, "gen-01"))
    write_text(join(pki, "notes"), "kept")
    _ = world.open()
    assert_equal(_joined(world.names()), ".lock SCHEMA current gen-01 gen-1 notes pending")
    assert_equal(len(names(join(pki, "pending"))), 0)
    assert_equal(world.current().value().copy(), "gen-1")


# Proves a leftover that cannot be removed fails the open and says why. Catches a leftover that cannot be removed being
# ignored.
def test_a_leftover_that_cannot_be_removed_fails_the_open() raises:
    var world = World.new("stuck-leftover")
    mkdir_p(join(world.pki(), "current.tmp/inside"))
    var refused = _open_refused(world)
    assert_true(refused.kind == EnrollError.STORE)
    assert_true(String(refused).startswith("cannot use the pki directory: "), msg=String(refused))


# Proves a `current` that is not a link to a generation is refused, by the store and by the step, and that a `current` that
# is a file is an I/O error. Catches a `current` that is not a link to a generation being followed anyway.
def test_the_current_link_is_read_strictly() raises:
    var world = World.new("strict-current")
    var enroller = world.enrolled()
    var pki = world.pki()
    var store = PkiDir.new(pki)

    _relink(pki, "elsewhere")
    var refused = StoreError.generations_exhausted()
    var failed = False
    try:
        _ = store.current()
    except e:
        refused = e.copy()
        failed = True
    assert_true(failed)
    assert_true(refused.kind == StoreError.BAD_LINK)
    assert_equal(
        String(refused),
        "the pki directory's current link points to \"elsewhere\", which is not a generation",
    )
    var step = failure(enroller)
    assert_true(step.kind == EnrollError.STORE)
    assert_equal(String(step), String(refused))

    unlink(join(pki, "current"))
    write_text(join(pki, "current"), "gen-1")
    var io_failed = False
    try:
        _ = store.current()
    except e:
        io_failed = e.kind == StoreError.IO
    assert_true(io_failed, msg="current as a file is an I/O error")
    var prune_failed = False
    try:
        store.prune(1)
    except e:
        prune_failed = e.kind == StoreError.IO
    assert_true(prune_failed, msg="pruning with current as a file is an I/O error")


# Proves a pending key that is not a key file stops the step naming the path and posts nothing, and the path is left as it
# was. Catches a pending key that is not a key file being taken as absent, which would make a second key and a second
# request.
def test_a_pending_key_that_cannot_be_read_stops_the_step() raises:
    var world = World.new("pending-dir")
    var enroller = world.open()
    var key = join(world.pki(), "pending/key")
    mkdir_p(key)
    var refused = failure(enroller)
    assert_true(refused.kind == EnrollError.STORE)
    assert_equal(String(refused), debug_str(key) + _NOT_PRIVATE)
    assert_true(_is_dir(key), msg="left as it was")
    assert_equal(len(world.coordinator.enrolls()), 0)


# Proves a generation whose certificate is not a certificate, whose key is not a key or whose subject names no host stops the
# step as corrupt, and a missing file is an I/O error. Catches a generation whose certificate or key is not this host's being
# used, or a missing file being taken as no generation.
def test_a_corrupt_generation_stops_the_step() raises:
    var world = World.new("corrupt-cert")
    var enroller = world.enrolled()
    write_text(join(world.pki(), "gen-1/cert.pem"), "not a certificate")
    var refused = failure(enroller)
    assert_true(refused.kind == EnrollError.CORRUPT)
    assert_equal(String(refused), "the pki directory's generation 1 is not a certificate and key of this host")

    var key_world = World.new("corrupt-key")
    var key_enroller = key_world.enrolled()
    unlink(join(key_world.pki(), "gen-1/key"))
    var junk = String("not a key")
    write_private(join(key_world.pki(), "gen-1/key"), junk.as_bytes())
    assert_true(failure(key_enroller).kind == EnrollError.CORRUPT)

    # A certificate whose subject does not name a host.
    var subject_world = World.new("corrupt-subject")
    var subject_enroller = subject_world.enrolled()
    var held = _held_spki(subject_world)
    var cert = TestCa.new(0x70).leaf(Span(held), CertSpec(name_of("CN=web-1"), List[Extn](), T0, 0, Int64(WEEK)))
    write_text(join(subject_world.pki(), "gen-1/cert.pem"), cert)
    assert_true(failure(subject_enroller).kind == EnrollError.CORRUPT)

    var missing_world = World.new("missing-cert")
    var missing_enroller = missing_world.enrolled()
    unlink(join(missing_world.pki(), "gen-1/cert.pem"))
    var missing = failure(missing_enroller)
    assert_true(missing.kind == EnrollError.STORE)
    assert_true(String(missing).startswith("cannot use the pki directory: "), msg=String(missing))


def _held_spki(world: World) raises -> List[UInt8]:
    """The SubjectPublicKeyInfo of the key generation 1 of the world's pki directory holds."""
    var der = read_file(join(world.pki(), "gen-1/key"))
    return HostKey.from_pkcs8(Span(der)).spki_der()


# Proves confirming the current generation removes the older ones and leaves the current one, and confirming a store with no
# generation does nothing. Catches pruning that removes the current generation, or that keeps the older ones once the
# current one was used.
def test_confirming_the_current_generation_removes_the_older_ones() raises:
    var world = World.new("prune")
    var first = world.open()
    first.confirm_generation(1)
    _ = first^

    var enroller = world.enrolled()
    enroller.confirm_generation(1)
    world.set_now(T0 + WEEK // 2)
    assert_true(enroller.run_once().kind == Outcome.RENEWED)
    assert_equal(_joined(world.names()), ".lock SCHEMA current gen-1 gen-2 pending")
    enroller.confirm_generation(2)
    assert_equal(_joined(world.names()), ".lock SCHEMA current gen-2 pending")
    assert_equal(world.current().value().copy(), "gen-2")


# Proves the paths the transport is given follow `current`, and the host's store is at /etc/updater/pki. Catches the
# transport being given paths that do not follow `current`, and the host's store being anywhere but its place. Nothing is
# read or made.
def test_the_current_paths_follow_the_link() raises:
    var paths = PkiDir.new("/srv/pki").current_paths()
    assert_true(
        paths
        == CurrentPaths("/srv/pki/current/cert.pem", "/srv/pki/current/ca.pem", "/srv/pki/current/key")
    )
    assert_true(PkiDir.host().current_paths() == PkiDir.new("/etc/updater/pki").current_paths())


# Proves only a directory named exactly gen-<n> is a generation: no sign, no leading zero, a number a u64 holds. Catches a
# directory that only looks like a generation being taken for one, so that `current` could point at gen-01 while the next
# generation is written as gen-1.
def test_only_canonical_generation_names_count() raises:
    assert_equal(generation_number("gen-1").value(), UInt64(1))
    assert_equal(generation_number("gen-42").value(), UInt64(42))
    assert_equal(generation_number("gen-0").value(), UInt64(0))
    assert_equal(generation_number("gen-18446744073709551615").value(), UInt64.max)
    var refused: List[String] = [
        "gen-", "gen-01", "gen-+1", "gen-x", "gen-1a", "pending", "gen1", "gen-18446744073709551616",
        "gen-99999999999999999999999", "gen--1", "Gen-1", "",
    ]
    for i in range(len(refused)):
        assert_false(Bool(generation_number(refused[i])), msg=refused[i])
    assert_equal(generation_name(UInt64.max), "gen-18446744073709551615")
    assert_equal(generation_name(0), "gen-0")


# Proves a store with no file of its own makes a lock that holds nothing and prints as StoreLock. Catches a lock that another
# store cannot make, or whose text shows what it holds.
def test_any_store_can_make_a_lock() raises:
    var lock = StoreLock.nothing()
    assert_false(Bool(lock.fd))
    assert_equal(String(lock), "StoreLock")


# Proves each error of the store writes the text of the Rust crate. Catches a refusal that is reworded: the operator reads
# these.
def test_every_store_error_has_its_text() raises:
    assert_equal(String(StoreError.from_io(IoError.os(2))), "cannot use the pki directory: No such file or directory (os error 2)")
    assert_equal(
        String(StoreError.locked(IoError.os(_EAGAIN))),
        "the pki directory is locked by another enroller: Resource temporarily unavailable (os error " + String(_EAGAIN) + ")",
    )
    assert_equal(
        String(StoreError.newer_schema(7)),
        "the pki directory has schema 7, newer than schema 1 this release reads; it is left as it is",
    )
    assert_equal(
        String(StoreError.bad_schema("a\tb")),
        "the pki directory's SCHEMA file does not hold a schema number: \"a\\tb\"",
    )
    assert_equal(
        String(StoreError.bad_link("x")),
        "the pki directory's current link points to \"x\", which is not a generation",
    )
    assert_equal(String(StoreError.not_private("/p")), "\"/p\"" + _NOT_PRIVATE)
    assert_equal(String(StoreError.incomplete(3)), "generation 3 of the pki directory has no COMPLETE marker")
    assert_equal(String(StoreError.generations_exhausted()), "the pki directory has used every generation number")
    assert_true(StoreError.incomplete(3) == StoreError.incomplete(3))
    assert_true(StoreError.incomplete(3) != StoreError.incomplete(4))
    assert_equal(SCHEMA, UInt64(1))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
