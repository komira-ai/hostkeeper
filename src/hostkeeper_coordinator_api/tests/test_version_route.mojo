# =============================================================================
# test_version_route.mojo -- `GET /v1/version`: the version and commit, and `at_least=` by release numbers.
# =============================================================================
#
# Proves that version_route.mojo keeps what crates/hostkeeper-coordinator/src/version_route_tests.rs pins of `answer_for`.
#
# Ports, under their Rust names: `the_private_listener_says_its_version_and_commit_with_no_token` (the answer for no query; the
# no-token and the surface halves are the route's, test_plain_routes), `at_least_its_own_version_is_ok_and_a_newer_one_is_a_conflict_naming_it_older`,
# `the_order_is_by_release_numbers_and_a_build_suffix_does_not_order` and `a_query_that_is_not_one_version_is_a_bad_request`.
# Not here: `another_method_is_not_allowed_and_the_heartbeat_surface_does_not_serve_it` is a test of the router (405 on Control, 404 on
# Heartbeat), which is test_plain_routes'.
# Differences: the query is a `String` (`ApiRequest.query`), which cannot say "present but empty", so the Rust query `Some("")` (a bare
# `?`) is not a case: `a_bare_question_mark_reads_as_no_query` asserts the answer this package gives instead (200, the version), as the
# README states.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.version_route import answer_for

comptime _COMMIT = "0123456789ab"
comptime _BAD = '{"error":"bad_request"}'


def _plain(version: String) -> String:
    return String('{"version":"', version, '","commit":"', _COMMIT, '"}')


def _older(version: String) -> String:
    return String('{"error":"coordinator_older","version":"', version, '","commit":"', _COMMIT, '"}')


# Catches: a version route whose body names more or fewer fields than `version` and `commit`, or the wrong content type.
def test_the_private_listener_says_its_version_and_commit_with_no_token() raises:
    """Proves: with no query the answer is 200 `{"version": the build's, "commit": the coordinator's}` as `application/json`, and the rig's version and commit are what it names."""
    var rig = ApiRig()
    var response = answer_for(rig.api.config.version, rig.api.coordinator.core.commit, "")
    assert_equal(response.status, 200)
    assert_equal(
        response.text(), String('{"version":"', rig.api.config.version, '","commit":"', rig.api.coordinator.core.commit, '"}')
    )
    assert_equal(response.header("content-type").value(), "application/json")
    assert_true(not Bool(response.header("access-control-allow-origin")))


# Catches: a comparison that refuses the coordinator's own version, an older ask refused, a build suffix that orders, and a 409 that
# names less than its error, version and commit.
def test_at_least_its_own_version_is_ok_and_a_newer_one_is_a_conflict_naming_it_older() raises:
    """Proves: `at_least=` its own version, `0.0.1` and its own version with `+0123456789ab` are 200; `at_least=999.0.0` is 409 `{"error":"coordinator_older","version":own,"commit":commit}`."""
    var own = String("0.1.222")
    var asked = List[String]()
    asked.append(own.copy())
    asked.append("0.0.1")
    asked.append(own + "+0123456789ab")
    for i in range(len(asked)):
        var response = answer_for(own, _COMMIT, String("at_least=", asked[i]))
        assert_equal(response.status, 200)
        assert_equal(response.text(), _plain(own))
    var newer = answer_for(own, _COMMIT, "at_least=999.0.0")
    assert_equal(newer.status, 409)
    assert_equal(newer.text(), _older(own))
    assert_equal(newer.header("content-type").value(), "application/json")


# Catches: a comparison by text (0.1.30 before 0.1.222), by the build suffix, or by the first number only.
def test_the_order_is_by_release_numbers_and_a_build_suffix_does_not_order() raises:
    """Proves: for running 0.1.222, asks 0.1.221, 0.1.222, 0.1.30 and 0.1.222+ffffffffffff are 200 and 0.1.223 and 0.2.0 are 409; running 1.0.0 meets 0.9.999 and running 0.1.10 meets 0.1.9 with 200; every body names the running version and the commit."""
    var running = List[String]()
    var asked = List[String]()
    var want = List[Int]()
    running.append("0.1.222")
    asked.append("at_least=0.1.221")
    want.append(200)
    running.append("0.1.222")
    asked.append("at_least=0.1.222")
    want.append(200)
    running.append("0.1.222")
    asked.append("at_least=0.1.223")
    want.append(409)
    running.append("0.1.222")
    asked.append("at_least=0.2.0")
    want.append(409)
    running.append("0.1.222")
    asked.append("at_least=0.1.30")
    want.append(200)
    running.append("0.1.222")
    asked.append("at_least=0.1.222+ffffffffffff")
    want.append(200)
    running.append("1.0.0")
    asked.append("at_least=0.9.999")
    want.append(200)
    running.append("0.1.10")
    asked.append("at_least=0.1.9")
    want.append(200)
    for i in range(len(running)):
        var response = answer_for(running[i], _COMMIT, asked[i])
        assert_equal(response.status, want[i], String(running[i], " ", asked[i]))
        var expected = _plain(running[i]) if want[i] == 200 else _older(running[i])
        assert_equal(response.text(), expected, String(running[i], " ", asked[i]))


# Catches: a query read loosely (a `v` prefix, a trailing space, another parameter, another name), which would let a client ask for a
# version in a form no other component writes.
def test_a_query_that_is_not_one_version_is_a_bad_request() raises:
    """Proves: `at_least=`, `at_least=v0.1.2`, `at_least=0.1.2&x=1`, `since=0.1.2` and `at_least=0.1.2 ` are 400 `{"error":"bad_request"}`, and so is a coordinator whose own version is empty asked `at_least=0.1.0`."""
    var queries = List[String]()
    queries.append("at_least=")
    queries.append("at_least=v0.1.2")
    queries.append("at_least=0.1.2&x=1")
    queries.append("since=0.1.2")
    queries.append("at_least=0.1.2 ")
    for i in range(len(queries)):
        var response = answer_for("0.1.222", _COMMIT, queries[i])
        assert_equal(response.status, 400, queries[i])
        assert_equal(response.text(), String(_BAD), queries[i])
        assert_equal(response.header("content-type").value(), "application/json")
    var unparsed = answer_for("", _COMMIT, "at_least=0.1.0")
    assert_equal(unparsed.status, 400)
    assert_equal(unparsed.text(), String(_BAD))


# Catches: a bare `?` that answers 400 where this package cannot tell it from no query at all (the Rust's `Some("")`), or a no-query
# answer that is not the plain one.
def test_a_bare_question_mark_reads_as_no_query() raises:
    """Proves: new. The empty query text answers what no query answers: 200 `{"version","commit"}`, even for a coordinator whose own version does not parse."""
    var plain = answer_for("0.1.222", _COMMIT, "")
    assert_equal(plain.status, 200)
    assert_equal(plain.text(), _plain("0.1.222"))
    var unparsed = answer_for("", _COMMIT, "")
    assert_equal(unparsed.status, 200)
    assert_true(unparsed.text().startswith('{"version":""'))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
