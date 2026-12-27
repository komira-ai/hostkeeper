# =============================================================================
# test_gh_verify.mojo -- the `gh attestation verify` verifier `GhVerifier`: the arguments and the environment it gives `gh`, how
# it reads `gh`'s verdict, the ref globs, the escaping of the signer's pattern, the trust check before a run, the paths made
# absolute, and the first line of a complaint.
# =============================================================================
#
# The port of the tests of crates/hostkeeper-package/src/gh_tests.rs that run `GhVerifier` over its fake runner and fake file
# trust, with the same names (the tests of `OwnedBy` and `judge` are test_gh_trust.mojo, those of `SystemRunner` are
# test_gh_runner.mojo).
#
# The Rust `FakeRunner` (a closure answers each spawn) is `_FakeRunner`: it records every spawn in a list its copies share and
# answers from data (`_Answer`: an exit code or none for a signal, whether the deadline killed it, the standard error, or that
# the program cannot start). `FakeTrust` refuses the paths it was told to. Paths are text. A `Path::absolute` of the Rust
# tests is the working directory (`cwd`) joined with the relative path, which is what it is without touching the file system.
#
# `the_signer_pattern_matches_the_complete_signer_uri_and_only_that` compiles the pattern with Rust's `regex`; komira has no
# regular-expression library, so here the pattern is read by a matcher of the test itself (`_compile`, `_match_from`) that
# understands what the pattern uses (anchors, escaped metacharacters, `[^x]+`) and raises on anything else. Every case is kept.
#
# New in the Mojo port: the arguments and the environment are asked of `args` and `env` directly too; a complaint is cut at 160
# characters (not bytes) and a first line that is empty is empty.
# =============================================================================

from std.memory import ArcPointer
from std.pathlib import cwd
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex, TrustedSigners
from hostkeeper_package.fakes import signers, stamp_at
from hostkeeper_package.gh import (
    DEAD_PROXY,
    ISSUER,
    PREDICATE,
    EnvVar,
    FileTrust,
    GhVerifier,
    Ran,
    Runner,
    Spawn,
    TrustError,
    complaint,
    quote_meta,
    signer_identity,
)
from hostkeeper_package.ports import Attest, Attested, CommitId, SourceRef, VerifyError
from hostkeeper_package._sys import IoError
from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.fakes import FakeClock

comptime COMMIT = "0123456789abcdef0123456789abcdef01234567"
comptime IDENTITY = "^https://github\\.com/example-org/[^/]+/\\.github/workflows/artifacts\\.yml@refs/[^@]+$"
comptime META = "\\.+*?()|[]{}^$"
"""The characters that mean something in a Go regular expression (`regexp.QuoteMeta`'s set), 14 of them."""
comptime GH = "/opt/tools/gh"
comptime ROOT = "/opt/tools/trusted_root.json"
comptime HOME = "/opt/state/gh-scratch"


struct _Case(Copyable, Movable):
    """What a test asks the verifier about."""

    var signers: TrustedSigners
    var archive: String
    var bundle: String
    var sha: Sha256Hex
    var commit: CommitId
    var source_ref: SourceRef
    var deadline: Stamp

    def __init__(out self, var signers: TrustedSigners, source_ref: String) raises:
        self.signers = signers^
        self.archive = "/srv/pkg/archive.tar.zst"
        self.bundle = "/srv/pkg/archive.bundle.json"
        self.sha = Sha256Hex.parse(String("ab") * 32).value().copy()
        self.commit = CommitId.new(COMMIT).value().copy()
        self.source_ref = SourceRef.new(source_ref).value().copy()
        self.deadline = stamp_at(FakeClock(), 1500)

    def request(self) -> Attest:
        return Attest(
            self.archive,
            self.bundle,
            self.sha.copy(),
            self.commit.copy(),
            self.source_ref.copy(),
            self.signers.copy(),
            self.deadline.copy(),
        )


