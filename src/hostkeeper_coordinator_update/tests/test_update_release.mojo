# =============================================================================
# test_update_release.mojo -- the update's refusals: what docker says, a
# field the inspect lacks, a failed marker, a release that does not check out,
# a tarball that names no digests, an image docker loaded that is not the
# verified one, and the program's own directory check.
# =============================================================================
#
# The port of the second half of the tests of crates/xtask/src/coordinator_update/
# tests.rs (the first half is in test_update.mojo). Where a message carries
# the text of a library (komira's json parser), the test holds the prefix the
# Rust's text has and not the library's words.
# =============================================================================

from hostkeeper_config import Platform
from std.memory import ArcPointer
from json import parse_json_value
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from tar import TarHeader, TarKind, write_end, write_entry

from hostkeeper_coordinator_update.contract import REPO, SUMS, Signer, image_name
from hostkeeper_coordinator_update.fakes import (
    NAME,
    FakeAsset,
    FakeSource,
    FakeVerifier,
    World,
    assert_strings,
    commit_text,
    config_id,
    image_tar,
    manifest_id,
    nth_commit,
    publish,
    sha,
    update_text,
    utf8,
    v,
    world,
)
from hostkeeper_coordinator_update.files import join, make_dir, make_dirs, path_exists, remove_file, write_file, write_new
from hostkeeper_coordinator_update.ports import Exec, PortError, Ran
from hostkeeper_coordinator_update.update import PART, Flags, field, image_ids, run


struct UnscriptedExec(Copyable, Exec, Movable):
    """An `Exec` that records each call as `<program> <args joined by
    spaces>` and starts nothing: every call is a program that could not be
    started, `not scripted: <call>` (the Rust's `FakeExec::default()`). Its
    record is shared by its copies."""

    var calls: ArcPointer[List[String]]
    """The calls, one text each."""

    def __init__(out self):
        self.calls = ArcPointer[List[String]](List[String]())

    def spawn(mut self, program: String, args: List[String]) raises -> Ran:
        var line = program.copy()
        for i in range(len(args)):
            line += " " + args[i]
        self.calls[].append(line.copy())
        raise Error("not scripted: " + line)


# Proves: an inspect that fails ends the run with docker's error, naming the
# call. Catches: a docker error that is swallowed or reworded.
def test_docker_errors_before_any_change_are_the_errors_of_the_run() raises:
    var w = world(test_tmpdir(), "cu-inspect-fails")
    w.engine.failing("inspect " + NAME)
    assert_equal(w.refused(), "docker inspect hostkeeper-coordinator: HTTP 500: it failed")
    var other = world(test_tmpdir(), "cu-image-fails")
    other.engine.failing("image sha256:oldimage")
    assert_equal(other.refused(), "docker image sha256:oldimage: HTTP 500: it failed")


def _field_text(json: String, path: List[String], what: String) raises -> String:
    var value = parse_json_value(json)
    try:
        return field(value, path, what)
    except e:
        return String(e)


# Proves: a field that is not a string is the refusal `<what> has no <path>`,
# and one that is there is read. Catches: a field read that takes a number for
# a string or names the wrong path in the refusal.
def test_a_field_the_inspect_lacks_is_a_refusal() raises:
    var image: List[String] = ["Image"]
    assert_equal(_field_text('{"Image":3}', image, "the container"), "the container has no Image")
    var both: List[String] = ["A", "B"]
    assert_equal(_field_text('{"A":{"B":"x"}}', both, "it"), "x")


# Proves: the marker of the target version refuses the run, quoting its text;
# the marker of another version does not. Catches: a version that is tried
# again after it failed, or refused for another version's marker.
def test_a_version_that_failed_before_stays_refused_until_its_marker_is_removed() raises:
    var w = world(test_tmpdir(), "cu-marker")
    var marker = join(w.download, "failed-v0.1.219")
    write_file(marker, "it crashed\n", "marker")
    assert_equal(
        w.refused(),
        marker
        + " says v0.1.219 did not become ready on an earlier run: it crashed; remove it to try v0.1.219 again",
    )
    assert_equal(len(w.source.downloads), 0)
    remove_file(marker, "remove")
    write_file(join(w.download, "failed-v0.1.218"), "old news", "marker")
    _ = w.update()


