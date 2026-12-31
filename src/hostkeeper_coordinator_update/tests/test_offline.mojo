# =============================================================================
# test_offline.mojo -- the offline `gh` verifier.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/offline_tests.rs: the pinned
# `gh` run offline with the daemon's environment and the release signer's
# identity, the files it is trusted with, and what its answers mean.
#
# Differences from the Rust tests:
# - `the_environment_is_the_daemons_verifiers_word_for_word` compared `env`
#   with the daemon's verifier, a Rust crate this package cannot call; the
#   test writes the daemon's environment out and holds `env` to it.
# - `a_trusted_root_or_an_asset_whose_path_is_not_utf8_runs_nothing` has no
#   counterpart: a Mojo `String` cannot hold a path that is not UTF-8. What
#   remains of "gh is given every path as text" is that every path is made
#   absolute before it is checked and run: that is its test below.
# - A link is made of `/proc/self/exe`, which is one on every Linux: the
#   package has no way to make a link, and `check` only reads its `lstat`.
# =============================================================================

from std.os.path import realpath
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_coordinator_update._posix import chmod_path
from hostkeeper_coordinator_update.contract import Commit, SIGNER_WORKFLOW, Signer
from hostkeeper_coordinator_update.fakes_offline import FakeExecSealed, FakeTrust
from hostkeeper_coordinator_update.files import absolute, is_dir, join, link_meta, make_dirs, write_file
from hostkeeper_coordinator_update.offline import (
    DEAD_PROXY,
    ISSUER,
    OfflineGh,
    OwnedByRootOr,
    PREDICATE,
    WHAT,
    complaint,
    env,
)
from hostkeeper_coordinator_update.ports import Attestation, PortError

