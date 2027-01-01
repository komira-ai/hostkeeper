# =============================================================================
# test_store_generations.mojo -- writing generations: the key linked from the one
# it comes from, ownership of the tree, what a generation must hold, the last
# generation number, and recovery that never follows a link out of the tree.
# =============================================================================
#
# The second half of crates/hostkeeper-enroll/tests/enroll/store.rs, and tests the
# Rust crate holds in acceptance.rs and faults.rs through the whole enroller: the
# second enroller refused with the lock's text, the lock released when the
# enroller is dropped, the ask for a renewal, and a fault at each point of a
# generation's write, here on the store alone.
#
# Where the Mojo differs: `drop(world.enrolled())` is `_ = world.enrolled()`; the
# certificate text of a generation written by the store alone is any text, the
# store reading none of it.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.path_calls import FileKind

from hostkeeper_config.debug_text import debug_str
from hostkeeper_steps._sys import (
    chmod,
    geteuid,
    join,
    lstat,
    mkdir,
    read_file,
    read_text,
    remove_tree,
    rename,
    symlink,
    unlink,
)

from hostkeeper_enroll.enroller_types import EnrollError, Enrollment, Outcome
from hostkeeper_enroll.fakes import World, failure, mode_of, names, pkcs8, write_private, write_text
from hostkeeper_enroll.fakes_coordinator import HOST
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.store_types import Fault, FaultGate, KeyFrom, StoreError
from hostkeeper_enroll.wire import HostId
from hostkeeper_enroll.testcerts import T0, TestCa, WEEK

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


def _is_dir(path: String) -> Bool:
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        return False


def _open_refused(world: World) raises -> EnrollError:
    """The refusal of opening an enroller over the world's pki directory; an error here when it opens."""
    try:
        _ = world.try_open()
    except e:
        return e.copy()
    raise Error("the enroller opened")


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


# Proves a generation written from the pending key hard-links it, removes the pending key, takes number 1, and the next from
# generation 1's key takes number 2 with the same key bytes and the same inode; the stored generation reads back equal.
# Catches a generation written over an existing one, a key that is copied rather than linked from the generation it comes
# from, and a pending key left after the first generation.
def test_a_generation_links_its_key_and_numbers_up() raises:
    var world = World.new("write-generation")
    _ = world.open()
    var store = PkiDir.new(world.pki())
    var key = pkcs8(0x55)
    store.write_pending_key(Span(key))
    assert_equal(mode_of(join(world.pki(), "pending/key")), 0o600)
    assert_equal(mode_of(join(world.pki(), "pending")), 0o700)
    var first = store.write_generation("cert of generation one\n", "bundle of generation one\n", KeyFrom.pending())
    assert_equal(first.number, UInt64(1))
    assert_false(Bool(store.pending_key()))
    assert_equal(mode_of(first.dir), 0o700)
    var second = store.write_generation("cert of generation two\n", "bundle of generation two\n", KeyFrom.generation(1))
    assert_equal(second.number, UInt64(2))
    assert_true(second.key_der == key)
    var one = lstat(first.key_path()).value()
    var two = lstat(second.key_path()).value()
    assert_equal(one.inode, two.inode, msg="one key, linked")
    assert_equal(two.link_count, 2)
    assert_true(store.current().value().copy() == second)
    assert_equal(read_text(second.cert_path()), "cert of generation two\n")
    assert_equal(read_text(second.ca_path()), "bundle of generation two\n")
    assert_equal(mode_of(second.cert_path()), 0o644)
    assert_equal(mode_of(second.ca_path()), 0o644)
    assert_equal(mode_of(second.key_path()), 0o600)
    assert_equal(mode_of(join(second.dir, "COMPLETE")), 0o644)
    assert_equal(len(read_file(join(second.dir, "COMPLETE"))), 0)


