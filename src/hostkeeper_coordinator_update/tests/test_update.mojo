# =============================================================================
# test_update.mojo -- the first steps of the update: the target, the running
# version, the swap and its report, against docker, the coordinator and the
# release held in memory (fakes.mojo).
# =============================================================================
#
# The port of the first half of the tests of crates/xtask/src/coordinator_update/
# tests.rs. The others are in test_update_release.mojo.
# =============================================================================

from hostkeeper_config import Platform
from json import JsonValue, parse_json_value
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_update.contract import REPO, Signer, Version, image_name
from hostkeeper_coordinator_update.fakes import (
    NAME,
    NEW_ID,
    NEXT,
    OLD_ID,
    FakeAsset,
    FakeProbe,
    FakeSource,
    answers,
    assert_strings,
    commit_text,
    config_id,
    dir_names,
    manifest_id,
    member_set,
    nth_commit,
    old_container,
    old_image,
    update_text,
    v,
    world,
)
from hostkeeper_coordinator_update.files import IoError, join, make_dir, write_file
from hostkeeper_coordinator_update.ports import PortError, Probed, StoredAsset
from hostkeeper_coordinator_update.rebase import create_body
from hostkeeper_coordinator_update.replace import StepError, json_field, json_path
from hostkeeper_coordinator_update.update import UpdateError


def json_equal(a: JsonValue, b: JsonValue) -> Bool:
    """Whether two JSON values are equal as serde_json's are: the same kind,
    numbers and strings by text, arrays element by element, objects as maps
    whatever the order of their members."""
    if a.kind_tag() != b.kind_tag():
        return False
    if a.is_bool():
        return a.bool_val == b.bool_val
    if a.is_number() or a.is_string():
        return a.text == b.text
    try:
        if a.is_array():
            if a.array_len() != b.array_len():
                return False
            for i in range(a.array_len()):
                if not json_equal(a.element_at(i), b.element_at(i)):
                    return False
        elif a.is_object():
            if a.num_members() != b.num_members():
                return False
            for i in range(a.num_members()):
                var key = a.key_at(i)
                if not b.has(key) or not json_equal(a.value_at(i), b.get(key)):
                    return False
    except:
        return False
    return True


# Proves: the newest published release (not the draft, not a tag that is no
# version) is the target; the old container is stopped only after the new one
# is created, the new one is checked until ready with a pause between checks,
# the old one is deleted without its volumes and the new one takes its name;
# the downloads beyond the newest two versions are removed; the attestation is
# asked about the release's files offline from the bundle only. Catches: an
# update that skips a step, reorders the swap, prunes the wrong directories or
# asks GitHub for an attestation (which would need a token).
def test_a_ready_update_replaces_the_container_and_reports_each_step() raises:
    var w = world(test_tmpdir(), "cu-ready")
    var olds: List[String] = ["v0.1.215", "v0.1.217", "v0.1.218"]
    for i in range(len(olds)):
        make_dir(join(w.download, olds[i]), "an old download")
    write_file(join(w.download, "failed-v0.1.216"), "x", "an old marker")
    var tar = image_name(v("0.1.219"), Platform.LINUX_X86_64)
    var lines = w.update()
    var dir = join(w.download, "v0.1.219")
    var want_lines: List[String] = [
        "coordinator-update: target v0.1.219",
        "coordinator-update: hostkeeper-coordinator runs v0.1.218",
        "coordinator-update: "
        + join(dir, tar)
        + " is the release's image: it matches SHA256SUMS and its attestation verified offline from its bundle",
        "coordinator-update: the tarball's manifest is " + manifest_id() + ", its config " + config_id(),
        "coordinator-update: docker loaded " + config_id(),
        "coordinator-update: hostkeeper-coordinator now runs v0.1.219 (was v0.1.218); its command line, mounts and volumes are the old container's",
        "coordinator-update: removed the downloads of v0.1.215",
        "coordinator-update: removed the downloads of v0.1.217",
    ]
    assert_strings(lines, want_lines)
    var want_calls: List[String] = [
        "inspect " + NAME,
        "inspect " + NEXT,
        "image sha256:oldimage",
        "load " + tar,
        "image hostkeeper-coordinator:0.1.219",
        "create " + NEXT,
        "stop " + OLD_ID + " 30",
        "start " + NEW_ID,
        "inspect " + NEW_ID,
        "inspect " + NEW_ID,
        "remove " + OLD_ID,
        "rename " + NEW_ID + " " + NAME,
    ]
    assert_strings(w.engine.calls(), want_calls)
    var want_waits: List[String] = ["5"]
    assert_strings(w.pause.waits_text(), want_waits)
    var want_probe: List[String] = ["none", "0.1.219", "0.1.219"]
    assert_strings(w.probe.calls_text(), want_probe)
    var want_names: List[String] = ["failed-v0.1.216", "v0.1.218", "v0.1.219"]
    assert_strings(dir_names(w.download), want_names)
    assert_true(w.engine.exists(NAME) and not w.engine.exists(NEXT) and not w.engine.exists(OLD_ID))
    # The release's files are the ones the attestation was asked about,
    # offline from the bundle only: nothing asks GitHub for the attestation,
    # which would need a token.
    var want_verified: List[String] = ["offline " + tar + " " + tar + ".sigstore.json"]
    assert_strings(w.verifier.calls, want_verified)
    var want_signers: List[String] = [Signer.hostkeeper().workflow.copy()]
    assert_strings(w.verifier.signers, want_signers)
    assert_equal(len(dir_names(dir)), 3)