comptime _ISSUER_TEXT = "https://token.actions.githubusercontent.com"
comptime _GH_ERROR = 'Error: verifying with issuer "sigstore.dev"'


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _commit() -> Commit:
    """The commit numbered 7: 39 zeros and a 7."""
    return Commit(unchecked=_repeat("0", 39) + "7")


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _join(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        out += String("|") + items[i]
    return out^


def _assert_strs(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    assert_equal(_join(got), _join(want))


def _printed(digest: String) -> String:
    """What `gh --format json` prints for one attestation by the release
    signer."""
    return (
        '[{"verificationResult":{"signature":{"certificate":{"buildSignerURI":"https://github.com/'
        + SIGNER_WORKFLOW
        + '@refs/heads/main","sourceRepositoryRef":"refs/heads/main","sourceRepositoryDigest":"'
        + _commit().as_str()
        + '"}},"statement":{"subject":[{"digest":{"sha256":"'
        + digest
        + '"}}]}}}]'
    )


struct _Setup(Movable):
    var dir: String
    var gh: String
    var root: String
    var home: String

    def __init__(out self, dir: String):
        self.dir = dir.copy()
        self.gh = join(dir, "bin/gh")
        self.root = join(dir, "lib/trusted_root.json")
        self.home = join(dir, "downloads/.gh")


def _setup(name: String) raises -> _Setup:
    var dir = test_tmpdir() + "/" + name
    make_dirs(dir, "make " + dir)
    return _Setup(dir)


struct _Outcome(Movable):
    var attested: List[Attestation]
    var failure: Optional[PortError]

    def __init__(out self, var attested: List[Attestation], var failure: Optional[PortError]):
        self.attested = attested^
        self.failure = failure^

    def text(self) -> String:
        """The error as it is written; empty when there was none."""
        if self.failure:
            return String(self.failure.value())
        return String()


def _verify(s: _Setup, exec: FakeExecSealed, trust: FakeTrust, bundle: Optional[String]) -> _Outcome:
    var gh = OfflineGh[FakeExecSealed, FakeTrust](s.gh, s.root, s.home, exec.share(), trust.share())
    try:
        var got = gh.verify(Signer.hostkeeper(), join(s.dir, "image.tar"), bundle, _commit())
        return _Outcome(got^, Optional[PortError]())
    except e:
        return _Outcome(List[Attestation](), Optional[PortError](e.copy()))


# Proves: the pinned gh is run once, by absolute path, in its scratch home
# (made), with exactly the daemon's verifier's environment (no token, the
# proxy that refuses every connection) and the arguments that pin the release
# signer (repository, workflow, ref, commit, hosted runner, issuer, predicate)
# to the bundle and the trusted root; what it printed is read back for the
# caller to check again.
# Catches: a gh run online or with a token, with a loosened signer identity,
# or an answer that is not read back.
def test_gh_runs_offline_with_the_daemons_environment_and_the_release_signers_identity() raises:
    var s = _setup("cu-offline-run")
    var exec = FakeExecSealed.says(True, _printed("ab12"), List[UInt8]())
    var bundle = join(s.dir, "image.tar.sigstore.json")
    var out = _verify(s, exec, FakeTrust.trusting_all(), Optional[String](bundle))
    assert_equal(out.text(), "")
    assert_equal(len(out.attested), 1)
    assert_equal(out.attested[0].signer_workflow, SIGNER_WORKFLOW)
    assert_equal(out.attested[0].source_ref, "refs/heads/main")
    assert_equal(out.attested[0].source_commit, _commit().as_str())
    var subjects: List[String] = ["ab12"]
    _assert_strs(out.attested[0].subjects, subjects)
    var runs = exec.runs()
    assert_equal(len(runs), 1)
    assert_equal(runs[0].program, absolute(s.gh))
    var want: List[String] = [
        "attestation",
        "verify",
        absolute(join(s.dir, "image.tar")),
        "--bundle",
        absolute(bundle),
        "--custom-trusted-root",
        absolute(s.root),
        "--cert-oidc-issuer",
        "https://token.actions.githubusercontent.com",
        "--predicate-type",
        "https://slsa.dev/provenance/v1",
        "--repo",
        "komira-ai/hostkeeper",
        "--signer-workflow",
        "komira-ai/hostkeeper/.github/workflows/artifacts.yml",
        "--source-ref",
        "refs/heads/main",
        "--source-digest",
        _commit().as_str(),
        "--deny-self-hosted-runners",
        "--format",
        "json",
    ]
    _assert_strs(runs[0].args, want)
    _assert_strs(runs[0].env, env(absolute(s.home)))
    assert_equal(runs[0].cwd, absolute(s.home))
    assert_true(is_dir(s.home))


# Proves: the updater's gh gets the environment the daemon's verifier gives
# its gh (written out here, as the Rust test compares it with the daemon's
# verifier), for the same home, and no name of it holds `TOKEN`.
# Catches: a change to the environment that the daemon's verifier does not
# follow, and a token reaching gh.
def test_the_environment_is_the_daemons_verifiers_word_for_word() raises:
    var home = String("/var/lib/hostkeeper-coordinator-update/.gh")
    var daemons: List[String] = [
        "PATH=/usr/bin:/bin",
        "HOME=/var/lib/hostkeeper-coordinator-update/.gh",
        "GH_CONFIG_DIR=/var/lib/hostkeeper-coordinator-update/.gh/config",
        "GH_NO_UPDATE_NOTIFIER=1",
        "GH_PROMPT_DISABLED=1",
        "NO_COLOR=1",
        "HTTPS_PROXY=http://127.0.0.1:9",
        "HTTP_PROXY=http://127.0.0.1:9",
        "ALL_PROXY=http://127.0.0.1:9",
    ]
    _assert_strs(env(home), daemons)
    assert_equal(String(DEAD_PROXY), "http://127.0.0.1:9")
    assert_equal(String(ISSUER), _ISSUER_TEXT)
    assert_equal(String(PREDICATE), "https://slsa.dev/provenance/v1")
    var got = env(home)
    for i in range(len(got)):
        var name = String(got[i].split("=")[0])
        assert_false(name.find("TOKEN").or_else(-1) >= 0)


# Proves: there is no online check (a request without a bundle runs nothing),
# and a gh or a trusted root the trust check refuses runs nothing, each with
# the reason.
# Catches: an online fallback, and a gh or trusted root that is run though
# untrusted.
def test_nothing_runs_without_a_bundle_or_with_an_untrusted_gh_or_trusted_root() raises:
    var s = _setup("cu-offline-refuse")
    var exec = FakeExecSealed.says(True, "[]", List[UInt8]())
    var bundle = join(s.dir, "b.json")
    var unbundled = _verify(s, exec, FakeTrust.trusting_all(), Optional[String]())
    assert_equal(unbundled.text(), String(WHAT) + ": the check is offline: it needs the bundle")
    var gh = _verify(s, exec, FakeTrust.all_but(absolute(s.gh)), Optional[String](bundle))
    assert_equal(gh.text(), String(WHAT) + ": --gh is not trusted: not this one")
    var root = _verify(s, exec, FakeTrust.all_but(absolute(s.root)), Optional[String](bundle))
    assert_equal(root.text(), String(WHAT) + ": --trusted-root is not trusted: not this one")
    assert_equal(len(exec.runs()), 0)


# Proves: gh's non-zero exit is the check's failure, with every line of its
# complaint (gh starts it with a blank line), cut and made printable; a
# silent failure, a gh that cannot start, a reply that is not JSON, and a home
# that cannot be made each fail by name.
# Catches: a refusal that loses gh's words, a complaint that is not bounded
# or not printable, and a failure that passes as an answer.
def test_a_refusal_of_gh_is_its_complaint_and_a_gh_that_cannot_run_or_answer_is_said() raises:
    var s = _setup("cu-offline-gh")
    var bundle = Optional[String](join(s.dir, "b.json"))
    var what = String(WHAT)
    var refused = FakeExecSealed.says(False, "", _bytes("\nError: verifying with issuer \"sigstore.dev\"\n"))
    assert_equal(_verify(s, refused, FakeTrust.trusting_all(), bundle).text(), what + ": " + _GH_ERROR)
    var two_bytes = _bytes("first\n\n  second ")
    two_bytes.append(UInt8(0xFF))
    two_bytes.append(UInt8(10))
    var two = FakeExecSealed.says(False, "", two_bytes^)
    assert_equal(_verify(s, two, FakeTrust.trusting_all(), bundle).text(), what + ": first; second ?")
    var long = FakeExecSealed.says(False, "", _bytes(_repeat("x", 500)))
    assert_equal(_verify(s, long, FakeTrust.trusting_all(), bundle).text(), what + ": " + _repeat("x", 300))
    var silent = FakeExecSealed.says(False, "", List[UInt8]())
    assert_equal(_verify(s, silent, FakeTrust.trusting_all(), bundle).text(), what + ": it failed and said nothing")
    var missing = FakeExecSealed.cannot_start("no such file")
    assert_equal(
        _verify(s, missing, FakeTrust.trusting_all(), bundle).text(),
        what + ": " + absolute(s.gh) + " could not be started: no such file",
    )
    var garbled = FakeExecSealed.says(True, "verified!", List[UInt8]())
    var not_json = _verify(s, garbled, FakeTrust.trusting_all(), bundle)
    assert_true(not_json.text().startswith(what + ": not JSON: "))

    var h = _setup("cu-offline-home")
    write_file(join(h.dir, "downloads"), "a file", "a file where the home goes")
    var ok = FakeExecSealed.says(True, "[]", List[UInt8]())
    var no_home = _verify(h, ok, FakeTrust.trusting_all(), Optional[String](join(h.dir, "b.json")))
    assert_true(no_home.text().startswith(what + ": make " + absolute(h.home) + ": "))
    assert_equal(len(ok.runs()), 0)


# Proves: gh is given every path made absolute, and the trust check is asked
# about the absolute gh and trusted root; a relative path is not passed on as
# it is. (What is left of the Rust test of paths that are not UTF-8.)
# Catches: a relative path that gh would read against its own home.
def test_every_path_is_made_absolute_before_the_check_and_the_run() raises:
    var dir = test_tmpdir() + "/cu-offline-relative"
    make_dirs(dir, "make " + dir)
    var exec = FakeExecSealed.says(True, "[]", List[UInt8]())
    var trust = FakeTrust.trusting_all()
    var gh = OfflineGh[FakeExecSealed, FakeTrust](
        "rel/gh", "rel/root.json", join(dir, "home"), exec.share(), trust.share()
    )
    var attested = List[Attestation]()
    try:
        attested = gh.verify(Signer.hostkeeper(), "rel/image.tar", Optional[String]("rel/b.json"), _commit())
    except e:
        assert_equal(String(e), "")
    assert_equal(len(attested), 0)
    var cwd = realpath(".")
    var checked: List[String] = [join(cwd, "rel/gh"), join(cwd, "rel/root.json")]
    _assert_strs(trust.checked(), checked)
    var runs = exec.runs()
    assert_equal(len(runs), 1)
    assert_equal(runs[0].program, join(cwd, "rel/gh"))
    assert_equal(runs[0].args[2], join(cwd, "rel/image.tar"))
    assert_equal(runs[0].args[4], join(cwd, "rel/b.json"))
    assert_equal(runs[0].args[6], join(cwd, "rel/root.json"))


# Proves the rule on owner and mode: root or the updater's own uid, and no
# write bit for the group or others, for the file and for its directory alike.
# Catches: a file of another user, or one others can write, that is believed.
def test_a_file_is_trusted_when_root_or_the_updater_owns_it_and_no_one_else_can_write_it() raises:
    var me = OwnedByRootOr(1000)
    var p = String("/x/gh")
    assert_false(Bool(me.judge(p, 0, 0o100755)))
    assert_false(Bool(me.judge(p, 1000, 0o100644)))
    assert_equal(me.judge(p, 1001, 0o100755).value(), "/x/gh is owned by uid 1001, not by root or uid 1000")
    assert_equal(me.judge(p, 0, 0o100775).value(), "/x/gh is writable by its group or others (mode 775)")
    assert_equal(me.judge(p, 1000, 0o40757).value(), "/x/gh is writable by its group or others (mode 757)")


# Proves, on files of this test's own user: a private file in a private
# directory is trusted; a group-writable file, a group-writable directory, a
# link, a directory and a missing file are not.
# Catches: a check that reads the file's mode but not its directory's, that
# follows a link, or that takes a directory or a missing file for a file.
def test_the_trust_check_reads_the_file_and_its_directory_and_refuses_a_link() raises:
    var dir = test_tmpdir() + "/cu-offline-trust"
    var lib = join(dir, "lib")
    make_dirs(lib, "make " + lib)
    var file = join(lib, "gh")
    write_file(file, "gh", "write " + file)
    var me = OwnedByRootOr(link_meta(file).uid)
    chmod_path(lib, 0o755)
    chmod_path(file, 0o755)
    assert_false(Bool(me.check(file)))
    chmod_path(file, 0o775)
    assert_equal(me.check(file).value(), file + " is writable by its group or others (mode 775)")
    chmod_path(file, 0o755)
    chmod_path(lib, 0o777)
    assert_equal(me.check(file).value(), lib + " is writable by its group or others (mode 777)")
    chmod_path(lib, 0o755)
    var not_files: List[String] = ["/proc/self/exe", lib]
    for i in range(len(not_files)):
        assert_equal(me.check(not_files[i]).value(), not_files[i] + " is not a regular file")
    var missing = join(lib, "missing")
    assert_true(me.check(missing).value().startswith(missing + ": "))


# Proves: gh's complaint keeps its non-blank lines trimmed, joined by `; `, cut
# at 300 characters, with a character that is not printable ASCII made `?`
# (one for each character, however many bytes it is).
# Catches: a complaint that counts bytes, not characters, or lets a control
# or non-ASCII character into the report.
def test_the_complaint_is_bounded_and_printable() raises:
    assert_equal(complaint(_bytes("a\r\n b \n")), "a; b")
    assert_equal(complaint(_bytes(String("caf") + chr(0xE9) + "\ttab")), "caf??tab")
    assert_equal(complaint(_bytes("\n  \n")), "it failed and said nothing")
    assert_equal(complaint(_bytes(_repeat(String(chr(0xE9)), 400))), _repeat("?", 300))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
