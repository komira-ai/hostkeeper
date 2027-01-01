# =============================================================================
# test_xcode_list.mojo -- `Xcode.List` over the coordinator (xcode_service.mojo)
# =============================================================================
#
# Ports `list_without_a_store_says_it_is_not_configured_and_still_names_the_waiting_release`,
# `list_answers_the_archives_newest_first_with_the_waiting_release_and_the_keep`,
# `list_of_a_store_that_cannot_be_listed_is_store_failed`, `only_an_operator_may_list_or_remove` and
# `a_coordinator_without_a_store_has_no_taken_version` of crates/hostkeeper-coordinator/src/xcode_service_tests.rs.
#
# Differences from the Rust tests: a call is a free function over the `Core` and the `Xcode`, and its refusal is the number of the
# `XcodeRefusal`; `remove_clears_the_refusal_of_a_second_build_of_that_version` is in test_xcode_remove.mojo, and its last three lines (the
# alerts `xcode_version_taken` built of the refusals that stand) are built by `version_taken`, in the alerts package's xcode_alerts.mojo.
#
# New: `list_answers_the_partial_uploads_the_one_written_longest_ago_first`, `a_partial_upload_whose_record_cannot_be_read_is_left_out_of_the_list`,
# `the_store_of_a_farm_is_the_one_the_list_reads`, `a_directory_that_lists_the_archives_but_not_the_uploads_is_store_failed`,
# `a_partial_upload_last_written_before_the_epoch_is_listed_as_written_at_0`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.xcode import ListXcodeRequest, XcodeRefusal

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import SELF
from hostkeeper_coordinator_xcode.testing_service import (
    AT,
    FarmXcode,
    Farm,
    list_refusal,
    remove_refusal,
    WHY,
)
from hostkeeper_coordinator_xcode.testing_store import (
    FaultyFs,
    START,
    Scratch,
    make_dir,
    remove_tree,
    sha,
    write_text,
    written_ago,
)
from hostkeeper_coordinator_xcode.testing_xcode import release
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_xcode.xcode_partial import UploadRecord, append_upload, begin_upload, upload_file_of, upload_record_path
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_service import XcodeRefused, xcode_list, xcode_taken
from hostkeeper_coordinator_xcode.xcode_store import XcodeStore, bytes_of
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeRelease

comptime _R = XcodeRefusal


# Proves: a coordinator with no Xcode store answers `List` with `configured` false, no archive, no keep and no size limit, and still
# names the release the list holds that the (empty) store lacks, the newest release and not a beta.
# Catches: a `List` that fails without a store, or one that loses the waiting release.
def test_list_without_a_store_says_it_is_not_configured_and_still_names_the_waiting_release() raises:
    var farm = Farm()
    var xcode = FarmXcode(MemoryReleases(), NoXcodeStore())
    var list = List[XcodeRelease]()
    list.append(release("27.3", "27C30", Channel.RELEASE))
    list.append(release("27.4", "27D40", Channel.BETA))
    xcode.known.keep(list)
    var answer = xcode_list(farm.world.rig.c.core, xcode, caller(), ListXcodeRequest())
    assert_false(answer.configured)
    assert_equal(len(answer.archives), 0)
    assert_equal(len(answer.uploads), 0)
    assert_equal(answer.keep, 0)
    assert_equal(answer.max_bytes, 0)
    assert_true(Bool(answer.waiting))
    assert_equal(answer.waiting.value().version, "27.3")
    assert_equal(answer.waiting.value().build, "27C30")
    assert_equal(answer.waiting.value().requires_macos, "26.6")


# Proves: with a store, `List` answers the archives newest release first with their build, size, uploader and time, `configured` true,
# the store's size limit, the release the list holds that the store lacks, and a `keep` of 1 while no group keeps Xcode and the largest
# `xcode_keep` once one does.
# Catches: archives in the order they were stored, a size or uploader left out, a keep of 0 (the store keeps at least the release just
# pushed), or a keep that is not the largest of the groups.
def test_list_answers_the_archives_newest_first_with_the_waiting_release_and_the_keep() raises:
    var farm = Farm()
    var older = farm.add("27.1", "27A10")
    var newer = farm.add("27.2", "27B20")
    var list = List[XcodeRelease]()
    list.append(release("27.3", "27C30", Channel.RELEASE))
    farm.xcode.known.keep(list)
    for round in range(2):
        var answer = xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest())
        assert_true(answer.configured)
        assert_equal(len(answer.archives), 2)
        assert_equal(answer.archives[0].sha256, newer.sha256)
        assert_equal(answer.archives[0].version, "27.2")
        assert_equal(answer.archives[0].build, "27B20")
        assert_equal(answer.archives[0].size_bytes, newer.size)
        assert_equal(answer.archives[0].uploaded_by, "uploader")
        assert_equal(answer.archives[0].uploaded_at_unix, AT)
        assert_equal(answer.archives[1].sha256, older.sha256)
        assert_equal(answer.archives[1].version, "27.1")
        assert_equal(answer.archives[1].build, "27A10")
        assert_equal(answer.waiting.value().version, "27.3")
        assert_equal(answer.max_bytes, 1 << 20)
        assert_equal(len(answer.uploads), 0)
        assert_equal(answer.keep, UInt32(1) if round == 0 else UInt32(3))
        if round == 0:
            farm.group_keeping("alpha", 3)
            farm.group_keeping("beta", 2)