def _attest_case(name: String, var verifier: FakeVerifier, want: String) raises:
    var w = world(test_tmpdir(), name)
    w.verifier = verifier^
    assert_equal(w.refused(), want)
    assert_false(w.loaded())
    assert_equal(len(w.engine.created_names), 0)


# Proves: a sum that is not the file's, a sums file that lacks the image, an
# attestation the bundle does not verify, one by another commit, one by another
# signer workflow, one that does not name the file, a download that fails and a
# release with no commit each refuse, with the problem named, and docker loads
# nothing. Catches: an image that is loaded on a weaker check than the
# release's own sum and attestation.
def test_a_release_that_does_not_check_out_is_refused_before_anything_is_loaded() raises:
    var tar = image_name(v("0.1.219"), Platform.LINUX_X86_64)
    var other_commit = nth_commit(8).as_str()
    _attest_case(
        "cu-attest-bundle",
        FakeVerifier.failing(PortError("verify", "the bundle is not valid")),
        tar + " (offline): verify: the bundle is not valid",
    )
    _attest_case(
        "cu-attest-commit",
        FakeVerifier.attesting(other_commit),
        tar + " (offline): attests the commit " + other_commit + ", not the pin " + commit_text(),
    )
    _attest_case(
        "cu-attest-signer",
        FakeVerifier.signed_by(commit_text(), "komira-ai/kbf/.github/workflows/artifacts.yml"),
        tar
        + " (offline): signed by komira-ai/kbf/.github/workflows/artifacts.yml, not "
        + Signer.hostkeeper().workflow,
    )
    _attest_case(
        "cu-attest-file",
        FakeVerifier.naming(commit_text(), String("0") * 64),
        tar + " (offline): does not name the file's SHA-256 " + sha(image_tar()),
    )
    _attest_case("cu-attest-none", FakeVerifier.silent(), tar + " (offline): no attestation")

    # A sum that is not the file's.
    var summed = world(test_tmpdir(), "cu-sum")
    var wrong_sum = String("0") * 64 + "  " + tar + "\n"
    var dir = join(summed.download, "v0.1.219")
    make_dir(dir, "dir")
    write_file(join(dir, SUMS), wrong_sum, "sums")
    assert_equal(
        summed.refused(),
        tar + ": its SHA-256 is " + sha(image_tar()) + ", SHA256SUMS says " + String("0") * 64,
    )
    assert_false(summed.loaded())

    # Sums that do not list the image.
    var unlisted = world(test_tmpdir(), "cu-nosum")
    var unlisted_dir = join(unlisted.download, "v0.1.219")
    make_dir(unlisted_dir, "dir")
    write_file(join(unlisted_dir, SUMS), String("1") * 64 + "  other\nnot a line\n", "sums")
    assert_equal(
        unlisted.refused(), "SHA256SUMS does not list hostkeeper-coordinator-0.1.219-linux-x86_64.image.tar"
    )

    # A transfer cut short, and a release whose commit is not one.
    var cut = world(test_tmpdir(), "cu-download")
    cut.source.downloads_left = Optional[Int](1)
    assert_equal(
        cut.refused(),
        "download hostkeeper-coordinator-0.1.219-linux-x86_64.image.tar.sigstore.json of v0.1.219: download hostkeeper-coordinator-0.1.219-linux-x86_64.image.tar.sigstore.json of komira-ai/hostkeeper v0.1.219: the connection was reset",
    )
    var partial = join(join(join(cut.download, "v0.1.219"), PART), tar + ".sigstore.json")
    assert_false(path_exists(partial))

    var w = world(test_tmpdir(), "cu-commit")
    var source = FakeSource()
    var assets = List[FakeAsset]()
    assets.append(FakeAsset(tar.copy(), image_tar()))
    assets.append(FakeAsset(tar + ".sigstore.json", utf8("{}")))
    assets.append(FakeAsset(String(SUMS), utf8(sha(image_tar()) + "  " + tar + "\n")))
    source.publish(String(REPO), "v0.1.219", "main", assets^)
    var flags = w.flags()
    assert_equal(
        update_text(source, w, flags), 'not a commit: "main" (expected 40 lowercase hex digits)'
    )


