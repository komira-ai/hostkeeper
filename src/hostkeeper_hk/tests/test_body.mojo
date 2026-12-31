# =============================================================================
# test_body.mojo -- the request body: the request file, the flags and the
# secrets.
# =============================================================================
#
# body.rs's rules: the request file's object goes into the body as written,
# with the fields the flags and secrets give after it; its keys are scanned to
# refuse a field set twice; secrets are read from their file or stdin, a
# `bytes` secret as base64. The bodies are what a stand-in coordinator read
# (testing.mojo); the refusals stop before any connection.
# =============================================================================

from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from runtime_paths import test_tmpdir

from hostkeeper_hk import fixture_commands
from hostkeeper_hk.body import scan_object
from hostkeeper_hk.testing import Ran, Reply, closed_port, lane, run_in, serve


comptime STAMP = "1.2.3+0123456789ab"
comptime TOKEN = "hk-operator-token-of-the-test"


def _words(var words: List[String]) -> List[String]:
    """A list of words, from a list literal inside a tuple."""
    return words^


def _fixture(name: String) raises -> String:
    with open("tls/" + name, "r") as f:
        return f.read()


def _dir(name: String) raises -> String:
    var dir = test_tmpdir() + "/body_" + name
    makedirs(dir, exist_ok=True)
    with open(dir + "/ca.pem", "w") as f:
        f.write(_fixture("root_ca.pem"))
    with open(dir + "/token", "w") as f:
        f.write(TOKEN)
    fchmodat(at_cwd(), dir + "/token", 0o600)
    return dir