# Proves: a store whose directory can no longer be listed makes `List` `store_failed`.
# Catches: a failed listing told as an empty store.
def test_list_of_a_store_that_cannot_be_listed_is_store_failed() raises:
    var farm = Farm()
    remove_tree(farm.dir)
    assert_equal(list_refusal(farm.world.rig.c.core, farm.xcode, caller()), _R.XCODE_REFUSAL_STORE_FAILED)


# Proves: a CI token is `forbidden` and no token `unauthorized` at both calls, before the request is read: nothing is removed and no
# entry is written.
# Catches: a call that reaches the store for a caller that is no operator.
def test_only_an_operator_may_list_or_remove() raises:
    var farm = Farm()
    var archive = farm.add("27.1", "27A10")
    var audited = len(farm.world.audit())
    assert_equal(list_refusal(farm.world.rig.c.core, farm.xcode, Caller.ci()), _R.XCODE_REFUSAL_FORBIDDEN)
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, Caller.ci(), archive.sha256, String(WHY)),
        _R.XCODE_REFUSAL_FORBIDDEN,
    )
    assert_equal(list_refusal(farm.world.rig.c.core, farm.xcode, Caller.anonymous()), _R.XCODE_REFUSAL_UNAUTHORIZED)
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, Caller.anonymous(), archive.sha256, String(WHY)),
        _R.XCODE_REFUSAL_UNAUTHORIZED,
    )
    var held = farm.held()
    assert_equal(len(held), 1)
    assert_equal(held[0], archive.sha256)
    assert_equal(len(farm.world.audit()), audited)


# Proves: an operator's list is no refusal, and a refusal writes its number and answers the refusal of that number.
# Catches: a refusal that loses its number on the way to the answer.
def test_an_operators_list_is_no_refusal_and_a_refusal_keeps_its_number() raises:
    var farm = Farm()
    assert_equal(list_refusal(farm.world.rig.c.core, farm.xcode, caller()), 0)
    var refused = XcodeRefused(_R.XCODE_REFUSAL_NO_STORE)
    assert_equal(String(refused), "xcode refusal " + String(_R.XCODE_REFUSAL_NO_STORE))
    assert_equal(refused.refusal().value, _R.XCODE_REFUSAL_NO_STORE)


# Proves: a coordinator with no store has no refusal of a second build standing.
# Catches: an alert raised on a coordinator that cannot refuse an upload.
def test_a_coordinator_without_a_store_has_no_taken_version() raises:
    var xcode = FarmXcode(MemoryReleases(), NoXcodeStore())
    assert_equal(len(xcode_taken(xcode)), 0)


# Proves: `List` answers the partial uploads the store holds, the one written longest ago first, with what they received, their whole
# size, who started them and when they were last written.
# Catches: an upload missing from the answer, or one whose received bytes or time are another's.
def test_list_answers_the_partial_uploads_the_one_written_longest_ago_first() raises:
    var farm = Farm()
    begin_upload(farm.xcode.store.value(), sha("a"), UploadRecord("27.5", "27E1", 100, "ci-ops"))
    begin_upload(farm.xcode.store.value(), sha("b"), UploadRecord("27.6", "27F1", 200, "ci-dev"))
    var file_a = append_upload(farm.xcode.store.value(), sha("a"))
    file_a.write_all(bytes_of("abc"))
    var file_b = append_upload(farm.xcode.store.value(), sha("b"))
    file_b.write_all(bytes_of("defgh"))
    written_ago(upload_file_of(farm.xcode.store.value(), sha("b")), 500)
    written_ago(upload_file_of(farm.xcode.store.value(), sha("a")), 100)
    var answer = xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest())
    assert_equal(len(answer.uploads), 2)
    assert_equal(answer.uploads[0].sha256, sha("b"))
    assert_equal(answer.uploads[0].version, "27.6")
    assert_equal(answer.uploads[0].build, "27F1")
    assert_equal(answer.uploads[0].received_bytes, 5)
    assert_equal(answer.uploads[0].size_bytes, 200)
    assert_equal(answer.uploads[0].started_by, "ci-dev")
    assert_equal(answer.uploads[0].last_write_unix, START - 500)
    assert_equal(answer.uploads[1].sha256, sha("a"))
    assert_equal(answer.uploads[1].received_bytes, 3)
    assert_equal(answer.uploads[1].last_write_unix, START - 100)


