# =============================================================================
# test_flags.mojo -- the usage errors of a command line, and the verbs this
# build refuses.
# =============================================================================
#
# Every case stops before a connection: the words of the command line, the
# global flags, a method's field flags and their values, the checks of
# `--endpoint`, `--ca-file` and `--response-file`, and the verbs of the Rust
# `hk` that are not gateway calls. The messages are the Rust `hk`'s
# (crates/hostkeeper-hk/tests/cli/surface.rs and flags.rs).
# =============================================================================

from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_hk import commands, fixture_commands
from hostkeeper_hk.testing import Ran, closed_port, run_in


comptime STAMP = "1.2.3+0123456789ab"


def _words(var words: List[String]) -> List[String]:
    """A list of words, from a list literal inside a tuple."""
    return words^


def _dir() raises -> String:
    var dir = test_tmpdir() + "/flags"
    makedirs(dir, exist_ok=True)
    return dir


def _hk(var words: List[String], stdin: String = "") raises -> Ran:
    return run_in(_dir(), fixture_commands(), STAMP, words, stdin)


def _usage(var words: List[String], message: String) raises:
    """`words` end with the usage error `message`: exit 2, said on stderr
    after `hk: `, nothing on stdout."""
    var ran = _hk(words^)
    assert_equal(ran.stderr, "hk: " + message + "\n", message)
    assert_equal(ran.stdout, "", message)
    assert_equal(ran.code, 2, message)


def test_the_words_of_a_command_line() raises:
    # Proves: an unknown service, an unknown method, an unknown flag at each
    # level, a word after a method and an unknown flag of a method are each
    # their usage error. Catches a word taken for something else.
    _usage(["nope"], "no service nope; 'hk --help' lists them")
    _usage(["widgets", "nope"], "the service widgets has no method nope; 'hk widgets --help' lists them")
    _usage(["--bogus", "widgets"], "unknown flag --bogus")
    _usage(["widgets", "--bogus=1", "make"], "unknown flag --bogus")
    _usage(["widgets", "make", "extra"], "widgets make takes no argument; it has flags only")
    _usage(["widgets", "make", "--nope=1"], "widgets make has no flag --nope")
    _usage(["widgets", "make", "-x"], "widgets make takes no argument; it has flags only")


def test_the_global_flags() raises:
    # Proves: each global flag is given once; a value is `--flag value` or
    # `--flag=value`, never a word that starts with `--`; a switch takes no
    # value; `--timeout-secs` takes 1 to 999999 with no leading zero.
    # Catches a flag given twice silently, or a bad timeout taken.
    _usage(["--endpoint", "a", "--endpoint=b", "widgets"], "--endpoint is given twice")
    _usage(["--ca-file", "a", "--ca-file", "b", "widgets"], "--ca-file is given twice")
    _usage(["--token-file", "a", "--token-file", "b", "widgets"], "--token-file is given twice")
    _usage(["--github-oidc-audience", "a", "--github-oidc-audience", "b", "widgets"], "--github-oidc-audience is given twice")
    _usage(["--response-file", "a", "--response-file", "b", "widgets"], "--response-file is given twice")
    _usage(["--endpoint"], "--endpoint needs a value")
    _usage(["--endpoint", "--ca-file", "x"], "--endpoint needs a value")
    _usage(["--token-stdin=yes"], "--token-stdin takes no value")
    _usage(["--token-stdin", "--token-stdin"], "--token-stdin is given twice")
    var bad: List[String] = ["0", "007", "1000000", "1x", "-1", ""]
    for value in bad:
        _usage(["--timeout-secs=" + value, "widgets"], "--timeout-secs takes a whole number of seconds, 1 to 999999")
    _usage(["--timeout-secs", "9", "--timeout-secs", "9"], "--timeout-secs is given twice")


def test_stdin_is_read_by_one_input_at_most() raises:
    # Proves: `--token-stdin`, `--request -` and a secret's `-stdin` claim
    # stdin, and a second claim is refused naming both, in the order given.
    # Catches two inputs that would split stdin between them.
    _usage(["--token-stdin", "widgets", "make", "--request", "-"], "--token-stdin and --request both read stdin; at most one input may")
    _usage(["widgets", "login", "--password-stdin", "--token-stdin"], "--password-stdin and --token-stdin both read stdin; at most one input may")
    _usage(["widgets", "make", "--request=-", "--request", "b"], "--request is given twice")


def test_the_field_flags_and_their_values() raises:
    # Proves: each kind of field refuses a value it cannot hold, a singular
    # field is given once, a map takes key=value with each key once, a
    # secret is given once by file or stdin, and its stdin switch takes no
    # value. Catches a value sent that the gateway would refuse, or a
    # second value that replaces the first.
    var cases = List[Tuple[String, String, String]]()
    cases.append(("--i32", "abc", "--i32 takes a 32-bit signed integer"))
    cases.append(("--i32", "2147483648", "--i32 takes a 32-bit signed integer"))
    cases.append(("--s32", "-2147483649", "--s32 takes a 32-bit signed integer"))
    cases.append(("--u32", "-1", "--u32 takes a 32-bit unsigned integer"))
    cases.append(("--f32", "4294967296", "--f32 takes a 32-bit unsigned integer"))
    cases.append(("--i64", "9223372036854775808", "--i64 takes a 64-bit signed integer"))
    cases.append(("--sf64", "-", "--sf64 takes a 64-bit signed integer"))
    cases.append(("--u64", "18446744073709551616", "--u64 takes a 64-bit unsigned integer"))
    cases.append(("--f64", "1.5", "--f64 takes a 64-bit unsigned integer"))
    cases.append(("--flag", "yes", "--flag takes true or false"))
    cases.append(("--colour", "green", "--colour takes one of: red, dark_blue"))
    cases.append(("--ratio", "1e", "--ratio takes a number"))
    cases.append(("--weight", ".", "--weight takes a number"))
    cases.append(("--weight", "1.5x", "--weight takes a number"))
    cases.append(("--weights", "e5", "--weights takes a number"))
    cases.append(("--labels", "nokey", "--labels takes key=value"))
    for c in cases:
        _usage(["widgets", "make", c[0], c[1]], c[2])
    _usage(["widgets", "make", "--name", "a", "--name=b"], "--name is given twice")
    _usage(["widgets", "make", "--labels", "a=1", "--labels", "a=2"], '--labels names the key "a" twice')
    _usage(["widgets", "login", "--password-file", "a", "--password-stdin"], "--password-file and --password-stdin: give one, once")
    _usage(["widgets", "login", "--password-stdin", "--password-file=a"], "--password-file and --password-stdin: give one, once")
    _usage(["widgets", "login", "--password-stdin=x"], "--password-stdin takes no value")
    _usage(["widgets", "make", "--name"], "--name needs a value")