def _write(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _posted(dir: String, var words: List[String], stdin: String = "") raises -> String:
    """The body a stand-in read from `hk` with `words`, which must succeed;
    the token comes from its file."""
    var rt = lane()
    var server = serve(rt, _fixture("leaf_cert.pem"), _fixture("leaf_key.pem"), [Reply.answer(200, "{}")])
    words.append("--endpoint")
    words.append(server.endpoint())
    words.append("--ca-file")
    words.append(dir + "/ca.pem")
    words.append("--token-file")
    words.append(dir + "/token")
    var ran = run_in(dir, fixture_commands(), STAMP, words, stdin)
    var seen = server.finish()
    rt.shutdown()
    assert_equal(ran.stderr, "")
    assert_equal(ran.code, 0)
    return seen[0].body


def _refused(dir: String, var words: List[String], stdin: String = "") raises -> Ran:
    """`hk` with `words` and the flags of a call to a port nothing listens
    on: the case must stop before a connection."""
    words.append("--endpoint")
    words.append("https://localhost:" + String(closed_port()))
    words.append("--ca-file")
    words.append(dir + "/ca.pem")
    words.append("--token-file")
    words.append(dir + "/token")
    return run_in(dir, fixture_commands(), STAMP, words, stdin)


def test_secrets_are_read_from_their_file_or_stdin() raises:
    # Proves: a string secret is read from its `-file` (one trailing newline
    # dropped) and sent as a JSON string; a `bytes` secret from stdin is
    # sent as base64 of its bytes without one trailing newline; neither is
    # printed. Catches a secret sent with its newline, or bytes sent as
    # text.
    var dir = _dir("secrets")
    _write(dir + "/password", 'pa"ss\n')
    var body = _posted(
        dir,
        ["widgets", "login", "--user", "u", "--password-file", dir + "/password", "--key-stdin"],
        stdin="\x00\xff key\n",
    )
    assert_equal(body, '{"user":"u","password":"pa\\"ss","key":"AMO/IGtleQ=="}')
    _write(dir + "/key", "k")
    body = _posted(
        dir,
        ["widgets", "login", "--password-stdin", "--key-file=" + dir + "/key"],
        stdin="from stdin\n",
    )
    assert_equal(body, '{"password":"from stdin","key":"aw=="}')


def test_the_request_file_and_the_flags_make_one_object() raises:
    # Proves: a request file from stdin goes into the body as written, its
    # keys by proto or JSON name, with the flags' fields after it; an empty
    # object takes the flags alone, and a request file alone is sent as it
    # is. Catches a request file parsed and written again, or its keys
    # dropped.
    var dir = _dir("request")
    var body = _posted(
        dir,
        ["widgets", "make", "--request", "-", "--tags", "x"],
        stdin='{"inner": {"note": "{[\\"x"}, "maybe_count": 2}\n',
    )
    assert_equal(body, '{"inner": {"note": "{[\\"x"}, "maybe_count": 2,"tags":["x"]}')
    _write(dir + "/empty.json", "{ }")
    body = _posted(dir, ["widgets", "make", "--request", dir + "/empty.json", "--maybe", "false"])
    assert_equal(body, '{"maybe":false}')
    body = _posted(dir, ["widgets", "make", "--request", dir + "/empty.json"])
    assert_equal(body, "{}")


def test_a_request_file_is_refused_when_it_cannot_be_one() raises:
    # Proves: a request file that is missing, holds a NUL, is not one JSON
    # object, spells a key with an escape, names a field twice (by its proto
    # and its JSON name) or sets a field a flag sets too, is refused saying
    # which. Catches a body the gateway would read otherwise than the
    # operator meant.
    var dir = _dir("bad_request")
    var path = dir + "/request.json"
    var ran = _refused(dir, ["widgets", "make", "--request", dir + "/missing.json"])
    assert_equal(ran.stderr, "hk: cannot read the request from " + dir + "/missing.json\n")
    var cases = List[Tuple[String, List[String], String]]()
    var none = List[String]()
    cases.append(("a\x00", none.copy(), "the request holds a NUL byte"))
    cases.append(("[1]", none.copy(), "the request file is not a JSON object"))
    cases.append(("{} x", none.copy(), "the request file is not a JSON object"))
    cases.append(("{", none.copy(), "the request file is not a JSON object"))
    cases.append(('{: 1}', none.copy(), "the request file is not a JSON object"))
    cases.append(('{"na\\u006de": "x"}', none.copy(), "the request file has a key with an escape in it; spell each key plainly"))
    cases.append(('{"node_id": "a", "nodeId": "b"}', none.copy(), "the request file names `node_id` twice, by its proto name and its JSON name"))
    cases.append(('{"name": "a"}', _words(["--name", "b"]), "--name and the request file both set `name`"))
    for c in cases:
        _write(path, c[0])
        var words: List[String] = ["widgets", "make", "--request", path]
        for w in c[1]:
            words.append(w)
        ran = _refused(dir, words^)
        assert_equal(ran.stderr, "hk: " + c[2] + "\n", c[2])
        assert_equal(ran.code, 2)
    _write(path, '{"password": "a"}')
    ran = _refused(dir, ["widgets", "login", "--request", path, "--password-file", path])
    assert_equal(ran.stderr, "hk: --password-file and the request file both set `password`\n")


def test_a_secret_that_cannot_be_read_is_refused() raises:
    # Proves: a secret's file that cannot be read is refused naming the
    # field and the path, as text or as bytes, and a secret with a NUL is
    # refused naming the field. Catches a secret sent empty.
    var dir = _dir("bad_secret")
    var missing = dir + "/missing"
    var ran = _refused(dir, ["widgets", "login", "--password-file", missing])
    assert_equal(ran.stderr, "hk: cannot read `password` from " + missing + "\n")
    ran = _refused(dir, ["widgets", "login", "--key-file", missing])
    assert_equal(ran.stderr, "hk: cannot read `key` from " + missing + "\n")
    ran = _refused(dir, ["widgets", "login", "--password-stdin"], stdin="a\x00")
    assert_equal(ran.stderr, "hk: `password` holds a NUL byte\n")


def test_the_scan_of_a_request_file() raises:
    # Proves: the scan finds the top-level keys and their trimmed values,
    # not the keys of nested objects or of strings, and what is between the
    # braces. Catches a nested key taken for a field of the request.
    var found = scan_object(' {"a": {"b": 1}, "c" : [1, "]"], "d":"x"} ')
    assert_true(Bool(found))
    ref s = found.value()
    assert_equal(len(s.keys), 3)
    assert_equal(s.keys[0], "a")
    assert_equal(s.values[0], '{"b": 1}')
    assert_equal(s.keys[1], "c")
    assert_equal(s.values[1], '[1, "]"]')
    assert_equal(s.values[2], '"x"')
    assert_equal(s.inner, '"a": {"b": 1}, "c" : [1, "]"], "d":"x"')
    assert_false(s.key_escaped)
    assert_false(Bool(scan_object("")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
