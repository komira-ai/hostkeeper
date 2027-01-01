# =============================================================================
# test_xcode_put_dropped.mojo -- `PUT /v1/xcode/<sha256>` whose client goes away while the body streams (xcode_put.mojo)
# =============================================================================
#
# Ports `a_dropped_request_leaves_no_upload_and_frees_the_version` of crates/hostkeeper-coordinator/src/xcode_put_dropped_tests.rs.
#
# Differences from the Rust test: the Rust drops the handler's future while the body is pending, and the guards of its values clean up
# (`Partial`, `Reserved`); a handler here is not cancelled, and a client that goes away is a body that fails (the reader raises), so
# the test ends the body after one frame with a failure and asserts the same: no upload file, nothing stored or audited, the version
# free. Cancelling a handler is the transport's (step H11).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    ScriptedBody,
    good_push,
    listing,
    put_farm,
    puts,
    refusal,
    send_as_operator,
    whole,
)
from hostkeeper_coordinator_xcode.testing_store import joined


# Proves: a request whose body ends in a failure after one frame (the client went away) leaves no upload file in the store's
# directory, stores and audits nothing, and releases the version, so the next upload of it is taken.
# Catches: an upload file left on the disk by a client that disconnects mid-body, and a version reserved for ever by an upload nobody is
# writing.
def test_a_dropped_request_leaves_no_upload_and_frees_the_version() raises:
    var farm = put_farm()
    var body = ScriptedBody().data(ARCHIVE).fail()

    var got = send_as_operator(farm, good_push(ARCHIVE), body)

    assert_equal(got, refusal(400, "bad_request"))
    assert_true(body.polled, "the body was never read")
    assert_equal(joined(listing(farm)), "")
    assert_equal(len(puts(farm)), 0)
    assert_true(farm.xcode.store.value().reserve("27.2"), "the version stays reserved")
    farm.xcode.store.value().release("27.2")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