def _refs(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name.copy())
    return out^


def _sample() raises -> _Case:
    return _Case(signers("example-org", ".github/workflows/artifacts.yml", _refs("refs/heads/main")), "refs/heads/main")


struct _Answer(Copyable, Movable):
    """How the fake runner answers a spawn."""

    var start_fails: Bool
    var code: Optional[Int]
    var timed_out: Bool
    var stderr: String

    def __init__(out self, code: Optional[Int], timed_out: Bool = False, stderr: String = "", start_fails: Bool = False):
        self.start_fails = start_fails
        self.code = code.copy()
        self.timed_out = timed_out
        self.stderr = stderr.copy()


def _exit_zero() -> _Answer:
    return _Answer(Optional[Int](0))


struct _Spawns(Movable):
    var all: List[Spawn]

    def __init__(out self):
        self.all = List[Spawn]()


struct _FakeRunner(Runner, Copyable, Movable):
    """Records each spawn, in a list its copies share, and answers as its data says."""

    var spawns: ArcPointer[_Spawns]
    var answer: _Answer

    def __init__(out self, spawns: ArcPointer[_Spawns], var answer: _Answer):
        self.spawns = spawns.copy()
        self.answer = answer^

    def run(self, spawn: Spawn) raises IoError -> Ran:
        self.spawns[].all.append(spawn.copy())
        if self.answer.start_fails:
            raise IoError.own(IoError.NOT_FOUND, "no such file or directory")
        var ran = Ran.default()
        ran.code = self.answer.code.copy()
        ran.timed_out = self.answer.timed_out
        var raw = self.answer.stderr.as_bytes()
        for i in range(len(raw)):
            ran.stderr.append(raw[i])
        return ran^


struct _FakeTrust(FileTrust, Copyable, Movable):
    """Trusts every path except those it was told to refuse."""

    var refuse: List[String]

    def __init__(out self, var refuse: List[String]):
        self.refuse = refuse^

    def check(self, path: String) raises TrustError:
        for i in range(len(self.refuse)):
            if self.refuse[i] == path:
                raise TrustError.not_regular()


comptime _Verifier = GhVerifier[_FakeRunner, _FakeTrust]


struct _Rig(Movable):
    """A verifier over a fake runner, and the spawns the runner saw."""

    var verifier: _Verifier
    var spawns: ArcPointer[_Spawns]

    def __init__(out self, var verifier: _Verifier, spawns: ArcPointer[_Spawns]):
        self.verifier = verifier^
        self.spawns = spawns.copy()


def _rig_at(gh: String, root: String, home: String, var answer: _Answer, var refuse: List[String]) -> _Rig:
    var spawns = ArcPointer[_Spawns](_Spawns())
    var verifier = _Verifier(gh, root, home, _FakeRunner(spawns, answer^), _FakeTrust(refuse^))
    return _Rig(verifier^, spawns)


def _rig(var answer: _Answer) -> _Rig:
    return _rig_at(GH, ROOT, HOME, answer^, List[String]())


def _rig_refusing(var answer: _Answer, refuse: String) -> _Rig:
    return _rig_at(GH, ROOT, HOME, answer^, _refs(refuse))


def _attested(rig: _Rig, scenario: _Case) raises -> Attested:
    """What the verifier confirms; raises when it refuses."""
    try:
        return rig.verifier.verify(scenario.request())
    except e:
        raise Error("refused: " + String(e))


def _refusal(rig: _Rig, scenario: _Case) raises -> VerifyError:
    """What the verifier refuses with; raises when it confirms."""
    try:
        _ = rig.verifier.verify(scenario.request())
    except e:
        return e.copy()
    raise Error("taken: the verifier confirmed")


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i], "argument " + String(i))


