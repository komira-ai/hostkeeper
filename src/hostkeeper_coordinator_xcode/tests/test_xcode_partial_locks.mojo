# =============================================================================
# test_xcode_partial_locks.mojo -- the lock of a partial upload between two stores over one directory (xcode_partial.mojo)
# =============================================================================
#
# Ports `of_two_stores_over_one_directory_exactly_one_takes_the_lock`, `a_store_locks_each_upload_once_and_removes_its_lock_file`,
# `a_stale_lock_and_a_lock_that_is_not_one_are_taken_over`, `a_takeover_never_removes_a_lock_made_since_it_was_judged_stale`,
# `a_stale_lock_removed_meanwhile_is_made_again`, `a_lock_that_cannot_be_examined_or_made_is_a_store_failure`,
# `a_stale_lock_that_cannot_be_moved_is_a_store_failure`, `a_refresh_keeps_the_lock_alive_and_finds_it_taken` and
# `a_refresh_that_cannot_write_the_lock_is_a_store_failure_and_is_tried_again` of
# crates/hostkeeper-coordinator/src/xcode_partial_tests.rs. The clock of every lock is a `UnixClock` the test sets; nothing waits.
#
# Differences: the Rust race runs the two stores on two threads released together a hundred times; the port runs no two calls at
# once, so the hundred rounds take the lock in turn (the second is refused while the first holds it, and the first is refused
# while the second does) and the two moments of the takeover race, which the threads could only hit by luck, are made exactly by
# `FaultyFs.after_read` between the read of a lock and its judgement. The refresh that cannot write is a file the writer may not
# write in the Rust (which root may always write); here `FaultyFs.refuse_write_at_start` refuses it. The `tracing` line of the
# takeover is not read (the logger has no capture here).
#
# New: `a_lock_text_is_a_name_and_a_second_of_a_fixed_width`, `a_lock_is_read_as_the_rust_reads_a_number`,
# `a_lock_error_writes_itself_and_compares`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_xcode.testing_store import (
    FaultyFs,
    START,
    Scratch,
    exists,
    faulty_over,
    make_dir,
    mode_of,
    names,
    read_text,
    remove_tree,
    sha,
    store_over,
    try_lock,
    unlock,
    write_text,
)
from hostkeeper_coordinator_xcode.xcode_fs import FsError, StoreFs
from hostkeeper_coordinator_xcode.xcode_partial import (
    LOCK_STALE,
    LockError,
    is_writing,
    UploadLock,
    lock_text,
    parse_lock,
    zero_padded,
)
from hostkeeper_coordinator_xcode.xcode_store import StoreError, XcodeStore, bytes_of


def _kind_of(failure: Optional[LockError]) -> Int:
    """-1 for no failure, else the kind of the failure."""
    if not failure:
        return -1
    return Int(failure.value().kind)


# Proves: of two stores over one directory that ask for the lock of one SHA-256 in turn, one gets it and the other is refused `HELD`,
# in every round of a hundred; once the holder releases it the other can take it. This is the `O_CREAT|O_EXCL` of the lock file seen
# from two coordinators of one deployment.
# Catches: a lock that two coordinators can both hold, which is two writers appending to one partial upload.
def test_of_two_stores_over_one_directory_exactly_one_takes_the_lock() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var first = store_over(dir.path, clock)
    var second = store_over(dir.path, clock)
    var name = sha("a")
    for turn in range(100):
        var one = try_lock(first, name)
        var two = try_lock(second, name)
        assert_true(Bool(one.lock), String("round ") + String(turn))
        assert_false(Bool(two.lock), String("round ") + String(turn))
        assert_equal(_kind_of(two.failure), Int(LockError.HELD))
        unlock(one, first)
        assert_equal(len(names(dir.path)), 0)
        var back = try_lock(second, name)
        var refused = try_lock(first, name)
        assert_true(Bool(back.lock))
        assert_equal(_kind_of(refused.failure), Int(LockError.HELD))
        unlock(back, second)
        assert_equal(len(names(dir.path)), 0)
    var winner = try_lock(first, name)
    assert_equal(_kind_of(try_lock(second, name).failure), Int(LockError.HELD))
    unlock(winner, first)
    var free = try_lock(second, name)
    assert_true(Bool(free.lock))
    unlock(free, second)