# Proves recovery keeps a pending key that reads back (mode 0600, the daemon's own) but is not the newest generation's key.
# Catches recovery that removes a pending key only because some complete generation exists.
def test_a_pending_key_of_another_request_is_kept() raises:
    var world = World.new("other-pending-key")
    _ = world.enrolled()
    var pending = join(world.pki(), "pending/key")
    var other = pkcs8(0x66)
    write_private(pending, Span(other))
    _ = world.open()
    assert_true(read_file(pending) == other)
    assert_equal(mode_of(pending), 0o600)
    assert_equal(world.current().value().copy(), "gen-1")


# Proves the text of a stored generation shows its number and directory and leaves the key out. Catches a stored generation
# printing the host's private key when it is debugged or when an assertion on it fails.
def test_a_stored_generation_does_not_print_its_key() raises:
    var world = World.new("redacted")
    _ = world.enrolled()
    var stored = PkiDir.new(world.pki()).current().value().copy()
    assert_equal(
        String(stored),
        'Stored { number: 1, dir: ' + debug_str(join(world.pki(), "gen-1")) + ', key_der: "<redacted>", .. }',
    )


# Proves a pki directory that is a link, owned by another user, a pending directory that is a link, and a key open to others
# are each refused as not the daemon's own, with the path, and nothing is made or written through the link. Catches a link,
# another owner or an open key being used.
def test_a_tree_that_is_not_the_daemons_own_is_refused() raises:
    # The root is a link to a directory.
    var world = World.new("root-link")
    var real = join(world.dir, "real")
    mkdir(real)
    symlink(real, world.pki())
    var refused = _open_refused(world)
    assert_true(refused.kind == EnrollError.STORE)
    assert_equal(String(refused), debug_str(world.pki()) + _NOT_PRIVATE)

    # The root belongs to another user than the daemon's.
    var owner_world = World.new("other-owner")
    mkdir(owner_world.pki())
    chmod(owner_world.pki(), 0o700)
    var other = PkiDir.new(owner_world.pki()).with_owner(geteuid() + 1)
    var other_refused = StoreError.generations_exhausted()
    var failed = False
    try:
        _ = other.open()
    except e:
        other_refused = e.copy()
        failed = True
    assert_true(failed)
    assert_true(other_refused.kind == StoreError.NOT_PRIVATE)
    assert_false(Bool(lstat(join(owner_world.pki(), ".lock"))), msg="nothing made in it")

    # `pending/` is a link.
    var link_world = World.new("pending-link")
    var enroller = link_world.open()
    var elsewhere = join(link_world.dir, "elsewhere")
    mkdir(elsewhere)
    symlink(elsewhere, join(link_world.pki(), "pending"))
    var link_refused = failure(enroller)
    assert_true(link_refused.kind == EnrollError.STORE)
    assert_equal(String(link_refused), debug_str(join(link_world.pki(), "pending")) + _NOT_PRIVATE)
    assert_equal(len(names(elsewhere)), 0, msg="no key written through it")
    assert_equal(len(link_world.coordinator.enrolls()), 0)

    # A generation's key is open to others.
    var key_world = World.new("open-key")
    var key_enroller = key_world.enrolled()
    var key = join(key_world.pki(), "gen-1/key")
    chmod(key, 0o644)
    var key_refused = failure(key_enroller)
    assert_true(key_refused.kind == EnrollError.STORE)
    assert_equal(String(key_refused), debug_str(key) + _NOT_PRIVATE)


# Proves recovery keeps a pending key when neither key reads back as a key file. Catches recovery removing a pending key it
# could not read.
def test_a_pending_key_that_cannot_be_read_back_is_kept_by_recovery() raises:
    var world = World.new("unreadable-keys")
    _ = world.enrolled()
    var pki = world.pki()
    unlink(join(pki, "gen-1/key"))
    mkdir(join(pki, "gen-1/key"))
    mkdir(join(pki, "pending/key"))
    _ = world.open()
    assert_true(_is_dir(join(pki, "pending/key")), msg="kept")