# Proves: a partial upload whose record cannot be read is left out of the list, and the archives and the other uploads are listed.
# Catches: a damaged record that makes the whole list fail, or one that is listed as an upload.
def test_a_partial_upload_whose_record_cannot_be_read_is_left_out_of_the_list() raises:
    var farm = Farm()
    begin_upload(farm.xcode.store.value(), sha("a"), UploadRecord("27.5", "27E1", 100, "ci-ops"))
    begin_upload(farm.xcode.store.value(), sha("b"), UploadRecord("27.6", "27F1", 200, "ci-dev"))
    write_text(upload_record_path(farm.xcode.store.value(), sha("a")), "not a record")
    var answer = xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest())
    assert_equal(len(answer.uploads), 1)
    assert_equal(answer.uploads[0].sha256, sha("b"))


# Proves: the store the farm lists is the one its archives were stored in, with no archive before any is stored.
# Catches: a farm whose store is not the one a call reads.
def test_the_store_of_a_farm_is_the_one_the_list_reads() raises:
    var farm = Farm()
    assert_equal(len(xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest()).archives), 0)
    _ = farm.add("27.1", "27A10")
    assert_equal(len(xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest()).archives), 1)


# Proves: a store whose directory lists once and then fails is `store_failed` at the list of the uploads in progress, the archives having
# been listed already.
# Catches: a `List` that answers the archives alone, and says nothing of the partial uploads it could not read.
def test_a_directory_that_lists_the_archives_but_not_the_uploads_is_store_failed() raises:
    var farm = Farm()
    var dir = Scratch().at("faulty")
    make_dir(dir)
    var xcode = Xcode[MemoryReleases, NoXcodeStore, FaultyFs](MemoryReleases(), NoXcodeStore()).with_store(
        XcodeStore[FaultyFs].open(FaultyFs(), dir, 1024, 0)
    )
    xcode.store.value().fs.list_fails_after = 1
    assert_equal(list_refusal(farm.world.rig.c.core, xcode, caller()), _R.XCODE_REFUSAL_STORE_FAILED)


# Proves: a store whose directory lists the releases it holds and the archives and then fails is `store_failed` at the list of the
# uploads in progress.
# Catches: a `List` that answers the archives and says nothing of the partial uploads it could not read.
def test_a_directory_that_lists_twice_and_fails_at_the_uploads_is_store_failed() raises:
    var farm = Farm()
    var dir = Scratch().at("faulty-twice")
    make_dir(dir)
    var xcode = Xcode[MemoryReleases, NoXcodeStore, FaultyFs](MemoryReleases(), NoXcodeStore()).with_store(
        XcodeStore[FaultyFs].open(FaultyFs(), dir, 1024, 0)
    )
    xcode.store.value().fs.list_fails_after = 2
    assert_equal(list_refusal(farm.world.rig.c.core, xcode, caller()), _R.XCODE_REFUSAL_STORE_FAILED)
    assert_equal(xcode.store.value().fs.list_fails_after, 0)


# Proves: an upload whose last write is dated before 1970 is listed as written at second 0.
# Catches: a time that wraps to a huge unsigned number.
def test_a_partial_upload_last_written_before_the_epoch_is_listed_as_written_at_0() raises:
    var farm = Farm()
    begin_upload(farm.xcode.store.value(), sha("a"), UploadRecord("27.5", "27E1", 100, "ci-ops"))
    var file = append_upload(farm.xcode.store.value(), sha("a"))
    file.write_all(bytes_of("abc"))
    written_ago(upload_file_of(farm.xcode.store.value(), sha("a")), START + 1000)
    var answer = xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest())
    assert_equal(len(answer.uploads), 1)
    assert_equal(answer.uploads[0].last_write_unix, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