# Proves: the create body is the rebase of the old container on the loaded
# image (the command line and mounts are the old container's, the image the
# new id), under the name `<name>-next`. Catches: a body built from the wrong
# container or image, or a container created under another name.
def test_the_new_container_is_created_with_the_rebased_body_before_the_old_one_is_stopped() raises:
    var w = world(test_tmpdir(), "cu-body")
    _ = w.update()
    assert_equal(len(w.engine.created_names), 1)
    assert_equal(w.engine.created_names[0], NEXT)
    var want = create_body(old_container(), old_image(), config_id())
    var created = w.engine.created_bodies[0].copy()
    assert_true(json_equal(created, want))
    var old = old_container()
    var cmd: List[String] = ["Config", "Cmd"]
    assert_true(json_equal(json_field(created, "Cmd"), json_path(old, cmd)))
    assert_true(json_equal(json_field(created, "HostConfig"), json_field(old, "HostConfig")))
    assert_equal(json_field(created, "Image").text, config_id())


def _up_to_date(running: String, target: Optional[Version], name: String) raises:
    var w = world(test_tmpdir(), name)
    w.probe = FakeProbe(Probed.running(v(running)), List[Probed]())
    var flags = w.flags()
    flags.target_version = target.copy()
    var lines = w.update_with(flags)
    var want_lines: List[String] = [
        "coordinator-update: target v0.1.219",
        "coordinator-update: hostkeeper-coordinator runs v" + running,
        "coordinator-update: up to date: hostkeeper-coordinator runs v"
        + running
        + ", which is at least v0.1.219; nothing changed",
    ]
    assert_strings(lines, want_lines)
    var want_calls: List[String] = ["inspect " + NAME, "inspect " + NEXT, "image sha256:oldimage"]
    assert_strings(w.engine.calls(), want_calls)
    assert_equal(len(w.source.downloads), 0)
    assert_equal(len(dir_names(w.download)), 0)


# Proves: a running version equal to the target, or newer than a
# `--target-version` older than it, reports up to date and downloads, loads and
# changes nothing. Catches: an update that rolls a coordinator back or
# reinstalls the version it already runs.
def test_a_coordinator_at_least_the_target_is_left_alone() raises:
    _up_to_date("0.1.219", Optional[Version](), "cu-uptodate-equal")
    _up_to_date("0.1.220", Optional[Version](v("0.1.219")), "cu-uptodate-newer")


