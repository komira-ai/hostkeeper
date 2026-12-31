# =============================================================================
# test_token.mojo -- the credential of a call.
# =============================================================================
#
# A missing token file is refused by name, before anything is sent; and the
# rest of `credential`: exactly one of `--token-file`, `--token-stdin` and
# `--github-oidc-audience`, a token file only its owner may read, a token of
# visible ASCII, and the GitHub Actions runner's ID token, asked of a
# stand-in token endpoint (testing.mojo) and masked before it is used.
# =============================================================================

from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_true

from libc.at_calls import at_cwd, fchmodat
from runtime_paths import test_tmpdir

from hostkeeper_hk import fixture_commands
from hostkeeper_hk.testing import Ran, Reply, closed_port, lane, run_in, serve


comptime STAMP = "1.2.3+0123456789ab"
comptime TOKEN = "hk-operator-token-of-the-test"


def _replies(var replies: List[Reply]) -> List[Reply]:
    """A list of replies, from a list literal inside a tuple."""
    return replies^


def _fixture(name: String) raises -> String:
    with open("tls/" + name, "r") as f:
        return f.read()


def _dir(name: String) raises -> String:
    var dir = test_tmpdir() + "/token_" + name
    makedirs(dir, exist_ok=True)
    with open(dir + "/ca.pem", "w") as f:
        f.write(_fixture("root_ca.pem"))
    return dir


def _write(path: String, text: String, mode: Int) raises:
    with open(path, "w") as f:
        f.write(text)
    fchmodat(at_cwd(), path, mode)


def _call(dir: String, var words: List[String], stdin: String = "") raises -> Ran:
    """`hk gadgets list` with `words`, to a port nothing listens on: every
    case here stops before a connection."""
    var all: List[String] = [
        "gadgets", "list", "--endpoint", "https://localhost:" + String(closed_port()),
        "--ca-file", dir + "/ca.pem",
    ]
    for w in words:
        all.append(w)
    return run_in(dir, fixture_commands(), STAMP, all, stdin)


def test_a_missing_token_file_is_refused_by_name() raises:
    # Proves: a `--token-file` that does not exist is the usage error `cannot
    # read the mode of --token-file <path>`, naming the path as given, exit
    # 2, with nothing on stdout and no connection tried (the endpoint's port
    # has no listener, and no `no answer` is said). Catches a missing file
    # read as an empty token, a call made without a token, or a message that
    # does not name the file.
    var dir = _dir("missing")
    var path = dir + "/no-such-token"
    var ran = _call(dir, ["--token-file", path])
    assert_equal(ran.stderr, "hk: cannot read the mode of --token-file " + path + "\n")
    assert_equal(ran.stdout, "")
    assert_equal(ran.code, 2)


def test_a_token_file_others_may_read_is_refused() raises:
    # Proves: a token file readable by its group or others is refused naming
    # it, and an empty path is looked at as the current directory, which is
    # one. Catches a token read from a file anyone could have read.
    var dir = _dir("mode")
    var path = dir + "/token"
    _write(path, TOKEN, 0o640)
    var ran = _call(dir, ["--token-file", path])
    assert_equal(
        ran.stderr,
        "hk: --token-file " + path + " may be read by its group or others; make it 0600\n",
    )
    assert_equal(ran.code, 2)
    ran = _call(dir, ["--token-file="])
    assert_equal(ran.stderr, "hk: --token-file  may be read by its group or others; make it 0600\n")


def test_a_token_that_is_not_one_is_refused() raises:
    # Proves: a token file that is a directory cannot be read; a token with
    # a NUL byte, an empty one and one with a space are refused, saying what
    # is wrong and never the token. Catches a token sent that the gateway
    # would take apart.
    var dir = _dir("bad")
    var sub = dir + "/token.d"
    makedirs(sub, exist_ok=True)
    fchmodat(at_cwd(), sub, 0o700)
    var ran = _call(dir, ["--token-file", sub])
    assert_equal(ran.stderr, "hk: cannot read the token from " + sub + "\n")
    var path = dir + "/token"
    _write(path, "a\x00b", 0o600)
    ran = _call(dir, ["--token-file", path])
    assert_equal(ran.stderr, "hk: the token holds a NUL byte\n")
    var invisible: List[String] = ["\n", "two words\n", "back\\slash"]
    for text in invisible:
        _write(path, text, 0o600)
        ran = _call(dir, ["--token-file", path])
        assert_equal(
            ran.stderr,
            "hk: the token is empty or holds a character that is not visible ASCII\n",
        )
        assert_equal(ran.code, 2)


def test_exactly_one_credential_is_taken() raises:
    # Proves: no credential, and two of them, are the usage error naming the
    # three ways; `--token-stdin` reads the token from stdin. Catches a call
    # that picks one of two credentials silently.
    var dir = _dir("one")
    var message = "hk: a call needs exactly one of --token-file, --token-stdin and --github-oidc-audience\n"
    var ran = _call(dir, List[String]())
    assert_equal(ran.stderr, message)
    ran = _call(dir, ["--token-stdin", "--github-oidc-audience", "a"])
    assert_equal(ran.stderr, message)
    # A token read from stdin, then no answer: the token was taken.
    ran = _call(dir, ["--token-stdin"], stdin=TOKEN + "\n")
    assert_true(ran.stderr.startswith("hk: no answer from "), ran.stderr)
    ran = _call(dir, ["--token-stdin"], stdin="")
    assert_equal(
        ran.stderr,
        "hk: the token is empty or holds a character that is not visible ASCII\n",
    )