# Proves: one store refuses a second lock of the same SHA-256 while the first is held, and a lock of another SHA-256 is free; the
# lock file holds a name of the writer and the second of the clock, in a text of one fixed width, and is gone when the lock is
# released.
# Catches: two requests of one coordinator that write one partial upload, and a lock file that outlives its request.
def test_a_store_locks_each_upload_once_and_removes_its_lock_file() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    var held = try_lock(store, sha("a"))
    assert_true(Bool(held.lock))
    assert_equal(_kind_of(try_lock(store, sha("a")).failure), Int(LockError.HELD))
    assert_true(is_writing(store, sha("a")))
    assert_false(is_writing(store, sha("b")))
    var other = try_lock(store, sha("b"))
    assert_true(Bool(other.lock))
    var path = dir.at(".partial-" + sha("a") + ".lock")
    var text = read_text(path)
    assert_true(text.endswith(" " + zero_padded(START, 20) + "\n"))
    assert_equal(len(text.as_bytes()), 16 + 1 + 20 + 1 + 20 + 1)
    assert_equal(mode_of(path), 0o600)
    unlock(held, store)
    unlock(other, store)
    assert_equal(len(names(dir.path)), 0)
    assert_false(is_writing(store, sha("a")))


# Proves: another store's lock is held up to the second before it is `LOCK_STALE` seconds old and taken over at that second; a lock
# whose text is not a lock's (empty, no number, a number that is not one, no name) is taken over at once; the taken-over lock is
# the new writer's.
# Catches: a takeover a second early or late, a crashed writer's empty lock file that blocks an upload for ever, and a takeover
# that leaves the old text in place.
def test_a_stale_lock_and_a_lock_that_is_not_one_are_taken_over() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    var other = store_over(dir.path, clock)
    var lock = dir.at(".partial-" + sha("a") + ".lock")
    var dead = try_lock(other, sha("a"))
    assert_true(Bool(dead.lock))
    clock.set(START + LOCK_STALE - 1)
    assert_equal(_kind_of(try_lock(store, sha("a")).failure), Int(LockError.HELD))
    clock.set(START + LOCK_STALE)
    var mine = try_lock(store, sha("a"))
    assert_true(Bool(mine.lock))
    assert_true(read_text(lock).endswith(" " + zero_padded(START + LOCK_STALE, 20) + "\n"))
    # The old writer's release leaves the new writer's lock alone.
    unlock(dead, other)
    assert_true(exists(lock))
    unlock(mine, store)
    assert_false(exists(lock))
    var junk = List[String]()
    junk.append("")
    junk.append("no-number\n")
    junk.append("name abc\n")
    junk.append(" 5\n")
    junk.append("name 5 6x\n")
    for i in range(len(junk)):
        write_text(lock, junk[i])
        var taken = try_lock(store, sha("a"))
        assert_true(Bool(taken.lock), junk[i])
        unlock(taken, store)


# Proves: a writer that read a lock as stale and finds, when it comes to take it, that another writer has made a fresh lock since,
# does not remove it: it is refused (`HELD`), the fresh lock's text is as it was, no file of the takeover is left, and the writer
# that made it refreshes and goes on.
# Catches: a takeover that removes whatever is at the lock's name, which takes a live writer's lock and lets two writers append to
# one partial upload.
def test_a_takeover_never_removes_a_lock_made_since_it_was_judged_stale() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var lock = dir.at(".partial-" + sha("a") + ".lock")
    var fresh = lock_text("live-writer", START + LOCK_STALE + 5)
    var late = faulty_over(dir.path, clock)
    late.fs.after_read = FaultyFs.REPLACE
    late.fs.hook_path = lock
    late.fs.fresh = fresh
    var first = store_over(dir.path, clock)
    var dead = try_lock(first, sha("a"))
    assert_true(Bool(dead.lock))
    clock.set(START + LOCK_STALE + 5)
    late.fs.armed = True
    var refused = try_lock(late, sha("a"))
    assert_equal(_kind_of(refused.failure), Int(LockError.HELD))
    assert_equal(read_text(lock), fresh)
    var left = names(dir.path)
    assert_equal(len(left), 1)
    assert_equal(left[0], ".partial-" + sha("a") + ".lock")
    assert_false(is_writing(late, sha("a")))
    unlock(dead, first)
    assert_equal(read_text(lock), fresh)


# Proves: a stale lock that is removed by another writer after this one read it is not an error: the takeover finds nothing to move
# and the lock is made.
# Catches: a takeover that fails the upload with a store failure because the stale lock was taken away first.
def test_a_stale_lock_removed_meanwhile_is_made_again() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var lock = dir.at(".partial-" + sha("a") + ".lock")
    var late = faulty_over(dir.path, clock)
    late.fs.after_read = FaultyFs.REMOVE
    late.fs.hook_path = lock
    var first = store_over(dir.path, clock)
    var dead = try_lock(first, sha("a"))
    assert_true(Bool(dead.lock))
    clock.set(START + LOCK_STALE)
    late.fs.armed = True
    var mine = try_lock(late, sha("a"))
    assert_true(Bool(mine.lock))
    assert_true(exists(lock))
    unlock(mine, late)
    assert_false(exists(lock))
    unlock(dead, first)


