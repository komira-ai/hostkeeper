# =============================================================================
# test_xcode_put_range.mojo -- the upload that resumes: the query, a part with `Content-Range`, the partial upload and its lock
# (xcode_put_range.mojo)
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/xcode_put_range_tests.rs: `the_query_says_none_then_partial_then_held`,
# `the_query_takes_the_operators_bearer_alone`, `parts_are_appended_and_the_last_stores_the_archive`,
# `the_partial_upload_is_private_and_its_record_says_what_it_is`, `a_part_at_the_wrong_offset_is_refused_with_the_bytes_held`,
# `a_length_or_a_range_that_does_not_fit_is_bad_request`, `the_checks_of_the_put_refuse_a_part_before_any_byte_is_kept`,
# `too_large_is_judged_by_the_size_of_the_archive`, `a_partial_upload_of_another_size_version_or_build_is_not_continued`,
# `a_whole_file_that_is_not_the_named_digest_is_refused_and_removed`, `a_cut_off_part_keeps_the_bytes_it_wrote`,
# `a_stalled_part_keeps_its_bytes_and_frees_its_lock`, `a_second_writer_of_a_partial_upload_is_refused_partial_locked`,
# `a_lock_not_refreshed_for_thirty_seconds_is_taken_over` and `a_part_is_store_failed_when_the_lock_cannot_be_examined`.
#
# Not ported: `a_range_that_is_not_text_is_bad_request` (a header that is not UTF-8 cannot reach komira's `String` map: the transport's,
# step H11). Differences: the `Content-Range` of two headers reaches the handler joined by `, ` (komira's one value per name), and is
# refused as no range; no time passes for a stalled part (the scripted body fails as the server's idle wait does); the lock clock is
# the store's `UnixClock`, moved with `set`.
#
# New: `test_an_xcode_upload_resumed_at_a_byte_offset_completes` (the step's required test: a push cut off, the query that says how
# much is held, and the push of the rest), `a_content_range_is_read_as_the_rust_reads_it`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from http_core.codec.types import HttpMethod, HttpRequest

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.text_bytes import text_of
from hostkeeper_coordinator_store.fake import audit_failure
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    OTHER,
    Answer,
    ScriptedBody,
    SIZE,
    answer,
    files_of,
    good_push,
    listing,
    lock_name,
    part_body,
    part_request,
    partial_names,
    path_of,
    put_farm,
    puts,
    query_of,
    query_text,
    ranged,
    read_file,
    refusal,
    request_for,
    send,
    send_as_operator,
    sha_of,
    uri_push,
    whole,
)
from hostkeeper_coordinator_xcode.testing_service import Farm
from hostkeeper_coordinator_xcode.testing_store import exists, joined, make_dir, mode_of, read_text, store_over
from hostkeeper_coordinator_xcode.testing_xcode import release
from hostkeeper_coordinator_xcode.xcode_fs import join
from hostkeeper_coordinator_xcode.xcode_partial import LOCK_STALE, lock_upload
from hostkeeper_coordinator_xcode.xcode_put_range import Range, parse
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease


def _held_bytes(farm: Farm) raises -> String:
    """The bytes the partial upload of `ARCHIVE` holds, as text."""
    return text_of(read_file(join(farm.dir, partial_names()[0])))


def _send(mut farm: Farm, req: HttpRequest, mut body: ScriptedBody) -> Answer:
    return send_as_operator(farm, req, body)


def _state(state: String, received: Int, size: Int) -> Answer:
    return answer(200, '{"received":' + String(received) + ',"size":' + String(size) + ',"state":"' + state + '"}')


def _part(mut farm: Farm, first: Int, end: Int) raises -> Answer:
    var body = part_body(first, end)
    return send_as_operator(farm, part_request(first, end), body)


def _query(mut farm: Farm, sha256: String) -> Answer:
    var body = ScriptedBody()
    return send_as_operator(farm, query_of(sha256), body)


def _without_any_upload(farm: Farm, what: String) raises:
    assert_equal(joined(listing(farm)), "", what)