def _expected_args(scenario: _Case) -> List[String]:
    """The arguments `gh` should get for `scenario` under the sample rig."""
    var args = _refs("attestation", "verify", "/srv/pkg/archive.tar.zst")
    args.append("--bundle")
    args.append("/srv/pkg/archive.bundle.json")
    args.append("--custom-trusted-root")
    args.append(ROOT)
    args.append("--owner")
    args.append("example-org")
    args.append("--cert-identity-regex")
    args.append(IDENTITY)
    args.append("--cert-oidc-issuer")
    args.append(ISSUER)
    args.append("--source-ref")
    args.append(scenario.source_ref.as_str())
    args.append("--source-digest")
    args.append(COMMIT)
    args.append("--predicate-type")
    args.append(PREDICATE)
    if scenario.signers.hosted_runner:
        args.append("--deny-self-hosted-runners")
    return args^


def _absolute(text: String) raises -> String:
    return String(cwd()) + "/" + text


def _has_env(env: List[EnvVar], name: String, value: String) -> Bool:
    for i in range(len(env)):
        if env[i].name == name and env[i].value == value:
            return True
    return False


# Proves `gh` gets every argument of the configured signer in a fixed order, is started by the absolute path it was built with in
# the home as its working directory with the request's deadline, runs once, and exit 0 is the attested commit and ref. Catches an
# argument dropped, reordered or taken from anywhere but the config and request.
def test_gh_is_asked_for_exactly_the_configured_signer() raises:
    var scenario = _sample()
    var rig = _rig(_exit_zero())
    var attested = _attested(rig, scenario)
    assert_true(attested == Attested(scenario.commit.copy(), scenario.source_ref.copy()))
    assert_equal(len(rig.spawns[].all), 1)
    var spawn = rig.spawns[].all[0].copy()
    assert_equal(spawn.program, GH)
    assert_equal(spawn.cwd, HOME)
    assert_true(spawn.deadline == scenario.deadline)
    var want = _refs("attestation", "verify", "/srv/pkg/archive.tar.zst")
    want.append("--bundle")
    want.append("/srv/pkg/archive.bundle.json")
    want.append("--custom-trusted-root")
    want.append("/opt/tools/trusted_root.json")
    want.append("--owner")
    want.append("example-org")
    want.append("--cert-identity-regex")
    want.append(IDENTITY)
    want.append("--cert-oidc-issuer")
    want.append("https://token.actions.githubusercontent.com")
    want.append("--source-ref")
    want.append("refs/heads/main")
    want.append("--source-digest")
    want.append(COMMIT)
    want.append("--predicate-type")
    want.append("https://slsa.dev/provenance/v1")
    want.append("--deny-self-hosted-runners")
    _same(spawn.args, want)
    _same(rig.verifier.args(scenario.request(), ROOT), want)


# Proves `--deny-self-hosted-runners` is passed only when the config asks for hosted runners, and is the only difference. Catches
# a flag that is always passed, or never.
def test_hosted_runner_false_omits_the_self_hosted_denial() raises:
    var open_case = _sample()
    open_case.signers.hosted_runner = False
    var rig_open = _rig(_exit_zero())
    _ = _attested(rig_open, open_case)
    var want = _expected_args(open_case)
    _same(rig_open.spawns[].all[0].args, want)
    assert_equal(want[len(want) - 1], PREDICATE)

    var hosted = _sample()
    var rig_hosted = _rig(_exit_zero())
    _ = _attested(rig_hosted, hosted)
    var with_flag = _expected_args(hosted)
    want.append("--deny-self-hosted-runners")
    _same(with_flag, want)
    _same(rig_hosted.spawns[].all[0].args, want)