# Proves: a lock that cannot be examined is a store failure, not a refusal: the lock path is a directory (reading it fails), and
# the directory of the store is gone (making it fails).
# Catches: a failure of the disk answered as another writer's lock, which a client retries for ever.
def test_a_lock_that_cannot_be_examined_or_made_is_a_store_failure() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    make_dir(dir.at(".partial-" + sha("a") + ".lock"))
    var examined = try_lock(store, sha("a"))
    assert_equal(_kind_of(examined.failure), Int(LockError.STORE))
    assert_false(is_writing(store, sha("a")), "a failed lock is not held")
    remove_tree(dir.path)
    var made = try_lock(store, sha("b"))
    assert_equal(_kind_of(made.failure), Int(LockError.STORE))


# Proves: a lock whose link fails for a reason other than a taken name is a store failure naming the lock, and the writer holds
# nothing: no lock, no mark that the upload is being written, and no file of the attempt.
# Catches: a failed link answered as another writer's lock, which a client retries for ever, or one that leaves the attempt's file.
def test_a_lock_that_cannot_be_linked_is_a_store_failure_and_leaves_no_file() raises:
    var dir = Scratch()
    var store = faulty_over(dir.path, UnixClock.fixed(START))
    store.fs.link_fails = True
    var lock = dir.at(".partial-" + sha("a") + ".lock")

    var refused = try_lock(store, sha("a"))

    assert_equal(_kind_of(refused.failure), Int(LockError.STORE))
    assert_equal(String(refused.failure.value()), lock + ": Input/output error (os error 5)")
    assert_false(is_writing(store, sha("a")))
    assert_equal(len(names(dir.path)), 0)


# Proves: a lock name found taken whose lock is gone when it is read is made again: the writer takes the lock as if it had been free.
# Catches: a writer that answers "held" or a store failure for a lock that ended between its link and its read.
def test_a_lock_that_ends_as_it_is_found_taken_is_made_again() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var lock = dir.at(".partial-" + sha("a") + ".lock")
    var first = store_over(dir.path, clock)
    var other = try_lock(first, sha("a"))
    assert_true(Bool(other.lock))
    var late = faulty_over(dir.path, clock)
    late.fs.vanish_on_taken = True

    var mine = try_lock(late, sha("a"))

    assert_true(Bool(mine.lock))
    assert_true(late.fs.vanished)
    assert_true(read_text(lock).startswith(late.token))
    unlock(mine, late)
    assert_false(exists(lock))
    unlock(other, first)


# Proves: a stale lock that cannot be moved out of its name (a directory is where the takeover puts it) is a store failure naming the
# lock, not a refusal and not a takeover, the stale lock stays, and the writer holds nothing after it.
# Catches: a failed takeover answered as another writer's lock, which a client retries for ever, or as a lock taken while the stale
# one is still there.
def test_a_stale_lock_that_cannot_be_moved_is_a_store_failure() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var first = store_over(dir.path, clock)
    var late = store_over(dir.path, clock)
    var lock = dir.at(".partial-" + sha("a") + ".lock")
    var dead = try_lock(first, sha("a"))
    assert_true(Bool(dead.lock))
    var stale = read_text(lock)
    clock.set(START + LOCK_STALE)
    make_dir(lock + "." + late.token + "-" + zero_padded(late.next_upload, 20) + ".stale")
    var refused = try_lock(late, sha("a"))
    assert_equal(_kind_of(refused.failure), Int(LockError.STORE))
    assert_true(String(refused.failure.value()).startswith(lock + ": "))
    assert_equal(read_text(lock), stale)
    assert_false(is_writing(late, sha("a")))
    unlock(dead, first)


# Proves: a refresh writes the second of the clock into the lock (once for each second: the same second is no second write), keeping
# the writer's name; and a refresh is `HELD` when the lock file is gone or another writer's, which is what a writer whose lock was
# taken as stale finds, and a refresh of a lock whose file cannot be read is a store failure.
# Catches: a lock that is never refreshed and so is taken from a live writer, and a writer that goes on writing after another has
# taken its lock.
def test_a_refresh_keeps_the_lock_alive_and_finds_it_taken() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    var other = store_over(dir.path, clock)
    var path = dir.at(".partial-" + sha("a") + ".lock")
    var tried = try_lock(store, sha("a"))
    var mine = tried.lock.take()
    var made = read_text(path)
    mine.refresh(store)
    mine.refresh(store)
    assert_equal(read_text(path), made)
    clock.set(START + 20)
    mine.refresh(store)
    assert_equal(read_text(path), lock_text(mine.owner, START + 20))
    assert_equal(len(read_text(path).as_bytes()), len(made.as_bytes()))
    # Refreshed at 20: not stale at 49, stale at 50.
    clock.set(START + 20 + LOCK_STALE - 1)
    assert_equal(_kind_of(try_lock(other, sha("a")).failure), Int(LockError.HELD))
    clock.set(START + 20 + LOCK_STALE)
    var taken = try_lock(other, sha("a"))
    assert_true(Bool(taken.lock))
    clock.set(START + 100)
    assert_equal(_refresh_kind(mine, store), Int(LockError.HELD))
    unlock(taken, other)
    assert_equal(_refresh_kind(mine, store), Int(LockError.HELD))
    make_dir(path)
    clock.set(START + 200)
    assert_equal(_refresh_kind(mine, store), Int(LockError.STORE))
    mine^.release(store)