# Proves: the query answers `none` with 0 and 0 for an archive the store knows nothing of, `partial` with the bytes held and the size the
# upload was started with once a part is stored, and `held` with the archive's size once it is stored.
# Catches: a query that cannot tell a resumable upload from nothing, one that answers the bytes of another upload, and one that does
# not say an archive is held already.
def test_the_query_says_none_then_partial_then_held() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    assert_equal(_query(farm, sha), _state("none", 0, 0))

    assert_equal(_part(farm, 0, 10).status, 202)
    assert_equal(_query(farm, sha), _state("partial", 10, SIZE))
    assert_equal(_query(farm, sha_of(OTHER)), _state("none", 0, 0))

    assert_equal(_part(farm, 10, SIZE).status, 201)
    assert_equal(_query(farm, sha), _state("held", SIZE, SIZE))


# Proves: the query takes the operator's bearer alone, by the checks of the `PUT` in their order: a client certificate is 403
# `forbidden`, no token and a CI token are 401 `unauthorized`, and a path that is not a SHA-256 and `/upload` is 400 `bad_request`; any
# other `GET` of the store's path is still 405.
# Catches: a query that tells a host, an unauthenticated caller or CI what the store holds.
def test_the_query_takes_the_operators_bearer_alone() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var body = ScriptedBody()
    assert_equal(send(farm, query_of(sha), body, caller(), True, List[XcodeId]()), refusal(403, "forbidden"))
    assert_equal(send(farm, query_of(sha), body, Caller.anonymous(), False, List[XcodeId]()), refusal(401, "unauthorized"))
    assert_equal(send(farm, query_of(sha), body, Caller.ci(), False, List[XcodeId]()), refusal(401, "unauthorized"))
    var paths = List[String]()
    paths.append("/v1/xcode/upload")
    paths.append("/v1/xcode/" + String(sha[byte=1:]) + "/upload")
    paths.append("/v1/xcode/" + sha.upper() + "/upload")
    paths.append("/v1/xcode/" + sha + "/uploads")
    for i in range(len(paths)):
        var got = _send(farm, request_for(HttpMethod.get(), paths[i]), body)
        # The last path does not end in `/upload`: it is the `GET` of the store's path as before.
        if paths[i].endswith("/uploads"):
            assert_equal(got, refusal(405, "method_not_allowed"), paths[i])
        else:
            assert_equal(got, refusal(400, "bad_request"), paths[i])
    _without_any_upload(farm, "the queries")


# Proves: three parts send an archive: the first two are 202 with the bytes held after each, the last is 201 with the archive's
# SHA-256, version, build and size; the store then holds exactly the bytes sent beside its record, with no partial upload, no record of
# one and no lock left, and the audit holds one `xcode_put`.
# Catches: a part that is not appended where the last one ended, a partial upload left after the archive is stored, a lock left
# behind, and an upload in parts that is not audited like one in a single request.
def test_parts_are_appended_and_the_last_stores_the_archive() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)

    assert_equal(_part(farm, 0, 10), answer(202, '{"received":10}'))
    assert_equal(_held_bytes(farm), String(String(ARCHIVE)[byte=:10]))
    assert_equal(joined(listing(farm)), joined(partial_names()))
    assert_equal(_part(farm, 10, 20), answer(202, '{"received":20}'))
    assert_equal(_held_bytes(farm), String(String(ARCHIVE)[byte=:20]))
    assert_equal(len(puts(farm)), 0)
    var last = _part(farm, 20, SIZE)

    assert_equal(last, answer(201, '{"build":"27B52","sha256":"' + sha + '","size":29,"version":"27.2"}'))
    assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), String(ARCHIVE))
    assert_equal(joined(listing(farm)), joined(files_of(sha)))
    var entries = puts(farm)
    assert_equal(len(entries), 1)
    assert_equal(entries[0].reason.value(), "Xcode 27.2 (27B52), sha256 " + sha + ", 29 bytes")
    assert_false(Bool(farm.xcode.release_waiting()))


# Proves: a partial upload's file and record are made with mode 0600, and its record holds the version, build and size of the first
# part and the name of the operator's token, exactly.
# Catches: a partial upload readable by other users of the host, and a record that does not say what the upload is or who started it.
def test_the_partial_upload_is_private_and_its_record_says_what_it_is() raises:
    var farm = put_farm()
    _ = _part(farm, 0, 10)
    var names = partial_names()
    for i in range(len(names)):
        assert_equal(mode_of(join(farm.dir, names[i])), 0o600, names[i])
    assert_equal(read_text(join(farm.dir, names[1])), '{"build":"27B52","by":"operator","size":29,"version":"27.2"}')