# Proves `gh` gets a fixed environment (a fixed `PATH`, the scratch home and a configuration directory in it, no prompts, update
# notices or colour) and a proxy that refuses connections, and nothing else: nine variables, none inherited. Catches a token, a
# real proxy or any host variable reaching `gh`.
def test_gh_gets_a_fixed_environment_and_a_dead_proxy() raises:
    var scenario = _sample()
    var rig = _rig(_exit_zero())
    _ = _attested(rig, scenario)
    var env = rig.spawns[].all[0].env.copy()
    assert_equal(len(env), 9)
    assert_true(_has_env(env, "ALL_PROXY", "http://127.0.0.1:9"))
    assert_true(_has_env(env, "GH_CONFIG_DIR", "/opt/state/gh-scratch/config"))
    assert_true(_has_env(env, "GH_NO_UPDATE_NOTIFIER", "1"))
    assert_true(_has_env(env, "GH_PROMPT_DISABLED", "1"))
    assert_true(_has_env(env, "HOME", "/opt/state/gh-scratch"))
    assert_true(_has_env(env, "HTTPS_PROXY", "http://127.0.0.1:9"))
    assert_true(_has_env(env, "HTTP_PROXY", "http://127.0.0.1:9"))
    assert_true(_has_env(env, "NO_COLOR", "1"))
    assert_true(_has_env(env, "PATH", "/usr/bin:/bin"))
    assert_equal(DEAD_PROXY, "http://127.0.0.1:9")
    var direct = rig.verifier.env("/elsewhere")
    assert_equal(len(direct), 9)
    assert_true(_has_env(direct, "HOME", "/elsewhere"))
    assert_true(_has_env(direct, "GH_CONFIG_DIR", "/elsewhere/config"))


# Proves a ref a glob matches runs `gh` once with that ref; a ref no glob matches is rejected with the exact message and `gh` is
# never run; a second glob can match. Catches a ref outside the config reaching `gh`, or only the first glob being consulted.
def test_each_configured_ref_pattern_is_matched_and_a_ref_outside_them_is_rejected_without_running_gh() raises:
    var main = _sample()
    var rig_main = _rig(_exit_zero())
    _ = _attested(rig_main, main)
    assert_equal(len(rig_main.spawns[].all), 1)
    _same(rig_main.spawns[].all[0].args, _expected_args(main))

    var outside = _refs("refs/tags/v1.2.3", "refs/heads/topic", "refs/heads")
    for i in range(len(outside)):
        var scenario = _Case(
            signers("example-org", ".github/workflows/artifacts.yml", _refs("refs/heads/main")), outside[i]
        )
        var rig_out = _rig(_exit_zero())
        var refusal = _refusal(rig_out, scenario)
        assert_equal(String(refusal), "not attested by the trusted signer: the ref " + outside[i] + " matches none of the trusted signer's refs")
        assert_true(refusal == VerifyError.rejected("the ref " + outside[i] + " matches none of the trusted signer's refs"))
        assert_equal(len(rig_out.spawns[].all), 0)

    var allowed = _refs("refs/heads/main", "refs/heads/release/1")
    for i in range(len(allowed)):
        var scenario = _Case(
            signers("example-org", ".github/workflows/artifacts.yml", _refs("refs/heads/main", "refs/heads/release/*")),
            allowed[i],
        )
        var rig_two = _rig(_exit_zero())
        _ = _attested(rig_two, scenario)
        assert_equal(len(rig_two.spawns[].all), 1)


# Proves every regular-expression metacharacter is preceded by one backslash and nothing else changes, in the quoting and in the
# identity built from the config. Catches a workflow or organisation interpolated into the pattern unescaped.
def test_the_workflow_value_is_escaped_not_interpolated() raises:
    var escaped = String()
    var count = 0
    for c in String(META).codepoints():
        escaped += "\\"
        escaped += String(c)
        count += 1
    assert_equal(count, 14)
    assert_equal(quote_meta(META), escaped)
    assert_equal(quote_meta("a" + String(META) + "b"), "a" + escaped + "b")
    assert_equal(quote_meta("release-1_a/b"), "release-1_a/b")
    assert_equal(quote_meta(""), "")

    var both = signers("a.b", "w[1]*.yml", _refs("refs/heads/main"))
    assert_equal(signer_identity(both), "^https://github\\.com/a\\.b/[^/]+/w\\[1\\]\\*\\.yml@refs/[^@]+$")
    var everything = signers(META, META, _refs("refs/heads/main"))
    assert_equal(signer_identity(everything), "^https://github\\.com/" + escaped + "/[^/]+/" + escaped + "@refs/[^@]+$")


