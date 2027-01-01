# =============================================================================
# test_xcode_put_refused.mojo -- `PUT /v1/xcode/<sha256>`: a release held or taken, a body that is wrong or breaks, and a commit that
# cannot be made (xcode_put.mojo)
# =============================================================================
#
# Ports `a_release_the_store_holds_is_refused_already_held`, `a_second_build_under_a_held_version_is_refused_and_recorded`, `a_push_prunes_the_releases_the_store_no_longer_keeps`, `a_body_that_is_not_its_paths_digest_is_refused_and_frees_the_version`, `a_broken_body_is_refused_and_its_partial_removed`, `a_stalled_body_is_refused_and_its_partial_removed`, `a_second_upload_of_a_version_in_progress_is_refused`, `what_landed_while_the_body_streamed_is_checked_again_at_the_commit`, `an_upload_that_cannot_be_audited_is_refused_and_stores_nothing`, `a_commit_that_fails_is_refused_store_failed_and_leaves_no_upload`, `without_a_store_the_path_is_not_found` of crates/hostkeeper-coordinator/src/xcode_put_tests.rs (the other tests of that file are test_xcode_put.mojo's).
# Not ported and differences: as in test_xcode_put.mojo.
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


# Proves: a release the store already holds is a 409 `already_held`, whether it is pushed again as the same bytes, as other bytes, or
# as other bytes of the release that has the same SHA-256 as the held archive; the store's two files stay as they were and no second
# upload is audited.
# Catches: a second archive of a release, one archive stored under two releases, and a push that replaces what is held.
def test_a_release_the_store_holds_is_refused_already_held() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    var first = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), first).status, 201)
    var kept = joined(listing(farm))
    assert_equal(kept, joined(files_of(sha)))
    var pushes = List[HttpRequest]()
    pushes.append(good_push(ARCHIVE))
    pushes.append(good_push(OTHER))
    pushes.append(uri_push(sha, "27.1", "27B40"))
    for i in range(len(pushes)):
        var body = whole(ARCHIVE if i != 1 else OTHER)
        assert_equal(send_as_operator(farm, pushes[i], body), refusal(409, "already_held"), String(i))
        assert_equal(joined(listing(farm)), kept, String(i))
    assert_equal(len(puts(farm)), 1)
    assert_equal(len(farm.xcode.store.value().taken()), 0)


# Proves: a second build under a version the store holds is a 409 `xcode_version_taken`, stores nothing, and stands as the
# coordinator's record of a refused build (what the alert `xcode_version_taken` is derived from).
# Catches: two builds under one version, a refusal that leaves no alert, and an alert naming the wrong build.
def test_a_second_build_under_a_held_version_is_refused_and_recorded() raises:
    var farm = put_farm()
    var list = feed()
    list.append(release("27.2", "27B53", Channel.RELEASE))
    farm.xcode.known.keep(list)
    var first = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), first).status, 201)
    var kept = joined(listing(farm))
    assert_equal(len(xcode_taken(farm.xcode)), 0)

    var body = whole(OTHER)
    var got = send_as_operator(farm, uri_push(sha_of(OTHER), "27.2", "27B53"), body)

    assert_equal(got, refusal(409, "xcode_version_taken"))
    assert_equal(joined(listing(farm)), kept)
    var taken = xcode_taken(farm.xcode)
    assert_equal(len(taken), 1)
    assert_equal(taken[0], Taken("27.2", "27B52", "27B53"))
    assert_equal(len(puts(farm)), 1)


# Proves: a push that leaves the store with more releases than it keeps (one, while no group keeps Xcode) prunes the older one: only the
# newest release's two files stay, both pushes are audited as `xcode_put`, and the older archive's removal is one `xcode_remove` entry
# by `coordinator` that names the release and the SHA-256 as pruned.
# Catches: a push that does not prune, a prune that removes the release just pushed, and a removal that is not audited.
def test_a_push_prunes_the_releases_the_store_no_longer_keeps() raises:
    var farm = put_farm()
    var older = whole(OTHER)
    assert_equal(send_as_operator(farm, uri_push(sha_of(OTHER), "27.1", "27B40"), older).status, 201)
    assert_equal(joined(listing(farm)), joined(files_of(sha_of(OTHER))))

    var newer = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), newer).status, 201)

    assert_equal(joined(listing(farm)), joined(files_of(sha_of(ARCHIVE))))
    assert_equal(len(puts(farm)), 2)
    var removals = farm.removals()
    assert_equal(len(removals), 1)
    assert_equal(removals[0].by, "coordinator")
    assert_equal(removals[0].reason.value(), "pruned: Xcode 27.1 (27B40), sha256 " + sha_of(OTHER))


# Proves: a body whose SHA-256 is not the path's is a 400 `digest_mismatch`, the partial upload is removed, and the version is free for
# the push that follows, which is stored.
# Catches: an archive stored under a name that is not its digest, a partial file left behind, and a version reserved by an upload that
# failed.
def test_a_body_that_is_not_its_paths_digest_is_refused_and_frees_the_version() raises:
    var farm = put_farm()
    var wrong = whole(ARCHIVE)
    _refuse(farm, "the digest of other bytes", good_push(OTHER), wrong, 400, "digest_mismatch")
    var right = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), right).status, 201)