# Proves: a part that starts at another byte than the partial upload holds is 409 `offset_mismatch` with the bytes held, whether it
# starts before them (a part sent twice) or after them, and appends nothing; a first part that does not start at 0 is the same with 0
# held, and makes no partial upload.
# Catches: bytes appended at the wrong place, so that a resumed archive has a hole or a repeat, and an answer that does not say where
# to go on from.
def test_a_part_at_the_wrong_offset_is_refused_with_the_bytes_held() raises:
    var farm = put_farm()

    assert_equal(_part(farm, 5, 15), answer(409, '{"error":"offset_mismatch","received":0}'))
    assert_equal(joined(listing(farm)), "")

    _ = _part(farm, 0, 10)
    assert_equal(_part(farm, 0, 10), answer(409, '{"error":"offset_mismatch","received":10}'))
    assert_equal(_part(farm, 12, 20), answer(409, '{"error":"offset_mismatch","received":10}'))
    assert_equal(_held_bytes(farm), String(String(ARCHIVE)[byte=:10]))


def _with(range: String, length: Optional[String]) -> HttpRequest:
    """A push of the archive with the `Content-Range` `range` and the `Content-Length` `length`, if any."""
    var req = uri_push(sha_of(ARCHIVE), "27.2", "27B52")
    req.headers[String("content-range")] = range.copy()
    if length:
        req.headers[String("content-length")] = length.value()
    return req^


# Proves: a `Content-Length` that is not the range's length, and none at all, are 400 `bad_request` that make no partial upload, and
# every `Content-Range` that is not one `bytes <first>-<last>/<size>` of decimal numbers with `first <= last < size` is the same, as is
# a request with two.
# Catches: a part whose body is not the bytes its range names, which would be appended all the same, and a malformed range read as
# another.
def test_a_length_or_a_range_that_does_not_fit_is_bad_request() raises:
    var farm = put_farm()
    var no_length = Optional[String]()
    var cases = List[Tuple[String, Optional[String]]]()
    cases.append((String("bytes 0-9/29"), Optional[String]("9")))
    cases.append((String("bytes 0-9/29"), Optional[String]("11")))
    cases.append((String("bytes 0-9/29"), no_length))
    var ranges = List[String]()
    ranges.append("bytes 0-9")
    ranges.append("bytes 0-9/")
    ranges.append("bytes 0/29")
    ranges.append("bytes -9/29")
    ranges.append("bytes 10-9/29")
    ranges.append("bytes 0-29/29")
    ranges.append("bytes 0-9/*")
    ranges.append("bytes */29")
    ranges.append("bytes 0-9/29x")
    ranges.append("bytes 0-9 /29")
    ranges.append("bytes 0-+9/29")
    ranges.append("bytes 0-99999999999999999999/99999999999999999999")
    ranges.append("items 0-9/29")
    ranges.append("bytes  0-9/29")
    ranges.append("")
    # Two `Content-Range` lines reach the handler as one value joined by `, `.
    ranges.append("bytes 0-9/29, bytes 0-9/29")
    for i in range(len(ranges)):
        cases.append((ranges[i].copy(), Optional[String]("10")))
    for i in range(len(cases)):
        var body = part_body(0, 10)
        assert_equal(_send(farm, _with(cases[i][0], cases[i][1].copy()), body), refusal(400, "bad_request"), cases[i][0])
        _without_any_upload(farm, cases[i][0])


# Proves: the `Content-Range` is read exactly: `bytes <first>-<last>/<size>` of decimal numbers with `first <= last < size`.
# Catches: a range that takes a sign, a space, a number that does not fit 64 bits, or a last byte at or past the size.
def test_a_content_range_is_read_as_the_rust_reads_it() raises:
    assert_equal(parse("bytes 0-9/29").value(), Range(0, 9, 29))
    assert_equal(parse("bytes 28-28/29").value(), Range(28, 28, 29))
    assert_equal(parse("bytes 0-9/29").value().len(), 10)
    assert_equal(String(parse("bytes 3-4/5").value()), "bytes 3-4/5")
    assert_true(parse("bytes 0-18446744073709551614/18446744073709551615"))
    assert_false(parse("bytes 0-1/18446744073709551616"))
    assert_false(parse("bytes 9-9/9"))
    assert_false(parse("bytes 5-4/9"))
    assert_false(parse("bytes a-4/9"))
    assert_false(parse("bytes 1-4 9"))