# Proves the ways a run ends without success are told apart: a `gh` that cannot start is unavailable, one killed at the deadline
# is timed out whatever its code, a non-zero exit is rejected with the first line of its complaint (cut to 160 characters, a
# control character replaced), a silent non-zero exit is rejected with nothing, and one ended by a signal is unavailable.
# Catches a start failure reported as a verdict, a timeout reported as a rejection, a signal taken for a verdict, and a
# complaint passed on raw or uncut.
def test_a_gh_that_cannot_start_is_unavailable_a_gh_killed_at_the_deadline_is_timed_out_and_a_nonzero_exit_is_rejected() raises:
    var scenario = _sample()
    var missing = _rig(_Answer(None, False, "", True))
    assert_true(_refusal(missing, scenario) == VerifyError.unavailable())

    var slow = _rig(_Answer(None, True, "killed"))
    assert_true(_refusal(slow, scenario) == VerifyError.timed_out())

    var slow_exit = _rig(_Answer(Optional[Int](0), True))
    assert_true(_refusal(slow_exit, scenario) == VerifyError.timed_out())

    var long = "gh: " + chr(7) + "bell " + String("y") * 200 + "\nsecond line"
    var failed = _rig(_Answer(Optional[Int](1), False, long))
    var want = "gh: ?bell " + String("y") * 150
    assert_equal(want.byte_length(), 160)
    assert_true(_refusal(failed, scenario) == VerifyError.rejected(want))

    var silent = _rig(_Answer(Optional[Int](2)))
    assert_true(_refusal(silent, scenario) == VerifyError.rejected(""))

    var signalled = _rig(_Answer(None))
    assert_true(_refusal(signalled, scenario) == VerifyError.unavailable())


# Proves an untrusted `gh`, or an untrusted trusted root, gives no verdict and runs nothing: unavailable, not a rejection of the
# package. Catches a `gh` or root run without the trust check, or a refusal reported as a rejection.
def test_an_untrusted_gh_or_trusted_root_is_unavailable_and_nothing_runs() raises:
    var scenario = _sample()
    var refused = _refs(GH, ROOT)
    for i in range(len(refused)):
        var rig = _rig_refusing(_exit_zero(), refused[i])
        assert_true(_refusal(rig, scenario) == VerifyError.unavailable(), refused[i])
        assert_equal(len(rig.spawns[].all), 0, refused[i])


struct _Piece(Copyable, Movable):
    """One piece of the signer pattern: a byte that must be there, or one or more bytes that are not `byte`."""

    var literal: Bool
    var byte: UInt8

    def __init__(out self, literal: Bool, byte: UInt8):
        self.literal = literal
        self.byte = byte


def _compile(pattern: String) raises -> List[_Piece]:
    """The pieces of an anchored pattern of the shape the verifier writes: `^`, bytes (a metacharacter escaped by a backslash),
    classes `[^x]+`, and `$`. Raises on any other construct, so a pattern that grows one cannot be taken for matched."""
    var bytes = pattern.as_bytes()
    var n = len(bytes)
    if n < 2 or bytes[0] != UInt8(ord("^")) or bytes[n - 1] != UInt8(ord("$")):
        raise Error("not anchored: " + pattern)
    var out = List[_Piece]()
    var i = 1
    while i < n - 1:
        var c = bytes[i]
        if c == UInt8(ord("\\")):
            if i + 1 >= n - 1:
                raise Error("dangling escape: " + pattern)
            out.append(_Piece(True, bytes[i + 1]))
            i += 2
        elif c == UInt8(ord("[")):
            if i + 4 >= n - 1 or bytes[i + 1] != UInt8(ord("^")) or bytes[i + 3] != UInt8(ord("]")) or bytes[i + 4] != UInt8(ord("+")):
                raise Error("not a class of the shape [^x]+: " + pattern)
            out.append(_Piece(False, bytes[i + 2]))
            i += 5
        elif c == UInt8(ord("+")) or c == UInt8(ord("*")) or c == UInt8(ord("?")) or c == UInt8(ord("(")) or c == UInt8(ord("|")):
            raise Error("a construct the matcher does not read: " + pattern)
        else:
            out.append(_Piece(True, c))
            i += 1
    return out^


