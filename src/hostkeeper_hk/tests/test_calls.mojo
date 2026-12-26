# =============================================================================
# test_calls.mojo -- `hk` runs against a stand-in coordinator.
# =============================================================================
#
# A gateway call end to end: `run` against the fixture's table posts to a
# stand-in coordinator on 127.0.0.1 (testing.mojo), over TLS with the test
# certificates of komira's http_core (the leaf names localhost and 127.0.0.1;
# root_ca signs it; other_ca does not), and the stand-in records each request
# and answers a scripted reply. What is checked: the request on the wire (the
# method and path, the bearer token, the content type, the body), the answer
# on stdout or in `--response-file`, the exit code of each kind of answer, the
# lines of a refusal, the probe of an older coordinator, and no answer.
# =============================================================================

from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from runtime_paths import test_tmpdir

from hostkeeper_hk import fixture_commands
from hostkeeper_hk.testing import Ran, Reply, Seen, closed_port, lane, run_in, serve


comptime STAMP = "1.2.3+0123456789ab"
comptime TOKEN = "hk-operator-token-of-the-test"


def _fixture(name: String) raises -> String:
    with open("tls/" + name, "r") as f:
        return f.read()


struct Rig(Movable):
    """A scratch directory with the token file (mode 0600) and the CA file
    of root_ca."""

    var dir: String

    def __init__(out self, name: String) raises:
        self.dir = test_tmpdir() + "/calls_" + name
        makedirs(self.dir, exist_ok=True)
        with open(self.token(), "w") as f:
            f.write(TOKEN + "\n")
        fchmodat(at_cwd(), self.token(), 0o600)
        with open(self.ca(), "w") as f:
            f.write(_fixture("root_ca.pem"))

    def token(self) -> String:
        return self.dir + "/token"

    def ca(self) -> String:
        return self.dir + "/ca.pem"

    def call(
        self, endpoint: String, var words: List[String], stdin: String = ""
    ) raises -> Ran:
        """`hk` with `words` and the flags of a call to `endpoint`."""
        words.append("--endpoint")
        words.append(endpoint)
        words.append("--ca-file")
        words.append(self.ca())
        words.append("--token-file")
        words.append(self.token())
        return run_in(self.dir, fixture_commands(), STAMP, words, stdin)


def _served(var replies: List[Reply], rig: Rig, var words: List[String]) raises -> Tuple[Ran, List[Seen]]:
    """`words` called against a stand-in that answers `replies`, and what it
    read."""
    var rt = lane()
    var server = serve(rt, _fixture("leaf_cert.pem"), _fixture("leaf_key.pem"), replies^)
    var ran = rig.call(server.endpoint(), words^)
    var seen = server.finish()
    rt.shutdown()
    return (ran^, seen^)


def test_a_call_posts_the_request_and_prints_the_answer() raises:
    # Proves: `hk widgets make` with flags of several kinds posts, over TLS
    # to the stand-in, one `POST /hostkeeper.fixture.v1.Widgets/Make` with
    # `Authorization: Bearer <token>` (the token file's, its newline
    # dropped), `Content-Type: application/json` and the body of the flags
    # in the table's order, proto3 JSON names and encodings; the answer goes
    # to stdout with a newline, and the exit is 0. Catches a wrong path, a
    # token not sent or sent with its newline, a field out of order, a 64-bit
    # integer not quoted, or an answer not printed.
    var rig = Rig("post")
    var got = _served(
        [Reply.answer(200, '{"made":true}')],
        rig,
        [
            "widgets", "make", "--name", "w1", "--i32=-5", "--i64", "007",
            "--colours", "red", "--colours=dark_blue", "--tags", "a",
            "--labels", "k=v=w", "--flag", "true", "--node-id", "n-1",
        ],
    )
    assert_equal(got[0].stderr, "")
    assert_equal(got[0].stdout, '{"made":true}\n')
    assert_equal(got[0].code, 0)
    assert_equal(len(got[1]), 1)
    ref seen = got[1][0]
    assert_equal(seen.request_line(), "POST /hostkeeper.fixture.v1.Widgets/Make HTTP/1.1")
    assert_equal(seen.header("authorization"), "Bearer " + String(TOKEN))
    assert_equal(seen.header("content-type"), "application/json")
    assert_equal(
        seen.body,
        '{"name":"w1","i32":-5,"i64":"7","flag":true,'
        '"colours":["COLOUR_RED","COLOUR_DARK_BLUE"],"tags":["a"],'
        '"labels":{"k":"v=w"},"nodeId":"n-1"}',
    )


