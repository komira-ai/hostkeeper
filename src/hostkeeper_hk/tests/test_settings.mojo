# =============================================================================
# test_settings.mojo -- the settings file and `hk settings init`.
# =============================================================================
#
# settings.rs's rules: `$HOME/.hostkeeper/hk.toml` gives `--endpoint`,
# `--ca-file` and `--token-file` their defaults, a flag on the command line
# wins, and an unknown key is said and ignored; `~/.hostkeeper` and the file
# must be the user's own, not links, not writable by group or others; and
# `hk settings init` writes the file, mode 0600, after one Xcode.List call to
# a stand-in coordinator (testing.mojo) is answered, and never over a file.
# =============================================================================

from std.os import makedirs, remove
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat, symlinkat
from libc.path_calls import lstat
from libc.process_calls import geteuid
from runtime_paths import test_tmpdir

from hostkeeper_hk import commands, fixture_commands
from hostkeeper_hk.testing import Ran, Reply, closed_port, lane, run_in, serve


comptime STAMP = "1.2.3+0123456789ab"
comptime TOKEN = "hk-operator-token-of-the-test"


def _fixture(name: String) raises -> String:
    with open("tls/" + name, "r") as f:
        return f.read()


struct Home(Movable):
    """A scratch home: a CA file, a token file (0600), and `.hostkeeper`
    (0700) when `made`."""

    var dir: String

    def __init__(out self, name: String, made: Bool = True) raises:
        self.dir = test_tmpdir() + "/settings_" + name
        makedirs(self.dir, exist_ok=True)
        with open(self.ca(), "w") as f:
            f.write(_fixture("root_ca.pem"))
        with open(self.token(), "w") as f:
            f.write(TOKEN + "\n")
        fchmodat(at_cwd(), self.token(), 0o600)
        if made:
            makedirs(self.hostkeeper(), exist_ok=True)
            fchmodat(at_cwd(), self.hostkeeper(), 0o700)

    def ca(self) -> String:
        return self.dir + "/ca.pem"

    def token(self) -> String:
        return self.dir + "/token"

    def hostkeeper(self) -> String:
        return self.dir + "/.hostkeeper"

    def file(self) -> String:
        return self.hostkeeper() + "/hk.toml"

    def write(self, text: String, mode: Int = 0o600) raises:
        with open(self.file(), "w") as f:
            f.write(text)
        fchmodat(at_cwd(), self.file(), mode)

    def hk(
        self,
        var words: List[String],
        real_table: Bool = False,
        stdin: String = "",
        other_owner: Bool = False,
    ) raises -> Ran:
        """`hk` with `words`, this home and the fixture's table (or the real
        one), run as this user (or as another)."""
        var table = commands() if real_table else fixture_commands()
        var uid = geteuid() + 1 if other_owner else geteuid()
        return run_in(self.dir, table, STAMP, words, stdin, home=self.dir, uid=uid)


def _usage(ran: Ran, message: String) raises:
    assert_equal(ran.stderr, "hk: " + message + "\n", message)
    assert_equal(ran.code, 2, message)


def test_the_file_gives_the_flags_a_call_lacks() raises:
    # Proves: a call with no `--endpoint`, `--ca-file` or `--token-file`
    # takes them from the settings file and reaches the stand-in with the
    # file's token; an unknown key is said on stderr and ignored, and
    # `xcode_mac` is a known key. Catches a file that is not read, or an
    # unknown key that stops the call.
    var home = Home("fill")
    var rt = lane()
    var server = serve(rt, _fixture("leaf_cert.pem"), _fixture("leaf_key.pem"), [Reply.answer(200, "{}")])
    home.write(
        'zeta = 1\nendpoint = "' + server.endpoint() + '"\nca_file = "' + home.ca()
        + '"\ntoken_file = "' + home.token() + '"\nxcode_mac = "m-1"\nalpha = "x"\n'
    )
    var ran = home.hk(["gadgets", "list"])
    var seen = server.finish()
    rt.shutdown()
    assert_equal(
        ran.stderr,
        "hk: " + home.file() + ": unknown key alpha ignored\nhk: " + home.file()
        + ": unknown key zeta ignored\n",
    )
    assert_equal(ran.stdout, "{}\n")
    assert_equal(seen[0].header("authorization"), "Bearer " + String(TOKEN))


def test_a_flag_wins_over_the_file_and_other_credentials_leave_its_token() raises:
    # Proves: a flag on the command line wins over the file's key; with
    # `--token-stdin` the file's `token_file` is not used (no second
    # credential); with every flag given the file is not read at all, so a
    # broken file does not matter. Catches the file overriding the operator.
    var home = Home("wins")
    var closed = "https://localhost:" + String(closed_port())
    home.write('endpoint = "https://localhost:1"\nca_file = "' + home.ca() + '"\ntoken_file = "' + home.token() + '"\n')
    var ran = home.hk(["gadgets", "list", "--endpoint", closed, "--token-stdin"], stdin=TOKEN)
    assert_true(ran.stderr.startswith("hk: no answer from " + closed + " ("), ran.stderr)
    home.write("not toml at all [")
    ran = home.hk(["gadgets", "list", "--endpoint", closed, "--ca-file", home.ca(), "--token-file", home.token()])
    assert_true(ran.stderr.startswith("hk: no answer from " + closed + " ("), ran.stderr)