# Proves: every check of the `PUT` runs before a part is taken, in its order, and leaves nothing of a partial upload: a client
# certificate is `forbidden`, no token `unauthorized`, a path that is not a SHA-256 and a query with a key too many `bad_request`, a
# release the list does not hold `not_listed`, an archive the store holds `already_held`, another build of its version
# `xcode_version_taken`, a release the store would remove at once `not_kept`.
# Catches: a part that skips a check the whole upload makes, and so stores what a whole upload would have been refused.
def test_the_checks_of_the_put_refuse_a_part_before_any_byte_is_kept() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var body = part_body(0, 10)
    assert_equal(send(farm, part_request(0, 10), body, caller(), True, List[XcodeId]()), refusal(403, "forbidden"))
    assert_equal(send(farm, part_request(0, 10), body, Caller.anonymous(), False, List[XcodeId]()), refusal(401, "unauthorized"))
    var short = ranged(String(sha[byte=1:]), "27.2", "27B52", 0, 10, SIZE)
    assert_equal(_send(farm, short, body), refusal(400, "bad_request"))
    var extra = part_request(0, 10)
    extra.query_string += "&extra=1"
    assert_equal(_send(farm, extra, body), refusal(400, "bad_request"))
    assert_equal(_send(farm, ranged(sha, "27.2", "27B99", 0, 10, SIZE), body), refusal(409, "not_listed"))
    _without_any_upload(farm, "the refused parts")

    # The store holds 27.2 (27B52): the same bytes, the release, and another build of it.
    var first = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), first).status, 201)
    var held = joined(listing(farm))
    assert_equal(_part(farm, 0, 10), refusal(409, "already_held"))
    var list = List[XcodeRelease]()
    list.append(release("27.2", "27B52", Channel.RELEASE))
    list.append(release("27.2", "27B53", Channel.RELEASE))
    list.append(release("27.1", "27B40", Channel.RELEASE))
    farm.xcode.known.keep(list)
    assert_equal(_send(farm, ranged(sha_of(OTHER), "27.2", "27B53", 0, 10, SIZE), body), refusal(409, "xcode_version_taken"))
    # 27.1 is older than the one release the store keeps and no host has it installed.
    assert_equal(_send(farm, ranged(sha_of(OTHER), "27.1", "27B40", 0, 10, SIZE), body), refusal(409, "not_kept"))
    assert_equal(joined(listing(farm)), held)
    assert_false(body.polled, "a body was read")


# Proves: the size a part's `Content-Range` names is what `too_large` judges against `--xcode-max-bytes`, not the length of the part: a
# 10 byte part of a 30 byte archive is 413 `too_large` under a cap of 29, and a part of an archive of exactly the cap is taken.
# Catches: a cap that is applied to each part, so that an archive of any size is taken in parts, and one that refuses an archive of the
# cap's size.
def test_too_large_is_judged_by_the_size_of_the_archive() raises:
    var farm = put_farm(29)
    var body = part_body(0, 10)
    var capped = ranged(sha_of(ARCHIVE), "27.2", "27B52", 0, 10, 30)
    assert_equal(_send(farm, capped, body), refusal(413, "too_large"))
    assert_equal(_part(farm, 0, 10).status, 202)


# Proves: a partial upload is continued only by a request that says the same size, version and build: another size, another version
# and another build are each 409 `partial_differs`, and the partial upload still holds what it held and goes on from it with the right
# request.
# Catches: bytes of one release appended to a partial upload of another, and a partial upload that a different request replaces.
def test_a_partial_upload_of_another_size_version_or_build_is_not_continued() raises:
    var farm = put_farm()
    var list = List[XcodeRelease]()
    list.append(release("27.2", "27B52", Channel.RELEASE))
    list.append(release("27.2", "27B53", Channel.RELEASE))
    list.append(release("27.1", "27B40", Channel.RELEASE))
    farm.xcode.known.keep(list)
    _ = _part(farm, 0, 10)
    var sha = sha_of(ARCHIVE)
    var differs = refusal(409, "partial_differs")
    var body = part_body(10, 20)

    assert_equal(_send(farm, ranged(sha, "27.2", "27B52", 10, 20, 30), body), differs)
    assert_equal(_send(farm, ranged(sha, "27.1", "27B40", 10, 20, SIZE), body), differs)
    assert_equal(_send(farm, ranged(sha, "27.2", "27B53", 10, 20, SIZE), body), differs)

    assert_equal(_held_bytes(farm), String(String(ARCHIVE)[byte=:10]))
    assert_equal(_part(farm, 10, 20), answer(202, '{"received":20}'))