def _known_by_tag(plain: Probed, tags: String, was: String, name: String) raises:
    var w = world(test_tmpdir(), name)
    w.probe = FakeProbe(plain.copy(), answers(Probed.running(v("0.1.219"))))
    w.engine.add_image(
        "sha256:oldimage", member_set(old_image(), "RepoTags", parse_json_value(tags))
    )
    var lines = w.update()
    assert_equal(lines[1], "coordinator-update: hostkeeper-coordinator runs " + was)
    assert_equal(
        lines[5],
        "coordinator-update: hostkeeper-coordinator now runs v0.1.219 (was "
        + was
        + "); its command line, mounts and volumes are the old container's",
    )


# Proves: a 404 from /v1/version reads the version from the image's tag; with
# no such tag the version is unknown and the update goes on. Catches: an
# update that refuses an older coordinator, or reads the wrong tag.
def test_an_older_coordinator_without_the_route_is_known_by_its_images_tag() raises:
    _known_by_tag(
        Probed.not_found(),
        '["x:1","hostkeeper-coordinator:0.1.9","hostkeeper-coordinator:0.1.218"]',
        "v0.1.218",
        "cu-tags-newest",
    )
    _known_by_tag(
        Probed.not_found(), '["x:1","hostkeeper-coordinator:latest"]', "an unknown version", "cu-tags-none"
    )
    _known_by_tag(Probed.older(), "[]", "an unknown version", "cu-tags-older")


# Proves: when /v1/version gives no answer it can read (a wrong CA, an
# outage), the run stops before anything is downloaded or stopped: the same
# probe judges the new container, so going on would stop a coordinator that
# may be up to date and roll it back. Catches: a run that goes on with an
# unknown version.
def test_a_version_route_that_cannot_be_read_refuses_the_run_and_changes_nothing() raises:
    var w = world(test_tmpdir(), "cu-unreadable")
    w.probe = FakeProbe(
        Probed.failed("GET https://coordinator.example.com:8444/v1/version: HTTP 502"),
        answers(Probed.running(v("0.1.219"))),
    )
    assert_equal(
        w.refused(),
        "the coordinator's version cannot be read (GET https://coordinator.example.com:8444/v1/version: HTTP 502): check --coordinator-url and --ca-file; nothing changed",
    )
    var want_calls: List[String] = ["inspect " + NAME, "inspect " + NEXT, "image sha256:oldimage"]
    assert_strings(w.engine.calls(), want_calls)
    assert_true(not w.loaded() and w.engine.is_running(NAME) and not w.marker())
    assert_equal(len(dir_names(w.download)), 0)


# Proves: the version just installed is never pruned, even when two newer
# download directories are there (an operator's `--target-version` of an older
# release); a directory whose name is no version and a file named as one are
# not downloads, and stay. Catches: a prune that deletes the release it has
# just installed, or one that removes what is not a download.
def test_an_older_wanted_version_keeps_its_downloads_when_newer_ones_are_there() raises:
    var w = world(test_tmpdir(), "cu-prune-installed")
    var newer: List[String] = ["v0.1.230", "v0.1.231"]
    for i in range(len(newer)):
        make_dir(join(w.download, newer[i]), "a newer download")
    make_dir(join(w.download, "notes"), "a directory of no version")
    write_file(join(w.download, "v0.1.100"), "", "a file named as a version")
    var flags = w.flags()
    flags.target_version = Optional[Version](v("0.1.218"))
    w.probe = FakeProbe(Probed.running(v("0.1.100")), answers(Probed.running(v("0.1.218"))))
    w.engine.loads_as("hostkeeper-coordinator:0.1.218", config_id())
    var lines = w.update_with(flags)
    for i in range(len(lines)):
        assert_true(lines[i].find("removed the downloads").or_else(-1) < 0, lines[i])
    var want_names: List[String] = ["notes", "v0.1.100", "v0.1.218", "v0.1.230", "v0.1.231"]
    assert_strings(dir_names(w.download), want_names)