def _match_from(pieces: List[_Piece], piece: Int, text: Span[UInt8, _], at: Int) -> Bool:
    """Whether `pieces[piece:]` match all of `text[at:]`."""
    if piece == len(pieces):
        return at == len(text)
    if pieces[piece].literal:
        return at < len(text) and text[at] == pieces[piece].byte and _match_from(pieces, piece + 1, text, at + 1)
    var length = 0
    while at + length < len(text) and text[at + length] != pieces[piece].byte:
        length += 1
        if _match_from(pieces, piece + 1, text, at + length):
            return True
    return False


def _matches(pattern: String, text: String) raises -> Bool:
    """Whether the anchored pattern `pattern` matches all of `text`. The pattern uses only what an extended regular
    expression has and the verifier writes (escaped metacharacters, `[^x]+`, the two anchors); komira has no regular-expression
    library, so it is read here."""
    return _match_from(_compile(pattern), 0, text.as_bytes(), 0)


# Proves the signer pattern matches the whole signer URI of the configured workflow in any repository of the organisation, and
# nothing else. Catches a pattern that is only a prefix (a workflow named `artifacts.yml@other.example` passing as
# `artifacts.yml`), an unanchored end, another organisation, a repository path of another depth, and a suffix after the ref.
def test_the_signer_pattern_matches_the_complete_signer_uri_and_only_that() raises:
    var configured = signers("example-org", ".github/workflows/artifacts.yml", _refs("refs/heads/main"))
    var pattern = signer_identity(configured)
    assert_equal(pattern, IDENTITY)
    var base = "https://github.com/example-org/tool-a/.github/workflows/artifacts.yml"
    var good = List[String]()
    good.append(base + "@refs/heads/main")
    good.append(base + "@refs/tags/v1.2.3")
    good.append("https://github.com/example-org/other-tool/.github/workflows/artifacts.yml@refs/heads/x")
    for i in range(len(good)):
        assert_true(_matches(pattern, good[i]), good[i])
    var bad = List[String]()
    bad.append(base + "@other.example@refs/heads/main")
    bad.append(base + "@refs/heads/main@x")
    bad.append(base + "@")
    bad.append(base + "@heads/main")
    bad.append(base)
    bad.append("https://github.com/other-org/tool-a/.github/workflows/artifacts.yml@refs/heads/main")
    bad.append("https://github.com/example-org/a/b/.github/workflows/artifacts.yml@refs/heads/main")
    bad.append("https://github.com/example-org//.github/workflows/artifacts.yml@refs/heads/main")
    bad.append("https://github.com/example-org/tool-a/.github/workflows/artifactsXyml@refs/heads/main")
    bad.append("https://github.com/example-org/tool-a/.github/workflows/release.yml@refs/heads/main")
    bad.append("x" + base + "@refs/heads/main")
    for i in range(len(bad)):
        assert_false(_matches(pattern, bad[i]), bad[i])