# Proves: a run after an interrupted one downloads only what is missing and
# still checks the files it finds; a stale partial download is discarded.
# Catches: a download that starts over, trusts a file it did not check, or
# leaves its scratch directory behind.
def test_files_already_downloaded_are_kept_and_checked_again() raises:
    var w = world(test_tmpdir(), "cu-resume")
    var name = image_name(v("0.1.219"), Platform.LINUX_X86_64)
    var dir = join(w.download, "v0.1.219")
    make_dirs(join(dir, PART), "partial")
    write_file(join(join(dir, PART), "stale"), "x", "stale")
    var tarball = image_tar()
    write_new(join(dir, name), Span(tarball), "the tarball")
    _ = w.update()
    var want: List[String] = [
        "komira-ai/hostkeeper v0.1.219 " + name + ".sigstore.json",
        "komira-ai/hostkeeper v0.1.219 SHA256SUMS",
    ]
    assert_strings(w.source.downloads, want)
    assert_false(path_exists(join(dir, PART)))

    var bad = world(test_tmpdir(), "cu-resume-bad")
    var bad_dir = join(bad.download, "v0.1.219")
    make_dirs(bad_dir, "dir")
    var cut_short = utf8("cut short")
    write_new(join(bad_dir, name), Span(cut_short), "a cut-short tarball")
    assert_equal(
        bad.refused(),
        name + ": its SHA-256 is " + sha(cut_short) + ", SHA256SUMS says " + sha(image_tar()),
    )


def _tar_of(paths: List[String], datas: List[String]) raises -> List[UInt8]:
    """A tar of the files `paths[i]` holding `datas[i]`."""
    var out = List[UInt8]()
    for i in range(len(paths)):
        var data = utf8(datas[i])
        write_entry(out, TarHeader(paths[i], TarKind.REGULAR, 0o644), Span(data))
    write_end(out)
    return out^


def _tar_case(name: String, var tar: List[UInt8], why: String, prefix_only: Bool) raises:
    var w = world(test_tmpdir(), name)
    var source = FakeSource()
    publish(source, "v0.1.219", False, tar^)
    var flags = w.flags()
    var text = update_text(source, w, flags)
    var want = join(join(w.download, "v0.1.219"), image_name(v("0.1.219"), Platform.LINUX_X86_64)) + ": " + why
    if prefix_only:
        assert_true(text.startswith(want), text)
    else:
        assert_equal(text, want)
    assert_false(w.loaded())


# Proves: each way the OCI layout can fail to name the manifest digest and the
# config digest is a refusal naming the tarball and the missing piece. Catches:
# an image that is loaded with digests that were never read from it. The
# parse message of a tarball's `index.json` is komira's json text, so that case
# holds the prefix the Rust text has.
def test_a_tarball_that_names_no_manifest_and_config_is_refused_before_loading() raises:
    var manifest = '{"config":{"digest":"sha256:cfg"}}'
    var manifest_hash = sha(utf8(manifest))
    var manifest_blob = "blobs/sha256/" + manifest_hash
    var index = '{"manifests":[{"digest":"sha256:' + manifest_hash + '"}]}'
    var junk = List[UInt8]()
    for _ in range(700):
        junk.append(120)
    _tar_case("cu-tar-junk", junk^, "it is not a readable tar archive", False)
    var no_index: List[String] = ["oci-layout"]
    var no_index_data: List[String] = ["{}"]
    _tar_case("cu-tar-no-index", _tar_of(no_index, no_index_data), "index.json is missing", False)
    var one_index: List[String] = ["index.json"]
    var nope: List[String] = ["nope"]
    _tar_case("cu-tar-not-json", _tar_of(one_index, nope), "index.json is not JSON: ", True)
    var empty_object: List[String] = ["{}"]
    _tar_case("cu-tar-no-digest", _tar_of(one_index, empty_object), "index.json names no digest", False)
    var index_data: List[String] = [index]
    _tar_case("cu-tar-no-manifest", _tar_of(one_index, index_data), manifest_blob + " is missing", False)
    var both: List[String] = ["index.json", manifest_blob]
    var both_data: List[String] = [index, "{}"]
    _tar_case("cu-tar-no-config", _tar_of(both, both_data), "the manifest names no digest", False)