def test_a_file_that_cannot_be_read_as_settings_is_refused() raises:
    # Proves: a file that is not TOML, not text, or gives a known key a
    # value that is not a string is the usage error naming the file. Catches
    # a broken file read as no file.
    var home = Home("broken")
    home.write("endpoint = 1\n")
    _usage(home.hk(["gadgets", "list"]), home.file() + ": endpoint must be a string")
    home.write("x = \xff\n")
    var ran = home.hk(["gadgets", "list"])
    assert_true(ran.stderr.startswith("hk: " + home.file() + ": "), ran.stderr)
    with open(home.file(), "w") as f:
        var bytes: List[UInt8] = [0x78, 0x20, 0x3D, 0x20, 0xFF, 0x0A]
        f.write_bytes(Span(bytes))
    _usage(home.hk(["gadgets", "list"]), home.file() + " is not text")
    home.write("[")
    ran = home.hk(["gadgets", "list"])
    assert_true(ran.stderr.startswith("hk: " + home.file() + ": "), ran.stderr)
    assert_equal(ran.code, 2)


def test_the_home_and_the_file_must_be_the_users_own() raises:
    # Proves: `~/.hostkeeper` or the file that is a link, of another owner,
    # writable by group or others, or of the wrong kind is refused naming
    # the path; with no home, no `~/.hostkeeper` or no file, there are no
    # settings. Catches settings read from a file someone else could have
    # written.
    var home = Home("trust")
    home.write('endpoint = "https://localhost:1"\n', 0o620)
    _usage(home.hk(["gadgets", "list"]), home.file() + " may be changed by its group or others; run chmod go-w on it")
    home.write('endpoint = "https://localhost:1"\n')
    _usage(
        home.hk(["gadgets", "list"], other_owner=True),
        home.hostkeeper() + " is not owned by the user running hk (user id "
        + String(geteuid() + 1) + "; its owner is " + String(geteuid()) + ")",
    )
    remove(home.file())
    symlinkat(home.token(), at_cwd(), home.file())
    _usage(home.hk(["gadgets", "list"]), home.file() + " is a link; hk does not follow it")
    remove(home.file())
    makedirs(home.file(), exist_ok=True)
    _usage(home.hk(["gadgets", "list"]), home.file() + " is not a regular file")
    var file_home = Home("file_home", made=False)
    with open(file_home.hostkeeper(), "w") as f:
        f.write("x")
    _usage(file_home.hk(["gadgets", "list"]), file_home.hostkeeper() + " is not a directory")
    # No `~/.hostkeeper`, and no home at all: no settings.
    var bare = Home("bare", made=False)
    _usage(bare.hk(["gadgets", "list"]), "a call needs --endpoint")
    var ran = run_in(bare.dir, fixture_commands(), STAMP, ["gadgets", "list"])
    _usage(ran, "a call needs --endpoint")
    # A home under a file cannot be looked at.
    var under = Home("under", made=False)
    var odd = Home("odd", made=False)
    ran = run_in(odd.dir, fixture_commands(), STAMP, ["gadgets", "list"], home=under.token(), uid=geteuid())
    assert_equal(
        ran.stderr,
        "hk: cannot look at " + under.token() + "/.hostkeeper: Not a directory (os error 20)\n",
    )


def test_settings_init_writes_the_file_after_one_answered_call() raises:
    # Proves: `hk settings init` with the three flags makes `~/.hostkeeper`
    # and `~/.hostkeeper/xcode` (0700), makes one Xcode.List call with them,
    # then writes the file (0600) with the three keys in byte order as the
    # Rust `toml` crate writes them, and says so; a second init does not
    # replace it. Catches a file written before the call, a file anyone may
    # read, or one overwritten.
    var home = Home("init", made=False)
    var rt = lane()
    var server = serve(rt, _fixture("leaf_cert.pem"), _fixture("leaf_key.pem"), [Reply.answer(200, '{"archives":[]}')])
    var endpoint = server.endpoint()
    var words: List[String] = [
        "settings", "init", "--endpoint", endpoint, "--ca-file", home.ca(),
        "--token-file", home.token(),
    ]
    var ran = home.hk(words.copy(), real_table=True)
    var seen = server.finish()
    rt.shutdown()
    assert_equal(ran.stderr, "")
    assert_equal(ran.stdout, "wrote " + home.file() + "; the coordinator answered Xcode.List\n")
    assert_equal(ran.code, 0)
    assert_equal(seen[0].request_line(), "POST /hostkeeper.operator.v1.Xcode/List HTTP/1.1")
    assert_equal(seen[0].body, "{}")
    with open(home.file(), "r") as f:
        assert_equal(
            f.read(),
            'ca_file = "' + home.ca() + '"\nendpoint = "' + endpoint + '"\ntoken_file = "'
            + home.token() + '"\n',
        )
    assert_equal(lstat(home.file()).value().mode, 0o600)
    assert_equal(lstat(home.hostkeeper()).value().mode, 0o700)
    assert_equal(lstat(home.hostkeeper() + "/xcode").value().mode, 0o700)
    _usage(home.hk(words^, real_table=True), home.file() + " exists; settings init does not replace it")