# Proves a relative archive, bundle, `gh`, trusted root or home reaches `gh` as an absolute path against the daemon's working
# directory, the trust check is made on the absolute `gh`, and one that is refused runs nothing. Catches a relative path handed
# to a child that runs in another directory.
def test_relative_paths_reach_gh_as_absolute_paths() raises:
    var scenario = _sample()
    scenario.archive = "packages/svc/archive.tar.zst"
    scenario.bundle = "packages/svc/.fetch-1-2.json"
    var rig = _rig_at("bin/gh", "etc/root.json", "state/home", _exit_zero(), List[String]())
    _ = _attested(rig, scenario)
    var spawn = rig.spawns[].all[0].copy()
    assert_equal(spawn.program, _absolute("bin/gh"))
    assert_equal(spawn.cwd, _absolute("state/home"))
    assert_true(spawn.program.startswith("/") and spawn.cwd.startswith("/"))
    assert_equal(spawn.args[2], _absolute("packages/svc/archive.tar.zst"))
    assert_equal(spawn.args[4], _absolute("packages/svc/.fetch-1-2.json"))
    assert_equal(spawn.args[6], _absolute("etc/root.json"))
    var home = _absolute("state/home")
    assert_true(_has_env(spawn.env, "HOME", home))
    assert_true(_has_env(spawn.env, "GH_CONFIG_DIR", home + "/config"))

    var refused = _rig_at("bin/gh", "etc/root.json", "state/home", _exit_zero(), _refs(_absolute("bin/gh")))
    assert_true(_refusal(refused, scenario) == VerifyError.unavailable())
    assert_equal(len(refused.spawns[].all), 0)


# Proves a path that cannot be made absolute (an empty one: `gh`, the trusted root, the home, the archive or the bundle) gives no
# verdict and runs nothing. Catches an empty path passed to the child, or reported as a rejection of the package.
def test_a_path_that_cannot_be_made_absolute_is_unavailable_and_nothing_runs() raises:
    for empty in range(3):
        var paths = _refs(GH, ROOT, HOME)
        paths[empty] = String()
        var rig = _rig_at(paths[0], paths[1], paths[2], _exit_zero(), List[String]())
        assert_true(_refusal(rig, _sample()) == VerifyError.unavailable(), "path " + String(empty))
        assert_equal(len(rig.spawns[].all), 0, "path " + String(empty))
    var no_archive = _sample()
    no_archive.archive = ""
    var no_bundle = _sample()
    no_bundle.bundle = ""
    var cases = List[_Case]()
    cases.append(no_archive^)
    cases.append(no_bundle^)
    for i in range(len(cases)):
        var rig = _rig(_exit_zero())
        assert_true(_refusal(rig, cases[i]) == VerifyError.unavailable())
        assert_equal(len(rig.spawns[].all), 0)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


# Proves the complaint is the first line, printable ASCII only, at most 160 characters: later lines do not leak in, a carriage
# return ends the line, control characters and bytes that are not UTF-8 are one `?` each, a character beyond ASCII is one `?`
# whatever its bytes, an empty first line is empty, and the cut counts characters. Catches later lines leaking in, control or
# non-UTF-8 bytes passing through, and no cut.
def test_complaint_keeps_one_short_printable_line() raises:
    assert_equal(complaint(List[UInt8]()), "")
    assert_equal(complaint(_bytes(String("z") * 200)), String("z") * 160)
    assert_equal(complaint(_bytes("first line\nsecond line\n")), "first line")
    assert_equal(complaint(_bytes("windows line\r\nnext")), "windows line")
    var invalid = List[UInt8]()
    invalid.append(0xFF)
    invalid.append(0xFE)
    invalid.extend(_bytes("abc"))
    assert_equal(complaint(invalid), "??abc")
    assert_equal(complaint(_bytes("tab\there " + chr(27) + "[0m")), "tab?here ?[0m")
    assert_equal(complaint(_bytes("café")), "caf?")
    assert_equal(complaint(_bytes("\nsecond")), "")
    assert_equal(complaint(_bytes(String("é") * 200)), String("?") * 160)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