# Proves: a load docker reports as failed, an image whose id is neither digest,
# and no image under the tag each refuse; either digest is accepted (the
# classic and containerd stores). Catches: an image swapped for the verified
# one between the check and the load.
def test_what_docker_loaded_must_be_the_verified_image() raises:
    var w = world(test_tmpdir(), "cu-load-fails")
    var tar = image_name(v("0.1.219"), Platform.LINUX_X86_64)
    w.engine.failing("load " + tar)
    assert_equal(w.refused(), "docker load " + tar + ": HTTP 500: it failed")
    assert_equal(len(w.engine.created_names), 0)

    var wrong = world(test_tmpdir(), "cu-wrong-id")
    wrong.engine.loads_as("hostkeeper-coordinator:0.1.219", "sha256:else")
    assert_equal(
        wrong.refused(),
        "the image docker loaded is not the verified one: hostkeeper-coordinator:0.1.219 is sha256:else, the tarball's manifest is "
        + manifest_id()
        + " and its config "
        + config_id(),
    )
    assert_equal(len(wrong.engine.created_names), 0)

    var untagged = world(test_tmpdir(), "cu-not-tagged")
    untagged.engine.loads_nothing()
    assert_true(
        untagged.refused().find("hostkeeper-coordinator:0.1.219 is not there, the tarball's manifest is").or_else(-1) >= 0
    )

    # The containerd store reports the manifest digest.
    var manifest = manifest_id()
    var containerd = world(test_tmpdir(), "cu-manifest-id-ok")
    containerd.engine.loads_as("hostkeeper-coordinator:0.1.219", manifest)
    var lines = containerd.update()
    assert_equal(lines[4], "coordinator-update: docker loaded " + manifest)
    var image = containerd.engine.created_bodies[0].get("Image").as_string()
    assert_equal(image, manifest)


def _run_text(mut w: World, flags: Flags, exec: UnscriptedExec) raises -> String:
    try:
        _ = run(flags, w.source, w.verifier, exec, w.pause)
    except e:
        return String(e)
    raise Error("the run was not refused")


# Proves: a missing download directory is refused before any program runs;
# with one, the first thing asked is the container, through curl. Catches: a
# run that starts programs against a directory that is not there, or that
# reaches docker by another program or another route.
def test_the_program_needs_an_existing_download_directory_and_runs_docker_through_curl() raises:
    var w = world(test_tmpdir(), "cu-run")
    var flags = w.flags()
    flags.download_dir = join(w.download, "missing")
    var exec = UnscriptedExec()
    assert_equal(_run_text(w, flags, exec), "--download-dir " + flags.download_dir + ": not a directory")
    assert_equal(len(exec.calls[]), 0)

    flags.download_dir = w.download.copy()
    assert_equal(
        _run_text(w, flags, exec),
        "docker GET /containers/hostkeeper-coordinator/json: curl could not be started: not scripted: curl -q --silent --show-error --unix-socket /run/docker.sock -X GET --write-out \n%{http_code} http://localhost/v1.43/containers/hostkeeper-coordinator/json",
    )


# Proves: a field missing at a path of two names is refused naming both,
# joined by a dot. Catches: a refusal that names only the last name of the
# path.
def test_a_missing_nested_field_is_refused_with_its_dotted_path() raises:
    var both: List[String] = ["A", "B"]
    assert_equal(_field_text('{"A":{"B":3}}', both, "it"), "it has no A.B")


# Proves: a download directory that cannot be made (a file is where the
# release's directory goes) ends the run with the file error naming the
# directory, and nothing is downloaded. Catches: a run that goes on, or fails
# with no word of which directory it could not make.
def test_a_release_directory_that_cannot_be_made_is_the_error_of_the_run() raises:
    var w = world(test_tmpdir(), "cu-dir-is-file")
    var dir = join(w.download, "v0.1.219")
    write_file(dir, "not a directory", "a file in the way")
    var text = w.refused()
    assert_true(text.startswith("make " + dir + ": "), text)
    assert_equal(len(w.source.downloads), 0)
    assert_false(w.loaded())