# Proves a generation whose key is another valid key, whose CA bundle is another CA's or missing, or whose COMPLETE marker is
# gone is not used as the host's identity: the first is corrupt, the second is read as no certificate of this CA and the step
# returns with its key, the third is an I/O error and the fourth is incomplete. Catches such a generation being used.
def test_a_generation_that_does_not_hold_together_stops_the_step() raises:
    var world = World.new("other-valid-key")
    var enroller = world.enrolled()
    var key = join(world.pki(), "gen-1/key")
    unlink(key)
    var other_key = pkcs8(0x5A)
    write_private(key, Span(other_key))
    assert_true(failure(enroller).kind == EnrollError.CORRUPT)

    # A bundle of another CA is the host's certificate of another CA: the enrollment does not read it as the host's, and the
    # step returns with its key, `renewal_of` the host (test_reissue); this fake coordinator still holds the key's approval
    # and answers at once.
    var ca_world = World.new("other-ca")
    var ca_enroller = ca_world.enrolled()
    write_text(join(ca_world.pki(), "gen-1/ca.pem"), TestCa.new(0x5B).pem)
    assert_true(ca_enroller.enrollment().kind == Enrollment.UNREADABLE)
    assert_true(ca_enroller.run_once().kind == Outcome.ENROLLED)
    assert_equal(len(ca_world.coordinator.renews()), 0)
    var enrolls = ca_world.coordinator.enrolls()
    assert_true(enrolls[len(enrolls) - 1].renewal_of.value() == HostId.new(HOST).value())

    var missing_world = World.new("missing-ca")
    var missing_enroller = missing_world.enrolled()
    unlink(join(missing_world.pki(), "gen-1/ca.pem"))
    var missing = failure(missing_enroller)
    assert_true(missing.kind == EnrollError.STORE)
    assert_true(String(missing).startswith("cannot use the pki directory: "), msg=String(missing))

    var marker_world = World.new("not-complete")
    var marker_enroller = marker_world.enrolled()
    unlink(join(marker_world.pki(), "gen-1/COMPLETE"))
    var incomplete = failure(marker_enroller)
    assert_true(incomplete.kind == EnrollError.STORE)
    assert_equal(String(incomplete), "generation 1 of the pki directory has no COMPLETE marker")


