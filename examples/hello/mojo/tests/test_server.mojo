# =============================================================================
# hello tests: what the server answers (port of the tests of
# examples/hello/src/server.rs).
# =============================================================================
#
# Each answer's status, body and headers, for a ready and a failing build. The
# answers over a real socket are in test_ports.mojo, where a child process
# serves and the probe asks it.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hello.server import answer, answer_as
from hello.version import served_version


def _body(is_get: Bool, path: String, fail_ready: Bool) -> String:
    var r = answer(is_get, path, fail_ready)
    return String(r.status) + " " + String(from_utf8_lossy=Span(r.body))


def test_readyz_answers_ready_or_not() raises:
    assert_equal(_body(True, "/readyz", False), "200 ready\n")
    assert_equal(_body(True, "/readyz", True), "503 not ready\n")


def test_version_answers_the_served_version() raises:
    assert_equal(_body(True, "/version", False), "200 0.1.0\n")
    assert_equal(_body(True, "/version", True), "200 0.1.0-fail-ready\n")
    assert_equal(served_version(False), "0.1.0")
    assert_equal(served_version(True), "0.1.0-fail-ready")


def test_answer_as_serves_the_version_it_is_given() raises:
    var r = answer_as(True, "/version", "1.2.0-fail-ready", True)
    assert_equal(String(r.status) + " " + String(from_utf8_lossy=Span(r.body)), "200 1.2.0-fail-ready\n")
    assert_equal(r.headers["content-length"], "17")
    var ready = answer_as(True, "/readyz", "1.0.0", False)
    assert_equal(String(ready.status) + " " + String(from_utf8_lossy=Span(ready.body)), "200 ready\n")
    var not_ready = answer_as(True, "/readyz", "1.0.0", True)
    assert_equal(Int(not_ready.status), 503)
    assert_equal(Int(answer_as(True, "/x", "1.0.0", False).status), 404)
    assert_equal(Int(answer_as(False, "/version", "1.0.0", False).status), 405)


def test_any_other_path_is_not_found() raises:
    assert_equal(_body(True, "/", False), "404 not found\n")
    assert_equal(_body(True, "/readyz/", False), "404 not found\n")
    assert_equal(_body(True, "/versions", True), "404 not found\n")


def test_any_other_method_is_not_allowed() raises:
    assert_equal(_body(False, "/readyz", False), "405 method not allowed\n")
    assert_equal(_body(False, "/nothing", False), "405 method not allowed\n")


def test_every_answer_is_plain_text_and_closes_the_connection() raises:
    var r = answer(True, "/version", True)
    assert_equal(r.headers["content-type"], "text/plain")
    assert_equal(r.headers["content-length"], "17")
    assert_equal(r.headers["connection"], "close")
    var missing = answer(True, "/x", False)
    assert_equal(missing.headers["content-length"], "10")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