def test_the_runners_id_token_is_asked_masked_and_sent() raises:
    # Proves: `--github-oidc-audience` asks the runner's token URL, with the
    # audience percent-encoded after a `&` (the URL has a query) and the
    # runner's request token as the bearer, trusting the world's roots;
    # prints `::add-mask::<token>` on stdout first; then calls the gateway
    # with that token. Catches the ID token used unmasked, the audience not
    # encoded, or the runner's token sent to the gateway.
    var dir = _dir("oidc")
    var rt = lane()
    var server = serve(
        rt,
        _fixture("leaf_cert.pem"),
        _fixture("leaf_key.pem"),
        [Reply.answer(200, '{"count":1, "value" : "id.token-1"}'), Reply.answer(200, "{}")],
    )
    var words: List[String] = [
        "gadgets", "list", "--endpoint", server.endpoint(), "--ca-file",
        dir + "/ca.pem", "--github-oidc-audience", "hk/aud ience",
    ]
    var ran = run_in(
        dir,
        fixture_commands(),
        STAMP,
        words,
        oidc_url=server.endpoint() + "/token?api-version=2.0",
        oidc_token="runner-request-token",
        web_trust=_fixture("root_ca.pem"),
    )
    var seen = server.finish()
    rt.shutdown()
    assert_equal(ran.stderr, "")
    assert_equal(ran.stdout, "::add-mask::id.token-1\n{}\n")
    assert_equal(ran.code, 0)
    assert_equal(
        seen[0].request_line(),
        "GET /token?api-version=2.0&audience=hk%2Faud%20ience HTTP/1.1",
    )
    assert_equal(seen[0].header("authorization"), "Bearer runner-request-token")
    assert_equal(seen[1].header("authorization"), "Bearer id.token-1")


def _oidc(
    dir: String,
    url: String,
    token: String,
    var replies: List[Reply],
    trust_test_ca: Bool = True,
) raises -> Ran:
    """`hk gadgets list --github-oidc-audience a` with the runner's `url` and
    `token`, the token endpoint a stand-in answering `replies`, trusted by
    the test CA or by komira's bundled roots."""
    var rt = lane()
    var n = len(replies)
    var server = serve(rt, _fixture("leaf_cert.pem"), _fixture("leaf_key.pem"), replies^)
    var full = url.replace("STAND_IN", server.endpoint())
    var words: List[String] = [
        "gadgets", "list", "--endpoint", "https://localhost:" + String(closed_port()),
        "--ca-file", dir + "/ca.pem", "--github-oidc-audience", "a",
    ]
    var ran = run_in(
        dir,
        fixture_commands(),
        STAMP,
        words,
        oidc_url=full,
        oidc_token=token,
        web_trust=_fixture("root_ca.pem") if trust_test_ca else String(),
    )
    var seen = server.finish()
    rt.shutdown()
    assert_equal(len(seen), n)
    return ran^


def test_the_runners_token_request_failures() raises:
    # Proves: each way the runner's token request fails is a failure (exit
    # 1) saying how: no URL or no token set, a URL that is not https, a
    # character that is not visible ASCII, no answer, a status other than
    # 200, a reply with no "value", a value that is no token. No ID token
    # is printed in any of them. Catches a call made with no token, or a
    # token taken from a reply that is not one.
    var dir = _dir("oidc_fail")
    var cases = List[Tuple[String, String, List[Reply], String]]()
    var none = List[Reply]()
    cases.append(("", "t", none.copy(), "--github-oidc-audience needs the job to have id-token: write: the runner set no ACTIONS_ID_TOKEN_REQUEST_URL and ACTIONS_ID_TOKEN_REQUEST_TOKEN"))
    cases.append(("STAND_IN/t", "", none.copy(), "--github-oidc-audience needs the job to have id-token: write: the runner set no ACTIONS_ID_TOKEN_REQUEST_URL and ACTIONS_ID_TOKEN_REQUEST_TOKEN"))
    cases.append(("http://localhost/t", "t", none.copy(), "ACTIONS_ID_TOKEN_REQUEST_URL is not an https URL"))
    cases.append(("STAND_IN/t", "a b", none.copy(), "the runner set ACTIONS_ID_TOKEN_REQUEST_URL or ACTIONS_ID_TOKEN_REQUEST_TOKEN with a character that is not visible ASCII"))
    cases.append(("STAND_IN/t", "t", _replies([Reply.answer(500, "{}")]), "the runner's token request was answered HTTP 500"))
    cases.append(("STAND_IN/t", "t", _replies([Reply.answer(200, '{"count":1}')]), "the runner's token reply has no value"))
    cases.append(("STAND_IN/t", "t", _replies([Reply.answer(200, '{"value":"two words"}')]), "the runner's token reply has no value that is a token"))
    cases.append(("STAND_IN/t", "t", _replies([Reply.answer(200, '{"value":"unterminated}')]), "the runner's token reply has no value that is a token"))
    for c in cases:
        var ran = _oidc(dir, c[0], c[1], c[2].copy())
        assert_equal(ran.stderr, "hk: " + c[3] + "\n", c[3])
        assert_equal(ran.stdout, "")
        assert_equal(ran.code, 1)
    var ran = _oidc(dir, "STAND_IN/t", "t", [Reply.no_answer()])
    assert_true(ran.stderr.startswith("hk: the runner's token request failed ("), ran.stderr)
    assert_equal(ran.code, 1)
    # komira's bundled public roots, the program's trust for the runner, do
    # not hold the test CA.
    ran = _oidc(dir, "STAND_IN/t", "t", [Reply.no_answer()], trust_test_ca=False)
    assert_true(ran.stderr.startswith("hk: the runner's token request failed ("), ran.stderr)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