# Proves: a body that fails after it has begun, and one that fails at once, are each a 400 `bad_request` that leaves nothing in the
# store's directory.
# Catches: a partial upload left when the client goes away, and a failed body taken as complete.
def test_a_broken_body_is_refused_and_its_partial_removed() raises:
    var farm = put_farm()
    var after_data = ScriptedBody().data(ARCHIVE).fail()
    _refuse(farm, "after data", good_push(ARCHIVE), after_data, 400, "bad_request")
    var at_once = ScriptedBody().fail()
    _refuse(farm, "at once", good_push(ARCHIVE), at_once, 400, "bad_request")


# Proves: a body that gives some bytes and then nothing for more than the wait is a 400 `bad_request` and its partial upload is removed.
# Catches: an upload that waits for ever on a client that has stopped sending, and a partial file left by it.
def test_a_stalled_body_is_refused_and_its_partial_removed() raises:
    var farm = put_farm()
    var stalled = ScriptedBody().data(ARCHIVE).stall()
    _refuse(farm, "a stalled body", good_push(ARCHIVE), stalled, 400, "bad_request")


# Proves: while an upload of a version is in progress another push of the version is a 409 `upload_in_progress` that stores nothing, and
# once the first is over the push is taken.
# Catches: two uploads of one version that run at once, and a reservation that outlives its upload.
def test_a_second_upload_of_a_version_in_progress_is_refused() raises:
    var farm = put_farm()
    assert_true(farm.xcode.store.value().reserve("27.2"))
    var busy = whole(ARCHIVE)
    _refuse(farm, "a busy version", good_push(ARCHIVE), busy, 409, "upload_in_progress")
    farm.xcode.store.value().release("27.2")
    var free = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), free).status, 201)


# Proves: what the store holds is read again when the upload is committed: another build of the version committed while the body
# streamed is a 409 `xcode_version_taken`, and the same release committed meanwhile is a 409 `already_held`; the push is neither stored
# nor audited, its partial is removed, and the archive committed meanwhile stands untouched.
# Catches: two archives of one release by two pushes that raced, and a commit that trusts the check made before the body was read.
def test_what_landed_while_the_body_streamed_is_checked_again_at_the_commit() raises:
    var builds = List[String]()
    builds.append("27B53")
    builds.append("27B52")
    var codes = List[String]()
    codes.append("xcode_version_taken")
    codes.append("already_held")
    for i in range(2):
        var farm = put_farm()
        var body = whole(ARCHIVE)
        body.landing = Optional[Landing](Landing(farm.dir, OTHER, "27.2", builds[i]))
        assert_equal(send_as_operator(farm, good_push(ARCHIVE), body), refusal(409, codes[i]), builds[i])
        assert_equal(joined(listing(farm)), joined(files_of(sha_of(OTHER))), builds[i])
        assert_equal(len(puts(farm)), 0, builds[i])


# Proves: an upload whose audit line cannot be appended is a 503 `audit_unavailable` that stores nothing and leaves the release waiting.
# Catches: an archive stored that the audit does not say, and an audit failure answered as success or as a bad request.
def test_an_upload_that_cannot_be_audited_is_refused_and_stores_nothing() raises:
    var farm = put_farm()
    farm.world.rig.fake.refuse(audit_failure())
    var body = whole(ARCHIVE)
    _refuse(farm, "a full audit", good_push(ARCHIVE), body, 503, "audit_unavailable")
    assert_equal(len(farm.xcode.store.value().archives()), 0)
    assert_true(Bool(farm.xcode.release_waiting()))


# Proves: when the archive cannot be committed after its audit line is written, the answer is a 500 `store_failed`, the upload file is
# removed, and no archive is held.
# Catches: a failed commit answered as success, and an upload file left in the directory.
def test_a_commit_that_fails_is_refused_store_failed_and_leaves_no_upload() raises:
    var farm = put_farm()
    var sha = sha_of(ARCHIVE)
    make_dir(join(farm.dir, sha + ".json"))
    var body = whole(ARCHIVE)

    assert_equal(send_as_operator(farm, good_push(ARCHIVE), body), refusal(500, "store_failed"))

    var left = listing(farm)
    for i in range(len(left)):
        assert_false(left[i].startswith(".upload-"), left[i])
        assert_false(left[i].endswith(".xip"), left[i])
    assert_equal(len(farm.xcode.store.value().archives()), 0)


# Proves: a coordinator without `--xcode-dir` has no such route: the push is a 404.
# Catches: a route that answers without a store to put the archive in.
def test_without_a_store_the_path_is_not_found() raises:
    var farm = put_farm()
    var xcode = Xcode[MemoryReleases, NoXcodeStore, RealFs](MemoryReleases(), NoXcodeStore())
    var body = whole(ARCHIVE)
    var got = answered(xcode_put(farm.world.rig.c.core, xcode, caller(), False, List[XcodeId](), good_push(ARCHIVE), body))
    assert_equal(got, refusal(404, "not_found"))
    assert_false(body.polled)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