# Proves: the last part's whole file is hashed: bytes that are not the path's SHA-256 are 400 `digest_mismatch`, and the partial upload,
# its record and its lock are gone, nothing is stored and nothing is audited, so that the next try starts from 0.
# Catches: an archive stored under a SHA-256 its bytes do not have because the parts were written by an earlier request, and a corrupt
# partial upload that every later try continues.
def test_a_whole_file_that_is_not_the_named_digest_is_refused_and_removed() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var tampered = String("the bytes of an Xcode archivX")
    var first = ScriptedBody().data(String(tampered[byte=:10]))
    assert_equal(_send(farm, ranged(sha, "27.2", "27B52", 0, 10, SIZE), first).status, 202)
    var last = ScriptedBody().data(String(tampered[byte=10:]))

    var got = _send(farm, ranged(sha, "27.2", "27B52", 10, SIZE, SIZE), last)

    assert_equal(got, refusal(400, "digest_mismatch"))
    _without_any_upload(farm, "a file of other bytes")
    assert_equal(len(puts(farm)), 0)
    assert_equal(_query(farm, sha), _state("none", 0, 0))
    assert_equal(_part(farm, 0, 10), answer(202, '{"received":10}'))


# Proves: a request that is cut off keeps what it wrote, synced: a body that fails after 4 bytes, one that ends after 5 of 10, and one
# that has 2 bytes more than its range are each 400 `bad_request` with the bytes before the fault held, and a part from there goes on and
# stores the archive.
# Catches: a partial upload that is removed when its request fails, which is every resume's reason to be, and bytes written that the next
# request does not start after.
def test_a_cut_off_part_keeps_the_bytes_it_wrote() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var text = String(ARCHIVE)
    var bad = refusal(400, "bad_request")

    var failing = ScriptedBody().data(String(text[byte=:4])).fail()
    assert_equal(_send(farm, ranged(sha, "27.2", "27B52", 0, 10, SIZE), failing), bad)
    assert_equal(_held_bytes(farm), String(text[byte=:4]))
    assert_equal(_query(farm, sha), _state("partial", 4, SIZE))

    var short = ScriptedBody().data(String(text[byte=4:9]))
    assert_equal(_send(farm, ranged(sha, "27.2", "27B52", 4, 14, SIZE), short), bad)
    assert_equal(_held_bytes(farm), String(text[byte=:9]))

    var long = ScriptedBody().data(String(text[byte=9:19])).data("xy")
    assert_equal(_send(farm, ranged(sha, "27.2", "27B52", 9, 19, SIZE), long), bad)
    assert_equal(_held_bytes(farm), String(text[byte=:19]))

    assert_equal(_part(farm, 19, SIZE).status, 201)
    assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), text)


# Proves: a body that stalls for more than the wait after some bytes is 400 `bad_request`, and the bytes it gave are held.
# Catches: a stalled part that holds the lock for ever, and one whose bytes are lost.
def test_a_stalled_part_keeps_its_bytes_and_frees_its_lock() raises:
    var farm = put_farm()
    var stalled = ScriptedBody().data(String(String(ARCHIVE)[byte=:4])).stall()

    assert_equal(_send(farm, part_request(0, 10), stalled), refusal(400, "bad_request"))

    assert_equal(_held_bytes(farm), String(String(ARCHIVE)[byte=:4]))
    assert_equal(joined(listing(farm)), joined(partial_names()))


