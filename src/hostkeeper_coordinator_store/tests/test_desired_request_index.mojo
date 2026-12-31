# =============================================================================
# test_desired_request_index.mojo -- the release index and the repeated keys of a `POST /v1/desired` body.
# =============================================================================
#
# Written for the port: crates/hostkeeper-coordinator/src/desired.rs (`parse_request_noting`, `index_checked`) has its cases in the
# service tests of the fleet (`set_desired`), which are not ported here. These tests hold what the request reader does with the keys
# the Rust test files reach through the call: a body that names a release index, a body that names a key twice (its last value is
# read, as serde_json's map holds it), and the roles dropped from both maps (named once, sorted).
# =============================================================================

from crypto import hex_lower, sha256
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.desired import Desired, Requested
from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.testing import LEGACY, kbf_services

comptime INDEX = '{"version":1,"packages":{}}'


def _hex(c: String) -> String:
    var out = String()
    for _ in range(64):
        out += c
    return out^


def _sha(text: String) -> String:
    return hex_lower(Span(sha256(text.as_bytes())))


def _body(extra: String) -> String:
    return '{"service":"kbf","version":"1.0","min_up":{"storage":1,"frontend":1}' + extra + "}"


def _outcome(body: String) raises -> String:
    """The text of the error a body is refused with, or `read`."""
    var services = kbf_services()
    try:
        _ = Desired.parse_request_for(body, services, Optional[String](String(LEGACY)))
    except why:
        return String(why)
    return String("read")


def _kind(body: String) raises -> UInt8:
    var services = kbf_services()
    try:
        _ = Desired.parse_request_for(body, services, Optional[String](String(LEGACY)))
    except why:
        return why.kind
    return 255


# Proves: a body that names the release index and the SHA-256 of its text is read with the digest of the index kept and no
# package, and the release the state reports is that index (`Desired.release`), with no key of the request left in the state.
# Catches: a request that writes the index record itself, or a digest that is kept without being checked against the text.
def test_a_release_index_with_its_digest_is_kept_as_the_digest_alone() raises:
    var body = _body(
        ',"release_index":' + '"' + String(INDEX).replace('"', '\\"') + '","release_index_digest":"' + _sha(INDEX) + '"'
    )
    var requested = Desired.parse_request_for(body, kbf_services(), Optional[String]())
    assert_equal(requested.service, "kbf")
    assert_true(Bool(requested.desired.release_index))
    assert_equal(requested.desired.release_index.value().digest.as_str(), _sha(INDEX))
    assert_false(Bool(requested.desired.release_digest))
    var release = requested.desired.release().value().copy()
    assert_equal(release.index.digest.as_str(), _sha(INDEX))


# Proves: a body that names a package digest has that digest as its release, and one that names neither has none.
# Catches: a state whose release is read from the wrong key.
def test_the_release_of_a_state_is_its_package_digest_or_none() raises:
    var package = Desired.parse_request_for(_body(',"release_digest":"' + _hex("a") + '"'), kbf_services(), Optional[String]())
    assert_equal(package.desired.release().value().digest.as_str(), _hex("a"))
    var none = Desired.parse_request_for(_body(""), kbf_services(), Optional[String]())
    assert_false(Bool(none.desired.release()))


# Proves: each way the index of a body can be wrong is refused in the order the Rust checks them: one key without the other, the
# index with a package digest, either of them not text, a digest that is not 64 lowercase hex characters, and a text whose SHA-256
# is not the digest (a different kind of refusal).
# Catches: an index accepted on a digest that does not belong to it, and the wrong refusal for the order of the checks.
def test_a_release_index_is_refused_for_each_way_it_can_be_wrong() raises:
    var text = '"{}"'
    assert_equal(
        _outcome(_body(',"release_index":' + text)),
        "index_invalid: release_index and release_index_digest come together",
    )
    assert_equal(
        _outcome(_body(',"release_index_digest":"' + _hex("a") + '"')),
        "index_invalid: release_index and release_index_digest come together",
    )
    assert_equal(
        _outcome(
            _body(',"release_digest":"' + _hex("a") + '","release_index":' + text + ',"release_index_digest":"' + _hex("a") + '"')
        ),
        "index_invalid: release_index is not set with a package digest",
    )
    assert_equal(
        _outcome(_body(',"release_index":7,"release_index_digest":"' + _hex("a") + '"')),
        "index_invalid: release_index and its digest are text",
    )
    assert_equal(
        _outcome(_body(',"release_index":' + text + ',"release_index_digest":7')),
        "index_invalid: release_index and its digest are text",
    )
    assert_equal(
        _outcome(_body(',"release_index":' + text + ',"release_index_digest":"ABC"')),
        "index_invalid: release_index_digest is not 64 lowercase hex characters",
    )
    assert_equal(
        _outcome(_body(',"release_index":' + text + ',"release_index_digest":"' + _hex("a") + '"')),
        "index_digest_mismatch: the release index does not have the digest named",
    )


# Proves: a key named twice in a body is read at its last value, and the service key is the last one too.
# Catches: a body that CI wrote with a repeated key read at its first, which is not what the map the Rust reads holds.
def test_a_key_named_twice_is_read_at_its_last_value() raises:
    var body = '{"service":"kbf","version":"1.0","version":"2.0","min_up":{"storage":1,"frontend":1},"min_up":{"storage":5,"frontend":6}}'
    var requested = Desired.parse_request_for(body, kbf_services(), Optional[String]())
    assert_equal(requested.desired.version.as_str(), "2.0")
    assert_equal(requested.desired.min_up.min_up_of("storage"), 5)
    assert_equal(requested.desired.min_up.min_up_of("frontend"), 6)


# Proves: a limit for a role of another service is dropped from both maps, and the roles dropped are named once whichever map names
# them, sorted with the others.
# Catches: a role named twice in the warning when both maps carry it, and a dropped limit left in the state.
def test_the_dropped_roles_are_named_once_and_sorted_across_both_maps() raises:
    var services = kbf_services()
    var roles: List[String] = ["cacher", "builder"]
    services.put(ServiceDef(String("pool"), roles^))
    var body = (
        '{"service":"kbf","version":"1.0","max_updating":{"cacher":1,"builder":3,"daemon":1},'
        '"min_up":{"storage":1,"frontend":1,"builder":2}}'
    )
    var requested = Desired.parse_request_for(body, services, Optional[String]())
    assert_equal(String(",").join(requested.dropped), "builder,cacher")
    assert_equal(requested.desired.max_updating.max_updating_of("daemon"), 1)


# Proves: a body with no service key reads as the legacy service's, and a body that is not an object, not JSON, or whose service
# key is not text is refused as malformed.
# Catches: a body read for the wrong service when it names none.
def test_a_body_without_a_service_is_the_legacy_services_and_a_body_that_is_no_object_is_refused() raises:
    var body = '{"version":"1.0","max_updating":{"daemon":1},"min_up":{"storage":1,"frontend":1}}'
    var plain = Desired.parse_request_for(body, kbf_services(), Optional[String](String(LEGACY)))
    assert_equal(plain.service, String(LEGACY))
    assert_equal(len(plain.dropped), 0)
    assert_equal(_kind(body), 255)
    assert_equal(_kind('{"service":7,"version":"1.0"}'), DesiredError.MALFORMED)
    assert_equal(_kind("[]"), DesiredError.MALFORMED)
    assert_equal(_kind("{"), DesiredError.MALFORMED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