# Proves: `--target-version` picks that release, a draft or an unpublished one
# is no release, and a repository with no release (or one that cannot be
# listed) refuses. Catches: an update that installs a draft or an
# unpublished version, or swallows a failed list.
def test_the_target_is_the_wanted_version_or_the_newest_published_release() raises:
    var w = world(test_tmpdir(), "cu-choose")
    var flags = w.flags()
    flags.target_version = Optional[Version](v("0.1.220"))
    assert_equal(w.refused_with(flags), "komira-ai/hostkeeper has no published release v0.1.220")
    flags.target_version = Optional[Version](v("0.1.218"))
    w.probe = FakeProbe(Probed.running(v("0.1.100")), answers(Probed.running(v("0.1.218"))))
    w.engine.loads_as("hostkeeper-coordinator:0.1.218", config_id())
    var lines = w.update_with(flags)
    assert_equal(lines[0], "coordinator-update: target v0.1.218")

    var empty = FakeSource()
    empty.add(String(REPO), "v0.1.5", commit_text(), True, List[FakeAsset]())
    var none = world(test_tmpdir(), "cu-choose-none")
    var none_flags = none.flags()
    assert_equal(update_text(empty, none, none_flags), "komira-ai/hostkeeper has no published release")
    var unlistable = FakeSource()
    assert_equal(
        update_text(unlistable, none, none_flags), "list the releases of komira-ai/hostkeeper: HTTP 404"
    )


# Proves: each refusal of step 2 names what is wrong and changes nothing (no
# container, a stopped one, a leftover `<name>-next`, an image docker no
# longer holds). Catches: an update that starts a stopped coordinator, rolls
# over a cut-short run, or downloads before it knows the old image.
def test_the_container_must_exist_run_and_have_no_leftover_next() raises:
    var w = world(test_tmpdir(), "cu-container")
    w.engine.containers.clear()
    assert_equal(
        w.refused(), "no container hostkeeper-coordinator on this machine: deploy the coordinator first"
    )

    var stopped = world(test_tmpdir(), "cu-stopped")
    stopped.engine.containers[0].running = False
    assert_equal(
        stopped.refused(),
        "container hostkeeper-coordinator is not running: this program rolls a running coordinator forward and never starts a stopped one",
    )
    var want_calls: List[String] = ["inspect " + NAME]
    assert_strings(stopped.engine.calls(), want_calls)

    var leftover = world(test_tmpdir(), "cu-next")
    var next = leftover.engine.containers[0].copy()
    next.name = String(NEXT)
    next.id = String("other")
    leftover.engine.add_container(next^)
    assert_equal(
        leftover.refused(),
        "container hostkeeper-coordinator-next exists: an earlier run was cut short; read its logs (docker logs hostkeeper-coordinator-next) and remove it (docker rm hostkeeper-coordinator-next)",
    )
    assert_false(leftover.loaded())

    var no_image = world(test_tmpdir(), "cu-noimage")
    no_image.engine.clear_images()
    assert_equal(
        no_image.refused(),
        "the image of hostkeeper-coordinator is not in docker, so what it supplies cannot be told from what the container sets",
    )
    assert_equal(len(no_image.source.downloads), 0)


# Proves: a coordinator whose route is missing, run from a container whose image
# docker no longer holds, is refused for the missing image and nothing is
# downloaded. Catches: a missing image taken for a coordinator of unknown
# version, or a download before the image is known.
def test_a_missing_image_with_no_version_route_is_refused_before_any_download() raises:
    var w = world(test_tmpdir(), "cu-noimage-noroute")
    w.engine.clear_images()
    w.probe = FakeProbe(Probed.not_found(), List[Probed]())
    assert_equal(
        w.refused(),
        "the image of hostkeeper-coordinator is not in docker, so what it supplies cannot be told from what the container sets",
    )
    assert_equal(len(w.source.downloads), 0)


