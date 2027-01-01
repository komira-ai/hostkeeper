# =============================================================================
# test_xcode_put.mojo -- `PUT /v1/xcode/<sha256>`: a good push, and each refusal with what it leaves in the store (xcode_put.mojo)
# =============================================================================
#
# (The tests from `a_release_the_store_holds_is_refused_already_held` on are test_xcode_put_refused.mojo's.)
# Ports `a_good_push_is_stored_listed_audited_and_clears_the_waiting_alert`, `only_put_is_answered`,
# `a_client_certificate_is_refused_even_with_a_valid_token`, `a_caller_without_the_operators_token_is_refused_before_the_body_is_read`,
# `a_path_that_is_not_a_sha256_is_refused`, `the_query_names_exactly_a_version_and_a_build`,
# `a_declared_length_over_the_cap_is_refused_unread_and_one_at_the_cap_is_stored`,
# `a_streamed_body_over_the_cap_is_refused_and_its_partial_removed`, `a_release_the_list_does_not_hold_is_refused_not_listed`,
# `an_unreadable_list_is_refused_store_failed`, `a_store_that_cannot_be_read_or_written_is_refused_store_failed`,
# `a_write_or_a_flush_that_fails_is_refused_store_failed` (the write; the file has no buffer to flush),
# `a_release_the_store_holds_is_refused_already_held`, `a_second_build_under_a_held_version_is_refused_and_recorded`,
# `a_push_prunes_the_releases_the_store_no_longer_keeps`, `a_body_that_is_not_its_paths_digest_is_refused_and_frees_the_version`,
# `a_broken_body_is_refused_and_its_partial_removed`, `a_stalled_body_is_refused_and_its_partial_removed`,
# `a_second_upload_of_a_version_in_progress_is_refused`, `what_landed_while_the_body_streamed_is_checked_again_at_the_commit`,
# `an_upload_that_cannot_be_audited_is_refused_and_stores_nothing`, `a_commit_that_fails_is_refused_store_failed_and_leaves_no_upload`
# and `without_a_store_the_path_is_not_found` of crates/hostkeeper-coordinator/src/xcode_put_tests.rs.
#
# Not ported: `the_connection_is_held_while_the_body_streams` (`ConnectionWaits` is an HTTP/2 transport concern: step H11's),
# `a_body_in_frames_with_trailers_is_stored_whole` as such (the trailers frame is the transport's, H11; the frames are ported as
# `a_body_in_several_frames_is_stored_whole`), `the_token_is_in_no_log_line` (the handler is given a resolved `Caller`: it never sees a
# bearer; the logger has no capture here). The alert halves of the first and the fifteenth (the alerts `xcode_release_waiting` and
# `xcode_version_taken`) are asserted in the alerts package's test_alerts_xcode_put.mojo; what the handler leaves for them
# (`release_waiting`, `xcode_taken`) is asserted here.
# Differences: the caller and the client certificate are arguments of the call; a token the coordinator does not know and a header that
# is not a bearer are the transport's, and reach the handler as `Caller.anonymous()`; no time passes for a stalled body (the scripted
# body fails as the server's idle wait does).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.xcode import ListXcodeRequest

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_store.fake import audit_failure
from http_core.codec.types import HttpMethod, HttpRequest
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    Answer,
    FailingSink,
    OTHER,
    ROOMY,
    SIXTEEN,
    ScriptedBody,
    Landing,
    answer,
    answered,
    feed,
    files_of,
    good_push,
    listing,
    path_of,
    put_farm,
    puts,
    query_text,
    read_file,
    refusal,
    request_for,
    send,
    send_as_operator,
    sha_of,
    uri_push,
    whole,
)
from hostkeeper_coordinator_groups.text_bytes import text_of
from hostkeeper_coordinator_xcode.testing_service import Farm, pruned_reason
from hostkeeper_coordinator_xcode.testing_store import joined, make_dir, remove_file, remove_tree, write_text
from hostkeeper_coordinator_xcode.testing_xcode import release
from hostkeeper_coordinator_xcode.xcode_fs import RealFs, join
from hostkeeper_coordinator_xcode.xcode_known import KnownError, KnownReleases, MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_xcode.xcode_put import xcode_put
from hostkeeper_coordinator_xcode.xcode_service import xcode_list, xcode_taken
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import Taken, UPLOAD, XcodeStore
from hostkeeper_coordinator_xcode.xcode_upload import STORE_FAILED, Stop, receive
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease


def _untouched(farm: Farm, what: String) raises:
    """The store's directory is empty and the audit holds no upload."""
    assert_equal(joined(listing(farm)), "", what)
    assert_equal(len(puts(farm)), 0, what)


def _refuse(mut farm: Farm, what: String, req: HttpRequest, mut body: ScriptedBody, status: Int, code: String) raises:
    """`req` is answered `status` with the error `code`, and nothing of it is left."""
    assert_equal(send_as_operator(farm, req, body), refusal(status, code), what)
    _untouched(farm, what)


def _created(sha256: String, size: Int) -> Answer:
    return answer(201, '{"build":"27B52","sha256":"' + sha256 + '","size":' + String(size) + ',"version":"27.2"}')


# Proves: a push of a release the list holds, by the operator, is stored (the archive holds exactly the bytes sent, beside its record),
# listed by the store with the token's name, answered 201 with its SHA-256, version, build and size, audited once as `xcode_put` by the
# token's name with the release, the SHA-256 and the size as the reason, and the release is no longer the one waited for.
# Catches: an archive stored under a name other than its SHA-256, one stored without its record, a store that does not say the release
# is held, an upload with no audit line or two, and an audit line that names no archive.
def test_a_good_push_is_stored_listed_audited_and_clears_the_waiting_alert() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    assert_equal(farm.xcode.release_waiting().value().id.version.as_str(), "27.2")
    var body = whole(ARCHIVE)

    var got = send_as_operator(farm, good_push(ARCHIVE), body)

    assert_equal(got, _created(sha, ARCHIVE.byte_length()))
    assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), String(ARCHIVE))
    assert_equal(joined(listing(farm)), joined(files_of(sha)))
    var archives = farm.xcode.store.value().archives()
    assert_equal(len(archives), 1)
    assert_equal(archives[0].sha256, sha)
    assert_equal(archives[0].id.version.as_str(), "27.2")
    assert_equal(archives[0].id.build, "27B52")
    assert_equal(archives[0].size, UInt64(ARCHIVE.byte_length()))
    assert_equal(archives[0].by, "operator")
    assert_false(Bool(farm.xcode.release_waiting()))
    var listed = xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest())
    assert_equal(len(listed.archives), 1)
    assert_equal(listed.archives[0].sha256, sha)
    assert_equal(listed.archives[0].version, "27.2")
    assert_equal(listed.archives[0].build, "27B52")
    assert_equal(listed.archives[0].uploaded_by, "operator")
    assert_false(Bool(listed.waiting))
    var entries = puts(farm)
    assert_equal(len(entries), 1)
    assert_equal(entries[0].by, "operator")
    assert_false(Bool(entries[0].api_token))
    assert_equal(entries[0].reason.value(), "Xcode 27.2 (27B52), sha256 " + sha + ", 29 bytes")


# Proves: a push that arrives as several data frames is stored as the frames' bytes in order, and hashed over the same sequence.
# Catches: a copy that stops at the first frame, and a digest taken over a different sequence than the file's.
def test_a_body_in_several_frames_is_stored_whole() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var body = ScriptedBody().data("the bytes of ").data("an Xcode ").data("archive")
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), body), _created(sha, ARCHIVE.byte_length()))
    assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), String(ARCHIVE))


# Proves: only `PUT` is answered: any other method on the path, as the operator, is a 405 `method_not_allowed` and stores nothing.
# Catches: an upload taken from a `POST`, and a route that answers a read of the store to a caller on the private listener.
def test_only_put_is_answered() raises:
    var farm = put_farm()
    var methods = List[HttpMethod]()
    methods.append(HttpMethod.get())
    methods.append(HttpMethod.head())
    methods.append(HttpMethod.post())
    methods.append(HttpMethod.delete())
    methods.append(HttpMethod.patch())
    for i in range(len(methods)):
        var req = request_for(methods[i], path_of(sha_of(ARCHIVE)), query_text("27.2", "27B52"))
        var body = whole(ARCHIVE)
        _refuse(farm, methods[i].name(), req, body, 405, "method_not_allowed")


# Proves: a request that presents a client certificate is a 403 `forbidden`, as the operator and as nobody, and stores nothing.
# Catches: a host certificate that may upload, and a token that is honoured beside a certificate.
def test_a_client_certificate_is_refused_even_with_a_valid_token() raises:
    var farm = put_farm()
    for i in range(2):
        var who = caller() if i == 0 else Caller.anonymous()
        var body = whole(ARCHIVE)
        assert_equal(send(farm, good_push(ARCHIVE), body, who, True, List[XcodeId]()), refusal(403, "forbidden"), String(i))
        _untouched(farm, String(i))