def test_the_target_of_a_call() raises:
    # Proves: a call needs `--endpoint` of the form https://<host>[:<port>]
    # and a `--ca-file` it can read, and `--response-file` needs a path;
    # each is said before a credential is asked for. Catches a call to a
    # URL with a path, or one with no CA to trust.
    _usage(["gadgets", "list", "--token-stdin"], "a call needs --endpoint")
    var bad: List[String] = [
        "http://localhost", "https://", "https://host.example/path", "https://[]",
        "https://[zz]", "https://host.example:", "https://host.example:123456",
        "https://host.example:8a", "https://ho_st", "https://[::1",
        "https://host.example?x",
    ]
    for endpoint in bad:
        _usage(["gadgets", "list", "--endpoint", endpoint], "--endpoint takes https://<host>[:<port>]")
    var good = "https://localhost:" + String(closed_port())
    _usage(["gadgets", "list", "--endpoint", good], "a call needs --ca-file")
    var dir = _dir()
    _usage(["gadgets", "list", "--endpoint", good, "--ca-file", dir], "cannot read --ca-file " + dir)
    with open(dir + "/ca.pem", "w") as f:
        f.write("x")
    _usage(
        ["gadgets", "list", "--endpoint", good, "--ca-file", dir + "/ca.pem", "--response-file="],
        "--response-file needs a path",
    )


def test_an_endpoint_of_an_address_or_with_a_slash_is_one() raises:
    # Proves: an IPv6 address in brackets with a port, a name with a dot and
    # a dash, and a `/` at the end are endpoints: the call goes on to its
    # credential. Catches a good endpoint refused.
    var dir = _dir()
    with open(dir + "/ca.pem", "w") as f:
        f.write("x")
    var good: List[String] = ["https://[::1]:1", "https://h-1.example/", "https://h.example:65535"]
    for endpoint in good:
        _usage(
            ["gadgets", "list", "--endpoint", endpoint, "--ca-file", dir + "/ca.pem"],
            "a call needs exactly one of --token-file, --token-stdin and --github-oidc-audience",
        )


def test_the_verbs_that_are_not_gateway_calls_are_refused_by_name() raises:
    # Proves: the ssh commands, `xcode-push`, `tailnet-wait`, `releases wait`,
    # `xcode add`, `xcode verify` and `ssh <host-id>` are refused naming the
    # verb, exit 1, after their global flags are checked (a bad one is its
    # usage error) and before a `--`; `ssh-known-host` with no arguments is
    # its usage error. Catches a verb of the Rust `hk` that this build would
    # run as something else, or exit 0 doing nothing.
    var dir = _dir()
    var verbs = List[Tuple[List[String], String]]()
    verbs.append((_words(["ssh-proxy", "h-1"]), "ssh-proxy"))
    verbs.append((_words(["ssh-revoke", "--serial", "1"]), "ssh-revoke"))
    verbs.append((_words(["ssh-status", "--", "--help"]), "ssh-status"))
    verbs.append((_words(["xcode-push", "27.2"]), "xcode-push"))
    verbs.append((_words(["tailnet-wait", "--attempts", "2"]), "tailnet-wait"))
    verbs.append((_words(["releases", "wait", "--help"]), "releases wait"))
    verbs.append((_words(["xcode", "add"]), "xcode add"))
    verbs.append((_words(["xcode", "verify", "a.xip"]), "xcode verify"))
    verbs.append((_words(["ssh", "h-1"]), "ssh"))
    for verb in verbs:
        var ran = run_in(dir, commands(), STAMP, verb[0].copy())
        assert_equal(ran.stderr, "hk: hk " + verb[1] + " is not in this build of hk\n", verb[1])
        assert_equal(ran.code, 1, verb[1])
    var ran = run_in(dir, commands(), STAMP, ["tailnet-wait", "--timeout-secs=0"])
    assert_equal(ran.stderr, "hk: --timeout-secs takes a whole number of seconds, 1 to 999999\n")
    assert_equal(ran.code, 2)
    ran = run_in(dir, commands(), STAMP, ["ssh-known-host"])
    assert_equal(ran.stderr, "hk: ssh-known-host needs <pins-file> %H %t %K %f\n")
    assert_equal(ran.code, 2)
    ran = run_in(dir, commands(), STAMP, ["ssh-known-host", "pins", "h", "t", "k", "f"])
    assert_equal(ran.stderr, "hk: ssh-known-host is not in this build of hk\n")
    assert_equal(ran.code, 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