# Proves: a container whose inspect has no `Config` object is refused with the
# rebase's own text, after the image is loaded and before any container is
# created. Catches: a create body made from an inspect that lacks the config.
def test_an_inspect_without_a_config_is_refused_before_the_new_container_is_created() raises:
    var w = world(test_tmpdir(), "cu-no-config")
    w.engine.containers[0].inspect = member_set(old_container(), "Config", JsonValue.from_string(String("none")))
    assert_equal(w.refused(), "the container's inspect has no Config")
    assert_equal(len(w.engine.created_names), 0)
    assert_true(w.engine.is_running(NAME))


# Proves: the error of a swap or a prune keeps its kind (a begun change that
# did not finish, docker's error, a file error) and its whole text in the
# update's error. Catches: a file error of the prune reported as another kind.
def test_the_errors_of_the_swap_and_the_prune_keep_their_kind_and_text() raises:
    var failed = UpdateError.from_step(StepError(StepError.FAILED, "it stopped half way"))
    assert_equal(failed.kind, UpdateError.FAILED)
    assert_equal(failed.text, "it stopped half way")
    var engine = UpdateError.from_step(StepError.engine(PortError("docker stop x", "HTTP 500")))
    assert_equal(engine.kind, UpdateError.ENGINE)
    assert_equal(engine.text, "docker stop x: HTTP 500")
    var release = UpdateError.from_step(StepError.release(IoError("remove /d/v0.1.1", "denied")))
    assert_equal(release.kind, UpdateError.RELEASE)
    assert_equal(release.text, "remove /d/v0.1.1: denied")


# Proves: a probe answer writes as `Running(<version>)`, `Older`, `NotFound` or
# `Failed(<why>)`, and an asset equals another only by name and digest.
# Catches: a probe answer reported under the wrong name, or two assets of
# different digests taken as one.
def test_probe_answers_write_their_kind_and_stored_assets_compare_by_name_and_digest() raises:
    assert_equal(String(Probed.running(v("0.1.219"))), "Running(0.1.219)")
    assert_equal(String(Probed.older()), "Older")
    assert_equal(String(Probed.not_found()), "NotFound")
    assert_equal(String(Probed.failed("HTTP 502")), "Failed(HTTP 502)")

    var plain = StoredAsset(String("SHA256SUMS"), Optional[String]())
    assert_true(plain == StoredAsset(String("SHA256SUMS"), Optional[String]()))
    assert_false(plain != StoredAsset(String("SHA256SUMS"), Optional[String]()))
    assert_true(plain != StoredAsset(String("other"), Optional[String]()))
    assert_true(plain != StoredAsset(String("SHA256SUMS"), Optional[String](String("a"))))
    var summed = StoredAsset(String("SHA256SUMS"), Optional[String](String("a")))
    assert_true(summed == StoredAsset(String("SHA256SUMS"), Optional[String](String("a"))))
    assert_true(summed != StoredAsset(String("SHA256SUMS"), Optional[String](String("b"))))


# Proves: the fake history's commits are the number in 40 hex digits (letters
# included), a version text of the tests that is not three numbers is refused
# naming it, and a run that loads an image is told so by the world.
# Catches: a fake commit that drops the digits above nine, or a helper that
# lets a malformed version through.
def test_the_fake_history_and_the_helpers_of_the_world_say_what_they_hold() raises:
    assert_equal(nth_commit(255).as_str(), String("0") * 37 + "0ff")
    assert_equal(nth_commit(10).as_str(), String("0") * 39 + "a")
    var got = String()
    try:
        _ = v("0.1")
    except e:
        got = String(e)
    assert_true(got.startswith("not a version: "), got)
    var w = world(test_tmpdir(), "cu-loaded")
    assert_false(w.loaded())
    _ = w.update()
    assert_true(w.loaded())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