# Proves: no token and CI's token are each a 401 `unauthorized`, and the body is never asked for a frame.
# Catches: an upload read before the caller is known, and a token check that lets CI upload.
def test_a_caller_without_the_operators_token_is_refused_before_the_body_is_read() raises:
    var farm = put_farm()
    for i in range(2):
        var who = Caller.anonymous() if i == 0 else Caller.ci()
        var body = whole(ARCHIVE)
        assert_equal(send(farm, good_push(ARCHIVE), body, who, False, List[XcodeId]()), refusal(401, "unauthorized"), String(i))
        assert_false(body.polled, "the body was read")
        _untouched(farm, String(i))


# Proves: a path that is not the prefix and 64 lowercase hex characters (too short, upper case, a character outside hex, a further
# segment, a traversal, nothing) is a 400 `bad_request` and stores nothing.
# Catches: an archive named by a path that is not its SHA-256, and a path with a segment below it that reaches another file of the
# directory.
def test_a_path_that_is_not_a_sha256_is_refused() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var paths = List[String]()
    paths.append("/v1/xcode/" + String(sha[byte=:63]))
    paths.append("/v1/xcode/" + sha.upper())
    paths.append("/v1/xcode/" + String(sha[byte=:63]) + "g")
    paths.append("/v1/xcode/" + sha + "/x")
    paths.append("/v1/xcode/../" + sha)
    paths.append("/v1/xcode/")
    for i in range(len(paths)):
        var body = whole(ARCHIVE)
        _refuse(farm, paths[i], request_for(HttpMethod.put(), paths[i], query_text("27.2", "27B52")), body, 400, "bad_request")


# Proves: the query must be exactly `version` and `build`, each once, with a version of dot-separated numbers and a build of one to 32
# letters, digits and dots: no query, a missing key, another key, a repeated key, a pair without a value, an empty pair, an empty
# value, a version that is not numbers, a percent escape and a build with another character or past 32 bytes are each a 400
# `bad_request` that stores nothing.
# Catches: a release named by something other than the query, a duplicate key whose first or last wins, a value decoded into
# something the grammar refused, and a build too long for a record.
def test_the_query_names_exactly_a_version_and_a_build() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var queries = List[String]()
    queries.append("")
    queries.append("version=27.2")
    queries.append("build=27B52")
    queries.append("version=27.2&build=27B52&other=1")
    queries.append("version=27.2&version=27.2&build=27B52")
    queries.append("version=27.2&build=27B52&build=27B52")
    queries.append("version=27.2&build")
    queries.append("version=27.2&&build=27B52")
    queries.append("version=&build=27B52")
    queries.append("version=27.2&build=")
    queries.append("version=27.x&build=27B52")
    queries.append("version=27%2E2&build=27B52")
    queries.append("version=27.2&build=27-B52")
    queries.append("version=27.2&build=27%42%35%32")
    queries.append("version=27.2&build=" + String("B") * 33)
    for i in range(len(queries)):
        var body = whole(ARCHIVE)
        _refuse(farm, queries[i], request_for(HttpMethod.put(), path_of(sha), queries[i]), body, 400, "bad_request")
    # The longest build there is, 32 bytes, is a release the list does not hold: the grammar took it.
    var body = whole(ARCHIVE)
    _refuse(farm, "32 bytes", request_for(HttpMethod.put(), path_of(sha), "version=27.2&build=" + String("B") * 32), body, 409, "not_listed")


# Proves: a `Content-Length` over the store's cap is a 413 `too_large` answered before the body is asked for a frame; an archive of
# exactly the cap, with its length declared, is stored.
# Catches: a cap read from the body instead of the header, a cap that refuses what it allows, and a refusal that has already started
# to write.
def test_a_declared_length_over_the_cap_is_refused_unread_and_one_at_the_cap_is_stored() raises:
    var farm = put_farm(16)
    var body = whole(SIXTEEN)
    var over = good_push(SIXTEEN)
    over.headers[String("content-length")] = String("17")
    assert_equal(send_as_operator(farm, over, body), refusal(413, "too_large"))
    assert_false(body.polled, "the body was read")
    _untouched(farm, "17 of 16")

    var at_cap = good_push(SIXTEEN)
    at_cap.headers[String("content-length")] = String("16")
    var again = whole(SIXTEEN)
    assert_equal(send_as_operator(farm, at_cap, again).status, 201)
    var sha = sha_of(SIXTEEN)
    assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), String(SIXTEEN))