def _refresh_kind[F: StoreFs](mut lock: UploadLock, mut store: XcodeStore[F]) -> Int:
    """-1 for a refresh that was made, else the kind of the error it raised."""
    try:
        lock.refresh(store)
    except e:
        return Int(e.kind)
    return -1


# Proves: a refresh that finds the lock its own but cannot write it is a store failure, and the second it failed in is not recorded
# as refreshed: the next refresh writes again.
# Catches: a writer that goes on believing its lock is alive after the disk refused the refresh.
def test_a_refresh_that_cannot_write_the_lock_is_a_store_failure_and_is_tried_again() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = faulty_over(dir.path, clock)
    var path = dir.at(".partial-" + sha("a") + ".lock")
    var tried = try_lock(store, sha("a"))
    var mine = tried.lock.take()
    store.fs.refuse_write_at_start = True
    clock.set(START + 20)
    assert_equal(_refresh_kind(mine, store), Int(LockError.STORE))
    store.fs.refuse_write_at_start = False
    mine.refresh(store)
    assert_true(Bool(read_text(path).find(zero_padded(START + 20, 20))))
    mine^.release(store)


# Proves: a lock's text is the writer's name, a space, the second in twenty digits and a newline, so a refresh is a write of the
# same length.
# Catches: a refresh whose text is longer or shorter than the text it overwrites.
def test_a_lock_text_is_a_name_and_a_second_of_a_fixed_width() raises:
    assert_equal(lock_text("w", 7), "w 00000000000000000007\n")
    assert_equal(len(lock_text("w", 0xFFFFFFFFFFFFFFFF).as_bytes()), len(lock_text("w", 0).as_bytes()))
    assert_equal(zero_padded(123, 5), "00123")
    assert_equal(zero_padded(123456, 3), "123456")


# Proves: a lock is read as the Rust reads it: the text up to the first space is the name, the rest (its trailing whitespace
# trimmed) a `u64` that may begin with `+`; a text that is not UTF-8, has no space, no name or no number is no lock.
# Catches: a reader that takes a lock for another writer's that is not one, or refuses one that is.
def test_a_lock_is_read_as_the_rust_reads_a_number() raises:
    var read = parse_lock(bytes_of("w-1 5\n"))
    assert_true(Bool(read))
    assert_equal(read.value().owner, "w-1")
    assert_equal(read.value().written, 5)
    assert_equal(parse_lock(bytes_of("w +5 \r\n")).value().written, 5)
    assert_equal(parse_lock(bytes_of("w 18446744073709551615")).value().written, 0xFFFFFFFFFFFFFFFF)
    assert_false(Bool(parse_lock(bytes_of("w 18446744073709551616"))))
    assert_false(Bool(parse_lock(bytes_of("w 99999999999999999999"))))
    assert_false(Bool(parse_lock(bytes_of("w +"))))
    assert_false(Bool(parse_lock(bytes_of("w "))))
    assert_false(Bool(parse_lock(bytes_of("w-1"))))
    assert_false(Bool(parse_lock(bytes_of(" 5"))))
    assert_false(Bool(parse_lock(bytes_of("w 5x"))))
    var not_text = List[UInt8]()
    not_text.append(0xFF)
    assert_false(Bool(parse_lock(not_text)))


# Proves: a lock error writes as the Rust's text (another writer holds it; for a failure of the disk, the store error's) and two
# errors are equal when they are the same kind and failure.
# Catches: a refusal whose text says nothing, and a store failure that loses its path.
def test_a_lock_error_writes_itself_and_compares() raises:
    assert_equal(String(LockError.held()), "another writer holds the partial upload")
    var failed = LockError.of_store(StoreError.io("/x/a", FsError.os(2)))
    assert_equal(String(failed), "/x/a: No such file or directory (os error 2)")
    assert_true(failed == LockError.of_store(StoreError.io("/x/a", FsError.os(2))))
    assert_true(failed != LockError.of_store(StoreError.io("/x/b", FsError.os(2))))
    assert_true(failed != LockError.held())
    assert_true(LockError.held() == LockError.held())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
