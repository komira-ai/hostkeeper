# =============================================================================
# test_xcode_put_kept.mojo -- `PUT /v1/xcode/<sha256>` of a release the store would remove at once (xcode_put.mojo)
# =============================================================================
#
# Ports the four tests of crates/hostkeeper-coordinator/src/xcode_put_kept_tests.rs: `an_upload_older_than_the_kept_releases_is_refused_and_stores_nothing`,
# `a_newer_release_landed_while_the_body_streamed_makes_the_upload_not_kept`, `an_older_release_is_stored_when_nothing_newer_is_held`
# and `an_older_release_a_mac_reports_installed_is_stored`.
#
# Differences from the Rust tests: the Xcode ids a Mac reports installed (`xcodes_installed`, of the fleet's kept reports: the
# maintenance package's) are the `installed` argument of the call, where the Rust test makes a heartbeat with a maintenance report.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    Landing,
    OTHER,
    ScriptedBody,
    files_of,
    land_text,
    listing,
    put_farm,
    puts,
    read_file,
    refusal,
    send,
    send_as_operator,
    sha_of,
    uri_push,
    whole,
)
from hostkeeper_coordinator_groups.text_bytes import text_of
from hostkeeper_coordinator_xcode.testing_service import xcode_id
from hostkeeper_coordinator_xcode.testing_store import exists, joined
from hostkeeper_coordinator_xcode.xcode_fs import join
from hostkeeper_coordinator_xcode.xcode_version import XcodeId


# Proves: with the store holding 27.2 and no group keeping Xcode (the store keeps one release), a push of 27.1, which the list holds as
# a release, is a 409 `not_kept` whose body is never read; the store is as it was (27.2's two files alone) and no `xcode_put` entry is
# audited.
# Catches: an upload of a release that the prune removes in the same request, after the body was received, stored and audited.
def test_an_upload_older_than_the_kept_releases_is_refused_and_stores_nothing() raises:
    var farm = put_farm()
    land_text(farm.dir, OTHER, "27.2", "27B52")
    var body = whole(ARCHIVE)

    var got = send_as_operator(farm, uri_push(sha_of(ARCHIVE), "27.1", "27B40"), body)

    assert_equal(got, refusal(409, "not_kept"))
    assert_false(body.polled, "the body was read")
    assert_equal(joined(listing(farm)), joined(files_of(sha_of(OTHER))))
    assert_equal(len(puts(farm)), 0)


# Proves: a newer release committed while the body of an older one streamed makes the older one a 409 `not_kept` at the commit: it is
# neither stored nor audited and its partial is removed; the newer archive stands.
# Catches: a commit that trusts the check made before the body was read, and so stores a release the prune removes at once.
def test_a_newer_release_landed_while_the_body_streamed_makes_the_upload_not_kept() raises:
    var farm = put_farm()
    var body = whole(ARCHIVE)
    body.landing = Optional[Landing](Landing(farm.dir, OTHER, "27.2", "27B52"))

    var got = send_as_operator(farm, uri_push(sha_of(ARCHIVE), "27.1", "27B40"), body)

    assert_equal(got, refusal(409, "not_kept"))
    assert_equal(joined(listing(farm)), joined(files_of(sha_of(OTHER))))
    assert_equal(len(puts(farm)), 0)


# Proves: the same push of 27.1 is stored when the store holds nothing newer.
# Catches: a refusal that applies to every older release rather than to those the store would remove.
def test_an_older_release_is_stored_when_nothing_newer_is_held() raises:
    var farm = put_farm()
    var body = whole(ARCHIVE)

    assert_equal(send_as_operator(farm, uri_push(sha_of(ARCHIVE), "27.1", "27B40"), body).status, 201)

    assert_equal(joined(listing(farm)), joined(files_of(sha_of(ARCHIVE))))


# Proves: with the store holding 27.2 and no group keeping Xcode, a push of 27.1 is stored when a Mac's report names 27.1 (27B40)
# installed: the answer is 201, the store holds the pushed bytes under their SHA-256, both releases stay (27.2's files and 27.1's), and
# one `xcode_put` is audited.
# Catches: a `not_kept` check that does not read the Xcodes the Macs report, which refuses a release a Mac runs once a newer one is
# held.
def test_an_older_release_a_mac_reports_installed_is_stored() raises:
    var farm = put_farm()
    land_text(farm.dir, OTHER, "27.2", "27B52")
    var installed = List[XcodeId]()
    installed.append(xcode_id("27.1", "27B40"))
    var body = whole(ARCHIVE)

    var got = send(farm, uri_push(sha_of(ARCHIVE), "27.1", "27B40"), body, caller(), False, installed)

    assert_equal(got.status, 201)
    assert_equal(len(listing(farm)), 4)
    var sha = sha_of(ARCHIVE)
    for name in [sha + ".json", sha + ".xip", sha_of(OTHER) + ".json", sha_of(OTHER) + ".xip"]:
        assert_true(exists(join(farm.dir, name)), name)
    assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), String(ARCHIVE))
    assert_equal(len(puts(farm)), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