# Proves: a body that passes the cap as it streams, with no `Content-Length` or one that cannot be read, is a 413 `too_large`, and the
# partial upload is removed.
# Catches: a cap enforced only by the header, a streamed body written whole before it is counted, and a partial file left behind.
def test_a_streamed_body_over_the_cap_is_refused_and_its_partial_removed() raises:
    var farm = put_farm(16)
    for i in range(2):
        var req = good_push(SIXTEEN)
        if i == 1:
            req.headers[String("content-length")] = String("many")
        var body = ScriptedBody().data("01234567").data("89abcdef").data("x")
        _refuse(farm, String(i), req, body, 413, "too_large")


# Proves: a release the list does not hold is a 409 `not_listed`, whether its version or its build is not listed, whether it is a beta
# of the list, or whether the list is empty; nothing is stored.
# Catches: a store that takes whatever an operator names, one that takes a beta, and a match on the version alone.
def test_a_release_the_list_does_not_hold_is_refused_not_listed() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var unlisted = List[String]()
    unlisted.append("27.3 27C1")
    unlisted.append("28.0 28A5")
    unlisted.append("27.2 27B53")
    for i in range(len(unlisted)):
        var parts = unlisted[i].split(" ")
        var body = whole(ARCHIVE)
        _refuse(farm, unlisted[i], uri_push(sha, String(parts[0]), String(parts[1])), body, 409, "not_listed")
    farm.xcode.known.keep(List[XcodeRelease]())
    var body = whole(ARCHIVE)
    _refuse(farm, "an empty list", good_push(ARCHIVE), body, 409, "not_listed")


struct Unreadable(KnownReleases):
    """A list the coordinator cannot read."""

    def __init__(out self):
        pass

    def keep(mut self, releases: List[XcodeRelease]) raises KnownError:
        pass

    def known(mut self) raises KnownError -> List[XcodeRelease]:
        raise KnownError("the list cannot be read")


# Proves: a list the coordinator cannot read is a 500 `store_failed` and stores nothing.
# Catches: an upload accepted because the list could not be checked.
def test_an_unreadable_list_is_refused_store_failed() raises:
    var farm = put_farm()
    var xcode = Xcode[Unreadable, NoXcodeStore, RealFs](Unreadable(), NoXcodeStore()).with_store(
        XcodeStore[RealFs].open(RealFs(), farm.dir, ROOMY, 0)
    )
    var body = whole(ARCHIVE)
    var got = answered(xcode_put(farm.world.rig.c.core, xcode, caller(), False, List[XcodeId](), good_push(ARCHIVE), body))
    assert_equal(got, refusal(500, "store_failed"))
    _untouched(farm, "the list")


# Proves: a store whose directory cannot be read is a 500 `store_failed`, and a name an upload file is to take that is already in the
# directory is the same: neither stores nor audits.
# Catches: an upload that goes on when the store cannot say what it holds, and one that overwrites a file of the directory it did not
# make.
def test_a_store_that_cannot_be_read_or_written_is_refused_store_failed() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var made = farm.xcode.store.value().upload_file(sha)
    var first = made.path.copy()
    _ = made^
    remove_file(first)
    var taken = String(UPLOAD) + sha + "-" + farm.xcode.store.value().token + "-1"
    write_text(join(farm.dir, taken), "")
    var body = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), body), refusal(500, "store_failed"))
    assert_equal(joined(listing(farm)), taken)
    remove_file(join(farm.dir, taken))

    remove_tree(farm.dir)
    var again = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), again), refusal(500, "store_failed"))
    assert_equal(len(puts(farm)), 0)


# Proves: a body whose bytes cannot be written to the upload file is refused 500 `store_failed` rather than taken as stored.
# Catches: a failed write of the upload that is ignored, so that a short file is committed under the digest of the whole.
def test_a_write_that_fails_is_refused_store_failed() raises:
    var body = whole(ARCHIVE)
    var sink = FailingSink()
    var refused = False
    try:
        _ = receive(body, sink, ROOMY)
    except stop:
        refused = stop.refusal == STORE_FAILED
    assert_true(refused)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