def test_a_refusal_exits_with_its_code_and_says_its_reason() raises:
    # Proves: a gateway error body exits with the code its name maps to
    # (PERMISSION_DENIED 3, FAILED_PRECONDITION 2, NOT_FOUND 1), says the
    # code on stderr and `refused: <reason>` when the reason is a token,
    # and prints nothing on stdout. Catches a wrong exit code, an answer
    # printed as if it were the call's, or a reason that is no token said.
    var rig = Rig("refused")
    var got = _served(
        [Reply.answer(403, '{"code":"PERMISSION_DENIED","reason":"not_allowed"}')],
        rig,
        ["gadgets", "list"],
    )
    assert_equal(got[0].code, 3)
    assert_equal(got[0].stdout, "")
    assert_equal(
        got[0].stderr,
        "hk: the coordinator answered PERMISSION_DENIED\nrefused: not_allowed\n",
    )
    got = _served(
        [Reply.answer(400, '{"code":"FAILED_PRECONDITION","reason":"Not A Token"}')],
        rig,
        ["gadgets", "list"],
    )
    assert_equal(got[0].code, 2)
    assert_equal(got[0].stderr, "hk: the coordinator answered FAILED_PRECONDITION\n")
    got = _served(
        [Reply.answer(404, '{"code":"NOT_FOUND","reason":"' + "x" * 65 + '"}')],
        rig,
        ["gadgets", "list"],
    )
    assert_equal(got[0].code, 1)
    assert_equal(got[0].stderr, "hk: the coordinator answered NOT_FOUND\n")


def test_an_answer_that_is_not_the_gateways_fails() raises:
    # Proves: a status other than 200 whose body is not the gateway's error
    # body (not JSON of that shape, an unknown code, the code OK, an empty
    # code) is a failure naming the status, exit 1. Catches an answer of a
    # proxy taken for the coordinator's refusal.
    var rig = Rig("not_gateway")
    var bodies: List[String] = [
        "bad gateway",
        '{"code":"NO_SUCH","reason":"x"}',
        '{"code":"OK","reason":"x"}',
        '{"code":"","reason":"x"}',
        '{"code":"INTERNAL","why":"x"}',
        '{"code":"INTERNAL","reason":"x"',
    ]
    for body in bodies:
        var got = _served([Reply.answer(502, body)], rig, ["gadgets", "list"])
        assert_equal(got[0].code, 1, body)
        assert_equal(got[0].stderr, "hk: the answer (HTTP 502) is not the gateway's\n", body)


def test_an_older_coordinator_is_said_and_the_reason_is_coordinator_older() raises:
    # Proves: a refusal `invalid_request` makes one more call, `GET
    # /v1/version?at_least=1.2.3` (the stamp before its `+`) with no token;
    # a 409 naming the version says the coordinator is older and which
    # version it runs, and the reason printed is `coordinator_older`; a 404
    # says it does not say its version. Catches the probe sent with the
    # token, the stamp sent whole, or the reason left `invalid_request`.
    var rig = Rig("older")
    var refused = Reply.answer(400, '{"code":"INVALID_ARGUMENT","reason":"invalid_request"}')
    var got = _served(
        [refused.copy(), Reply.answer(409, '{"version":"1.0.0","at_least":"1.2.3"}')],
        rig,
        ["gadgets", "list"],
    )
    assert_equal(got[0].code, 2)
    assert_equal(
        got[0].stderr,
        "hk: the coordinator answered INVALID_ARGUMENT\n"
        "hk: the coordinator is older than this hk (1.2.3): it runs 1.0.0; "
        "update the coordinator, then call again\nrefused: coordinator_older\n",
    )
    assert_equal(len(got[1]), 2)
    assert_equal(got[1][1].request_line(), "GET /v1/version?at_least=1.2.3 HTTP/1.1")
    assert_equal(got[1][1].header("authorization"), "")
    got = _served([refused.copy(), Reply.answer(404, "")], rig, ["gadgets", "list"])
    assert_equal(
        got[0].stderr,
        "hk: the coordinator answered INVALID_ARGUMENT\n"
        "hk: the coordinator is older than this hk (1.2.3): it does not say its "
        "version; update the coordinator, then call again\nrefused: coordinator_older\n",
    )


def test_a_coordinator_that_is_not_older_leaves_invalid_request() raises:
    # Proves: a 200 naming a version says the coordinator is not older and
    # leaves the reason `invalid_request`; a 409 that names no version, and
    # a probe with no answer, say nothing more. Catches any answer to the
    # probe taken for an older coordinator.
    var rig = Rig("not_older")
    var refused = Reply.answer(400, '{"code":"INVALID_ARGUMENT","reason":"invalid_request"}')
    var head = String("hk: the coordinator answered INVALID_ARGUMENT\n")
    var got = _served([refused.copy(), Reply.answer(200, '{"version":"9.9.9"}')], rig, ["gadgets", "list"])
    assert_equal(
        got[0].stderr,
        head + "hk: the coordinator runs 9.9.9, not older than this hk (1.2.3)\nrefused: invalid_request\n",
    )
    got = _served([refused.copy(), Reply.answer(409, '{"version":"bad version"}')], rig, ["gadgets", "list"])
    assert_equal(got[0].stderr, head + "refused: invalid_request\n")
    got = _served([refused.copy(), Reply.no_answer()], rig, ["gadgets", "list"])
    assert_equal(got[0].stderr, head + "refused: invalid_request\n")
    assert_equal(got[0].code, 2)