# Proves a late confirmation of an older generation removes nothing. Catches a heartbeat that started on generation 1 and
# ends after generation 2 became current removing generations.
def test_a_stale_confirmation_removes_nothing() raises:
    var world = World.new("stale-confirm")
    var enroller = world.enrolled()
    world.set_now(T0 + WEEK // 2)
    assert_true(enroller.run_once().kind == Outcome.RENEWED)
    enroller.confirm_generation(1)
    assert_equal(_joined(world.names()), ".lock SCHEMA current gen-1 gen-2 pending")
    enroller.confirm_generation(2)
    assert_equal(_joined(world.names()), ".lock SCHEMA current gen-2 pending")


# Proves past the last generation number a renewal is refused by name and the current generation and its key stay. Catches
# the generation number wrapping or saturating onto an existing generation.
def test_the_last_generation_number_is_refused_by_name() raises:
    var world = World.new("exhausted")
    _ = world.enrolled()
    var pki = world.pki()
    var last = String("gen-18446744073709551615")
    rename(join(pki, "gen-1"), join(pki, last))
    var key = read_file(join(join(pki, last), "key"))
    var enroller = world.open()
    assert_equal(world.current().value().copy(), last)
    world.set_now(T0 + WEEK // 2)
    var refused = failure(enroller)
    assert_true(refused.kind == EnrollError.STORE)
    assert_equal(String(refused), "the pki directory has used every generation number")
    assert_equal(world.current().value().copy(), last)
    assert_true(read_file(join(join(pki, last), "key")) == key)


# Proves a pki directory whose parents do not exist yet is made with them, at 0700, with its schema. Catches a pki directory
# whose parent does not exist yet failing to open.
def test_a_pki_directory_is_made_with_its_parents() raises:
    var world = World.new("nested")
    var root = join(world.dir, "etc/updater/pki")
    var store = PkiDir.new(root)
    _ = store.open()
    assert_equal(mode_of(root), 0o700)
    assert_equal(read_text(join(root, "SCHEMA")), "1\n")


# Proves the text of a store names its root and its owner and not its fault gate. Catches the store's text hiding where it
# is, or trying to print its fault gate.
def test_a_pki_directory_writes_its_root_and_owner() raises:
    assert_equal(String(PkiDir.new("/srv/pki").with_owner(7)), 'PkiDir { root: "/srv/pki", owner: 7, .. }')
    var gate = FaultGate.fail_at(Fault(Fault.PUBLISHED), 1)
    assert_equal(String(PkiDir.new("/srv/pki").with_owner(7).with_faults(gate^)), 'PkiDir { root: "/srv/pki", owner: 7, .. }')


# Proves recovery never follows a link out of the tree: with `pending/` or a generation a link when the store opens, the open
# is refused and nothing outside is removed, neither a leftover temporary key nor a key equal to the current generation's.
# Catches recovery following a link out of the pki directory.
def test_recovery_does_not_follow_a_link_out_of_the_tree() raises:
    # `pending/` links to a directory holding a temporary key.
    var world = World.new("pending-link-tmp")
    _ = world.open()
    var outside = join(world.dir, "outside")
    mkdir(outside)
    write_text(join(outside, "key.tmp"), "theirs")
    symlink(outside, join(world.pki(), "pending"))
    var refused = _open_refused(world)
    assert_equal(String(refused), debug_str(join(world.pki(), "pending")) + _NOT_PRIVATE)
    assert_equal(read_text(join(outside, "key.tmp")), "theirs")

    # `pending/` links to a directory holding a key equal to the current generation's.
    var key_world = World.new("pending-link-key")
    _ = key_world.enrolled()
    var pki = key_world.pki()
    var key_outside = join(key_world.dir, "outside")
    mkdir(key_outside)
    var held = read_file(join(pki, "gen-1/key"))
    write_private(join(key_outside, "key"), Span(held))
    remove_tree(join(pki, "pending"))
    symlink(key_outside, join(pki, "pending"))
    var failed = False
    try:
        _ = key_world.try_open()
    except:
        failed = True
    assert_true(failed, msg="a link")
    assert_true(read_file(join(key_outside, "key")) == held)

    # A generation links to a directory outside, without `COMPLETE`.
    var gen_world = World.new("generation-link")
    _ = gen_world.open()
    var gen_outside = join(gen_world.dir, "outside")
    mkdir(gen_outside)
    write_text(join(gen_outside, "cert.pem"), "theirs")
    symlink(gen_outside, join(gen_world.pki(), "gen-2"))
    var gen_refused = _open_refused(gen_world)
    assert_equal(String(gen_refused), debug_str(join(gen_world.pki(), "gen-2")) + _NOT_PRIVATE)
    assert_equal(read_text(join(gen_outside, "cert.pem")), "theirs")


# Proves a second enroller on a directory an enroller holds is refused with the lock's text, and the first is not disturbed.
# Catches two enrollers on one pki directory, which would each post and store a generation.
def test_a_second_enroller_on_the_same_directory_is_refused_with_the_lock_text() raises:
    var world = World.new("second-enroller")
    var first = world.open()
    var refused = _open_refused(world)
    assert_true(refused.kind == EnrollError.STORE)
    assert_equal(
        String(refused),
        "the pki directory is locked by another enroller: Resource temporarily unavailable (os error " + String(_EAGAIN) + ")",
    )
    assert_true(first.run_once().kind == Outcome.PENDING)


# Proves the lock is released when the enroller is dropped, so the next one opens. Catches a lock file that stays held after
# its enroller, which would refuse every restart of the daemon in the same process.
def test_the_lock_is_released_when_the_enroller_is_dropped() raises:
    var world = World.new("lock-released")
    var first = world.open()
    _ = _open_refused(world)
    _ = first^
    var second = world.open()
    assert_true(second.run_once().kind == Outcome.PENDING)


# Proves the ask for a renewal: with no generation it writes nothing and answers none; with one it writes an empty RENEW at
# 0600 and answers the generation; only a regular file is an ask; clearing removes it and clearing again is fine. Catches an
# ask written when there is nothing to renew, a link or directory counted as an ask, or a clear that fails on no ask.
def test_the_ask_is_a_regular_file_the_store_writes_and_clears() raises:
    var world = World.new("the-ask")
    _ = world.open()
    var store = PkiDir.new(world.pki())
    assert_false(Bool(store.ask_renewal()))
    assert_equal(_joined(world.names()), ".lock SCHEMA")
    assert_false(store.renewal_asked())
    _ = world.enrolled()
    assert_equal(store.ask_renewal().value(), UInt64(1))
    assert_true(store.renewal_asked())
    assert_equal(mode_of(join(world.pki(), "RENEW")), 0o600)
    assert_equal(len(read_file(join(world.pki(), "RENEW"))), 0)
    store.clear_renewal()
    assert_false(store.renewal_asked())
    store.clear_renewal()
    mkdir(join(world.pki(), "RENEW"))
    assert_false(store.renewal_asked(), msg="a directory is no ask")


# Proves a fault before COMPLETE removes the partial generation and leaves the pending key and `current` as they were, and
# the crossings are recorded in order. Catches a failed generation left half-written, or the key lost with it.
def test_a_generation_that_fails_before_completion_leaves_nothing_but_the_key() raises:
    var world = World.new("fail-before-complete")
    _ = world.open()
    var gate = FaultGate.fail_at(Fault(Fault.GENERATION_FILES), 1)
    var store = PkiDir.new(world.pki()).with_faults(gate.copy())
    var key = pkcs8(0x42)
    store.write_pending_key(Span(key))
    var refused = StoreError.generations_exhausted()
    var failed = False
    try:
        _ = store.write_generation("cert\n", "ca\n", KeyFrom.pending())
    except e:
        refused = e.copy()
        failed = True
    assert_true(failed)
    assert_equal(String(refused), "cannot use the pki directory: GenerationFiles failed")
    assert_equal(_joined(world.names()), ".lock SCHEMA pending")
    assert_true(read_file(join(world.pki(), "pending/key")) == key)
    assert_equal(_joined(gate.seen()), "PendingKeyRenamed GenerationFiles")
    # The same write, with the fault spent, succeeds as generation 1.
    assert_equal(store.write_generation("cert\n", "ca\n", KeyFrom.pending()).number, UInt64(1))


# Proves a cleanup that fails after the generation is published is not an error: the generation is stored and the pending key
# stays for the next open to remove. Catches a published generation reported as failed because its pending key was not
# removed.
def test_a_cleanup_that_fails_after_publication_is_not_an_error() raises:
    var world = World.new("fail-after-publish")
    _ = world.open()
    var gate = FaultGate.fail_at(Fault(Fault.PUBLISHED), 1)
    var store = PkiDir.new(world.pki()).with_faults(gate.copy())
    var key = pkcs8(0x43)
    store.write_pending_key(Span(key))
    var stored = store.write_generation("cert\n", "ca\n", KeyFrom.pending())
    assert_equal(stored.number, UInt64(1))
    assert_true(stored.key_der == key)
    assert_true(read_file(join(world.pki(), "pending/key")) == key)
    assert_equal(_joined(gate.seen()), "PendingKeyRenamed GenerationFiles CurrentRenamed Published")
    _ = world.open()
    assert_equal(len(names(join(world.pki(), "pending"))), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