# Proves: a release that lacks one of the three files is refused naming the
# file and the release, and nothing is loaded. Catches: a release without its
# sums that is installed on the files it does have.
def test_a_release_without_one_of_its_files_is_refused_naming_it() raises:
    var w = world(test_tmpdir(), "cu-no-asset")
    var tar = image_name(v("0.1.219"), Platform.LINUX_X86_64)
    var source = FakeSource()
    var assets = List[FakeAsset]()
    assets.append(FakeAsset(tar.copy(), image_tar()))
    assets.append(FakeAsset(tar + ".sigstore.json", utf8("{}")))
    source.publish(String(REPO), "v0.1.219", commit_text(), assets^)
    var flags = w.flags()
    assert_equal(
        update_text(source, w, flags),
        "download SHA256SUMS of v0.1.219: download SHA256SUMS of komira-ai/hostkeeper v0.1.219: no such asset",
    )
    assert_false(w.loaded())


# Proves: an attestation that fails two checks (another signer workflow and
# another commit) is refused with both problems, one per line, in that order.
# Catches: a refusal that reports only the first problem.
def test_an_attestation_that_fails_two_checks_is_refused_with_both_problems() raises:
    var tar = image_name(v("0.1.219"), Platform.LINUX_X86_64)
    var other_commit = nth_commit(8).as_str()
    _attest_case(
        "cu-attest-two",
        FakeVerifier.signed_by(other_commit, "komira-ai/kbf/.github/workflows/artifacts.yml"),
        tar
        + " (offline): signed by komira-ai/kbf/.github/workflows/artifacts.yml, not "
        + Signer.hostkeeper().workflow
        + "\n"
        + tar
        + " (offline): attests the commit "
        + other_commit
        + ", not the pin "
        + commit_text(),
    )


# Proves: the names a tarball gives its members with a leading `./` (and the
# digests with their `sha256:` prefix) are read to the manifest and config
# digests it names; a tarball that is not there is a file error naming it.
# Catches: a tarball made by a tool that writes `./index.json` that is refused
# as having no index.
def test_a_tarball_whose_members_start_with_dot_slash_names_its_digests() raises:
    var w = world(test_tmpdir(), "cu-dot-slash")
    var manifest = '{"config":{"digest":"sha256:cfg"}}'
    var manifest_hash = sha(utf8(manifest))
    var index = '{"manifests":[{"digest":"sha256:' + manifest_hash + '"}]}'
    var paths: List[String] = ["./index.json", "./blobs/sha256/" + manifest_hash]
    var datas: List[String] = [index, manifest]
    var bytes = _tar_of(paths, datas)
    var tar = join(w.download, "dot.tar")
    write_new(tar, Span(bytes), "a tarball")
    var ids = image_ids(tar)
    assert_equal(ids.manifest, "sha256:" + manifest_hash)
    assert_equal(ids.config, "sha256:cfg")

    var missing = join(w.download, "absent.tar")
    var got = String()
    try:
        _ = image_ids(missing)
    except e:
        got = String(e)
    assert_true(got.startswith("read " + missing + ": "), got)


# Proves: the fake release source writes a download as a new file, so a file
# already there is an error naming the download and the file; and the fake
# verifier of a file that cannot be read is an error naming the hash it could
# not make. Catches: a fake that overwrites a file, or answers for a file it
# could not read.
def test_the_fakes_refuse_to_overwrite_a_download_and_to_attest_a_missing_file() raises:
    var w = world(test_tmpdir(), "cu-fake-edges")
    var tar = image_name(v("0.1.219"), Platform.LINUX_X86_64)
    var source = FakeSource()
    publish(source, "v0.1.219", False, image_tar())
    write_file(join(w.download, tar), "already here", "a file in the way")
    var got = String()
    try:
        source.download(String(REPO), "v0.1.219", tar, w.download)
    except e:
        got = String(e)
    var want = "download " + tar + " of komira-ai/hostkeeper v0.1.219: write " + join(w.download, tar) + ": "
    assert_true(got.startswith(want), got)
    assert_equal(len(source.downloads), 0)

    var verifier = FakeVerifier.good(nth_commit(7))
    var missing = join(w.download, "absent.tar")
    var failed = String()
    try:
        _ = verifier.verify(
            Signer.hostkeeper(), missing, Optional[String](join(w.download, "absent.bundle")), nth_commit(7)
        )
    except e:
        failed = String(e)
    assert_true(failed.startswith("hash the attested file: read " + missing + ": "), failed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
