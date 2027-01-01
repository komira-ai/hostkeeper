# =============================================================================
# test_xcode_put_range_finish.mojo -- the end of an upload that resumes: the lock kept while the file is hashed, a partial upload that
# holds every byte, and what a refused commit leaves (xcode_put_range.mojo)
# =============================================================================
#
# Ports the three tests of crates/hostkeeper-coordinator/src/xcode_put_range_finish_tests.rs: `a_lock_taken_while_the_file_is_hashed_stops_the_commit`,
# `a_partial_upload_that_holds_every_byte_is_committed_by_any_part` and `a_failed_commit_of_the_last_part_keeps_the_bytes`.
#
# Differences from the Rust tests: the time that passes while the last block is hashed is the scripted body's end (the clock of the
# store moves `LOCK_STALE` seconds and another coordinator's store takes the lock as stale), as the Rust closure does; a body that is
# never read (a partial upload that holds every byte takes none) is asserted by the body's `polled`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_groups.text_bytes import text_of
from hostkeeper_coordinator_store.fake import audit_failure
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    ScriptedBody,
    SIZE,
    Theft,
    answer,
    listing,
    lock_name,
    part_body,
    part_request,
    partial_names,
    put_farm,
    puts,
    query_of,
    ranged,
    read_file,
    refusal,
    send_as_operator,
    sha_of,
)
from hostkeeper_coordinator_xcode.testing_store import exists, joined, store_over
from hostkeeper_coordinator_xcode.xcode_fs import join


def _state(state: String, received: Int, size: Int) -> String:
    return '{"received":' + String(received) + ',"size":' + String(size) + ',"state":"' + state + '"}'


# Proves: the lock is refreshed while the whole file is hashed: a writer whose lock another coordinator took as stale (the clock passed
# `LOCK_STALE` seconds since its last refresh, which is what a hash that takes long amounts to) is 409 `partial_locked` and commits
# nothing, where a writer that holds its lock commits; the bytes stay, and once the other writer lets go a request commits them.
# Catches: a hash that runs under a lock that has gone stale, whose writer then stores the archive and removes the partial upload under
# another coordinator's request.
def test_a_lock_taken_while_the_file_is_hashed_stops_the_commit() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var first = part_body(0, 10)
    assert_equal(send_as_operator(farm, part_request(0, 10), first).status, 202)
    var clock = farm.xcode.store.value().clock.copy()
    # The body has given its last byte: the hash is next, and the time passes.
    var last = part_body(10, SIZE)
    last.theft = Optional[Theft](Theft(store_over(farm.dir, clock), clock.copy(), sha))

    var answered = send_as_operator(farm, ranged(sha, "27.2", "27B52", 10, SIZE, SIZE), last)

    assert_equal(answered, refusal(409, "partial_locked"))
    assert_equal(len(puts(farm)), 0)
    assert_equal(len(farm.xcode.store.value().archives()), 0)
    var kept = partial_names()
    kept.append(lock_name())
    assert_equal(joined(listing(farm)), joined(kept))
    assert_equal(text_of(read_file(join(farm.dir, partial_names()[0]))), String(ARCHIVE))

    var lock = last.theft.value().lock.take()
    lock^.release(last.theft.value().other)
    var again = part_body(SIZE - 1, SIZE)
    assert_equal(send_as_operator(farm, part_request(SIZE - 1, SIZE), again).status, 201)
    assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), String(ARCHIVE))


# Proves: a partial upload that holds every byte (the request that wrote the last of them was cut off before the answer) is committed by
# a part that names any of the archive: the last byte again, or the first part, whose body is not read; the archive is stored, audited
# once, and the partial upload is gone.
# Catches: a full partial upload that every request refuses as `offset_mismatch` with `received` the whole size, which only a removal
# clears.
def test_a_partial_upload_that_holds_every_byte_is_committed_by_any_part() raises:
    for n in range(2):
        var first = SIZE - 1 if n == 0 else 0
        var end = SIZE if n == 0 else 10
        var farm = put_farm()
        var sha = sha_of(ARCHIVE)
        var cut = ScriptedBody().data(ARCHIVE).fail()
        var refused = send_as_operator(farm, ranged(sha, "27.2", "27B52", 0, SIZE, SIZE), cut)
        assert_equal(refused.status, 400, String(n))
        assert_equal(joined(listing(farm)), joined(partial_names()), String(n))
        var probe = ScriptedBody()
        assert_equal(send_as_operator(farm, query_of(sha), probe).body, _state("partial", SIZE, SIZE), String(n))

        var body = part_body(first, end)
        var got = send_as_operator(farm, part_request(first, end), body)

        assert_equal(got.status, 201, String(n) + ": " + String(got))
        assert_false(body.polled, "the body of a full partial upload is not read")
        assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), String(ARCHIVE), String(n))
        assert_equal(len(puts(farm)), 1, String(n))
        var names = partial_names()
        for i in range(len(names)):
            assert_false(exists(join(farm.dir, names[i])), String(n) + ": " + names[i] + " is gone")


# Proves: a commit that fails (here the audit line cannot be appended) leaves the partial upload with all its bytes, the answer is the
# commit's (503 `audit_unavailable`), nothing is stored, and the query still says `partial` with the whole size, so that the bytes are
# not sent again.
# Catches: a momentary failure of the audit or the store that discards a complete upload and forces the whole archive to be sent again.
def test_a_failed_commit_of_the_last_part_keeps_the_bytes() raises:
    var farm = put_farm()
    var first = part_body(0, 10)
    assert_equal(send_as_operator(farm, part_request(0, 10), first).status, 202)
    farm.world.rig.fake.refuse(audit_failure())
    var last = part_body(10, SIZE)

    var got = send_as_operator(farm, part_request(10, SIZE), last)

    assert_equal(got, refusal(503, "audit_unavailable"))
    assert_equal(joined(listing(farm)), joined(partial_names()))
    assert_equal(len(farm.xcode.store.value().archives()), 0)
    var probe = ScriptedBody()
    assert_equal(send_as_operator(farm, query_of(sha_of(ARCHIVE)), probe).body, _state("partial", SIZE, SIZE))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