# Proves: while another store over the directory (another coordinator) holds the partial upload's lock, a part is 409 `partial_locked`
# and keeps nothing, and a request of the same coordinator for an archive it is already writing is the same, where a part of another
# archive of the version in progress is `upload_in_progress`; once the lock is released the part is taken.
# Catches: two writers appending to one partial upload, and a refusal for a lock that the client cannot tell from an upload of the
# version.
def test_a_second_writer_of_a_partial_upload_is_refused_partial_locked() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var locked = refusal(409, "partial_locked")
    var other = store_over(farm.dir, farm.xcode.store.value().clock)

    var held = lock_upload(other, sha)
    assert_equal(_part(farm, 0, 10), locked)
    assert_equal(joined(listing(farm)), lock_name())
    held^.release(other)
    assert_equal(_part(farm, 0, 10).status, 202)

    # A request of this coordinator, while another of its own writes the same archive.
    var writing = lock_upload(farm.xcode.store.value(), sha)
    assert_true(farm.xcode.store.value().reserve("27.2"))
    assert_equal(_part(farm, 10, 20), locked)
    writing^.release(farm.xcode.store.value())
    assert_equal(_part(farm, 10, 20), refusal(409, "upload_in_progress"))
    farm.xcode.store.value().release("27.2")
    assert_equal(_held_bytes(farm), String(String(ARCHIVE)[byte=:10]))
    assert_equal(_part(farm, 10, 20).status, 202)


# Proves: a lock another store made is taken over once it has gone `LOCK_STALE` seconds of the clock without a refresh and not before:
# at one second short of it the part is `partial_locked`, at it the part is taken, and the lock is gone after it.
# Catches: a writer that died with its lock and blocks the upload for ever, and a takeover of a lock whose writer is alive.
def test_a_lock_not_refreshed_for_thirty_seconds_is_taken_over() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var clock = farm.xcode.store.value().clock.copy()
    var other = store_over(farm.dir, clock)
    var dead = lock_upload(other, sha)
    var made = clock.now()

    clock.set(made + LOCK_STALE - 1)
    assert_equal(_part(farm, 0, 10), refusal(409, "partial_locked"))
    clock.set(made + LOCK_STALE)
    assert_equal(_part(farm, 0, 10), answer(202, '{"received":10}'))
    assert_equal(joined(listing(farm)), joined(partial_names()))
    dead^.release(other)


# Proves: a part is 500 `store_failed`, not `partial_locked`, when the lock cannot be examined (the lock's path is a directory), and
# keeps nothing.
# Catches: a failure of the disk told to the client as another writer's lock, which it would retry for ever.
def test_a_part_is_store_failed_when_the_lock_cannot_be_examined() raises:
    var farm = put_farm()
    make_dir(join(farm.dir, lock_name()))

    assert_equal(_part(farm, 0, 10), refusal(500, "store_failed"))

    assert_equal(joined(listing(farm)), lock_name())


# Proves: an upload resumed at a byte offset completes: a push of the whole archive is cut off after 12 bytes (its body fails), the
# query says `partial` with the 12 bytes received, a push from byte 12 to the end stores the archive, whose file equals the original
# bytes and whose record is held (the query says `held`, the store lists it, one `xcode_put` is audited), and no partial upload stays.
# Catches: a resume that starts again from 0, one that appends at the wrong byte so that the file is not the original, and a finished
# upload whose record is not held.
def test_an_xcode_upload_resumed_at_a_byte_offset_completes() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var cut = ScriptedBody().data(String(String(ARCHIVE)[byte=:12])).fail()
    assert_equal(_send(farm, ranged(sha, "27.2", "27B52", 0, SIZE, SIZE), cut), refusal(400, "bad_request"))
    assert_equal(_query(farm, sha), _state("partial", 12, SIZE))

    var rest = _part(farm, 12, SIZE)

    assert_equal(rest, answer(201, '{"build":"27B52","sha256":"' + sha + '","size":29,"version":"27.2"}'))
    assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), String(ARCHIVE))
    assert_equal(_query(farm, sha), _state("held", SIZE, SIZE))
    var archives = farm.xcode.store.value().archives()
    assert_equal(len(archives), 1)
    assert_equal(archives[0].sha256, sha)
    assert_equal(archives[0].size, UInt64(SIZE))
    assert_equal(joined(listing(farm)), joined(files_of(sha)))
    assert_equal(len(puts(farm)), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