def test_settings_init_writes_nothing_when_the_call_fails() raises:
    # Proves: a refused Xcode.List says the refusal and that the file was
    # not written, with the refusal's exit; a call with no answer or a usage
    # error of the call says it with the path not written. Catches a file
    # written that was never shown to work.
    var home = Home("init_fails", made=False)
    var rt = lane()
    var server = serve(
        rt,
        _fixture("leaf_cert.pem"),
        _fixture("leaf_key.pem"),
        [Reply.answer(401, '{"code":"UNAUTHENTICATED","reason":"bad_token"}')],
    )
    var ran = home.hk(
        ["settings", "init", "--endpoint", server.endpoint(), "--ca-file", home.ca(), "--token-file", home.token()],
        real_table=True,
    )
    _ = server.finish()
    rt.shutdown()
    assert_equal(
        ran.stderr,
        "hk: the coordinator answered UNAUTHENTICATED\nrefused: bad_token\nhk: " + home.file()
        + " was not written\n",
    )
    assert_equal(ran.code, 3)
    assert_false(exists(home.file()))
    var closed = "https://localhost:" + String(closed_port())
    ran = home.hk(
        ["settings", "init", "--endpoint", closed, "--ca-file", home.ca(), "--token-file", home.token()],
        real_table=True,
    )
    assert_true(ran.stderr.startswith("hk: no answer from " + closed + " ("), ran.stderr)
    assert_true(ran.stderr.endswith("; " + home.file() + " was not written\n"), ran.stderr)
    assert_equal(ran.code, 1)
    _usage(
        home.hk(
            ["settings", "init", "--endpoint", closed, "--ca-file", home.dir, "--token-file", home.token()],
            real_table=True,
        ),
        "cannot read --ca-file " + home.dir + "; " + home.file() + " was not written",
    )


def test_the_usage_errors_of_settings() raises:
    # Proves: `settings` alone prints its help on stderr and exits 2;
    # another word, an unknown flag, a missing flag, another credential, a
    # bad endpoint, a relative path, no home, a home that cannot be made and
    # a table without Xcode.List are each refused. Catches an init that
    # writes a file it could not have checked.
    var home = Home("usage", made=False)
    var ran = home.hk(["settings"])
    assert_equal(ran.code, 2)
    assert_true(ran.stderr.startswith("hk settings init --endpoint URL"))
    _usage(home.hk(["settings", "list"]), "settings takes the one word init; 'hk settings --help' says what it does")
    _usage(home.hk(["settings", "--bogus"]), "hk settings has no flag --bogus")
    _usage(home.hk(["settings", "init"]), "hk settings init needs --endpoint, --ca-file and --token-file")
    _usage(
        home.hk(["settings", "init", "--token-stdin"]),
        "hk settings init takes --token-file only: --token-stdin, --github-oidc-audience and --response-file are not for it",
    )
    var good = "https://localhost:1"
    var all: List[String] = ["settings", "init", "--endpoint", good, "--ca-file", home.ca(), "--token-file", home.token()]
    _usage(
        home.hk(["settings", "init", "--endpoint", "http://x.example", "--ca-file", home.ca(), "--token-file", home.token()]),
        "--endpoint takes https://<host>[:<port>]",
    )
    ran = home.hk(all.copy())
    assert_equal(ran.stderr, "hk: this hk has no Xcode.List method to try the settings with\n")
    assert_equal(ran.code, 1)
    _usage(
        home.hk(["settings", "init", "--endpoint", good, "--ca-file", "ca.pem", "--token-file", home.token()], real_table=True),
        "--ca-file is kept in the settings file, so it takes an absolute path",
    )
    _usage(
        home.hk(["settings", "init", "--endpoint", good, "--ca-file", home.ca(), "--token-file", "token"], real_table=True),
        "--token-file is kept in the settings file, so it takes an absolute path",
    )
    ran = run_in(home.dir, commands(), STAMP, all.copy())
    assert_equal(ran.stderr, "hk: hk settings init keeps its file under $HOME, which is not set\n")
    assert_equal(ran.code, 1)
    ran = run_in(home.dir, commands(), STAMP, all.copy(), home=home.dir + "/missing/house", uid=geteuid())
    assert_equal(
        ran.stderr,
        "hk: cannot make " + home.dir + "/missing/house/.hostkeeper: No such file or directory (os error 2)\n",
    )
    assert_equal(ran.code, 1)
    ran = home.hk(["settings", "-h"])
    assert_equal(ran.code, 0)
    assert_true(ran.stdout.startswith("hk settings init --endpoint URL"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