def test_a_stamp_with_no_version_makes_no_probe() raises:
    # Proves: with a stamp that is only `+<commit>` there is no release to
    # ask about, so `invalid_request` stays and only one request is made.
    # Catches a probe with an empty `at_least`.
    var rig = Rig("no_stamp")
    var rt = lane()
    var server = serve(
        rt,
        _fixture("leaf_cert.pem"),
        _fixture("leaf_key.pem"),
        [Reply.answer(400, '{"code":"INVALID_ARGUMENT","reason":"invalid_request"}')],
    )
    var words: List[String] = [
        "gadgets", "list", "--endpoint", server.endpoint() + "/", "--ca-file",
        rig.ca(), "--token-file", rig.token(),
    ]
    var ran = run_in(rig.dir, fixture_commands(), "+0123456789ab", words)
    var seen = server.finish()
    rt.shutdown()
    assert_equal(len(seen), 1)
    assert_equal(ran.stderr, "hk: the coordinator answered INVALID_ARGUMENT\nrefused: invalid_request\n")


def test_the_answer_goes_to_the_response_file() raises:
    # Proves: with `--response-file` the answer and a newline are written to
    # that file and stdout stays empty; a response file that cannot be
    # written is a failure naming it, after the call. Catches an answer
    # printed as well as written, or written without its newline.
    var rig = Rig("response_file")
    var path = rig.dir + "/answer.json"
    var got = _served([Reply.answer(200, "{}")], rig, ["gadgets", "list", "--response-file", path])
    assert_equal(got[0].stderr, "")
    assert_equal(got[0].code, 0)
    assert_equal(got[0].stdout, "")
    with open(path, "r") as f:
        assert_equal(f.read(), "{}\n")
    var bad = rig.dir + "/no/such/dir/answer.json"
    got = _served([Reply.answer(200, "{}")], rig, ["gadgets", "list", "--response-file=" + bad])
    assert_equal(got[0].code, 1)
    assert_equal(got[0].stderr, "hk: cannot write --response-file " + bad + "\n")


def test_no_answer_is_a_failure_naming_the_endpoint() raises:
    # Proves: a port nothing listens on, and a coordinator that hangs up
    # after the request, are `no answer from <endpoint> (<why>)`, exit 1;
    # a coordinator whose certificate the CA file does not sign is no answer
    # too. Catches a hang, or an exit 0 with nothing printed.
    var rig = Rig("no_answer")
    var endpoint = "https://localhost:" + String(closed_port())
    var ran = rig.call(endpoint, ["gadgets", "list"])
    assert_equal(ran.code, 1)
    assert_true(ran.stderr.startswith("hk: no answer from " + endpoint + " ("), ran.stderr)
    var got = _served([Reply.no_answer()], rig, ["gadgets", "list"])
    assert_equal(got[0].code, 1)
    assert_true(got[0].stderr.startswith("hk: no answer from https://localhost:"), got[0].stderr)
    var rt = lane()
    var server = serve(rt, _fixture("other_leaf_cert.pem"), _fixture("other_leaf_key.pem"), [Reply.no_answer()])
    var other = server.endpoint()
    ran = rig.call(other, ["gadgets", "list"])
    var seen = server.finish()
    rt.shutdown()
    assert_equal(seen[0].head, "")
    assert_equal(ran.code, 1)
    assert_true(ran.stderr.startswith("hk: no answer from " + other + " ("), ran.stderr)


def test_a_ca_file_with_no_certificate_trusts_nothing() raises:
    # Proves: a CA file that holds no certificate is no answer, `no
    # certificate to trust`, before any connection. Catches a call that
    # falls back to some other trust.
    var rig = Rig("no_cert")
    with open(rig.ca(), "w") as f:
        f.write("not a certificate\n")
    var ran = rig.call("https://localhost:" + String(closed_port()), ["gadgets", "list"])
    assert_equal(ran.code, 1)
    assert_true(ran.stderr.endswith(" (no certificate to trust)\n"), ran.stderr)


def test_a_hold_field_and_the_request_file_reach_the_body() raises:
    # Proves: `widgets wait --wait-secs 5` posts the hold as a number, and a
    # `--request` file's object goes into the body as written with the
    # flags' fields after it. Catches the hold or the request file dropped.
    var rig = Rig("hold")
    var got = _served([Reply.answer(200, "{}")], rig, ["widgets", "wait", "--wait-secs", "5", "--service", "s"])
    assert_equal(got[1][0].body, '{"service":"s","waitSecs":5}')
    var request = rig.dir + "/request.json"
    with open(request, "w") as f:
        f.write(' { "inner": {"note": "x"}, "waitSecs": "7" } \n')
    got = _served([Reply.answer(200, "{}")], rig, ["widgets", "wait", "--request", request, "--service", "s"])
    assert_equal(got[1][0].body, '{"inner": {"note": "x"}, "waitSecs": "7","service":"s"}')
    assert_equal(got[0].code, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
