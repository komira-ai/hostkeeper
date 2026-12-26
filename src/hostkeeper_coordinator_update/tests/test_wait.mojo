# =============================================================================
# test_wait.mojo -- a run that meets GitHub's limit of requests without a
# token: it ends with its report and nothing changed, and the next run takes
# up where it stopped.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/wait_tests.rs.
# =============================================================================

from hostkeeper_config import Platform
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_update.contract import REPO, SUMS, Version, bundle_of, image_name
from hostkeeper_coordinator_update.fakes import (
    NAME,
    OLD_ID,
    FakeAsset,
    FakeContainer,
    FakeEngine,
    FakePause,
    FakeProbe,
    FakeSource,
    FakeVerifier,
    answers,
    assert_strings,
    config_id,
    fake_image,
    nth_commit,
    old_container,
    old_image,
    scratch,
    sha,
    utf8,
    v,
)
from hostkeeper_coordinator_update.files import join, make_dirs, meta, path_exists
from hostkeeper_coordinator_update.ports import FetchError, PortError, Probed
from hostkeeper_coordinator_update.public import API, CA_BUNDLE, SITE
from hostkeeper_coordinator_update.update import GH, PART, TRUSTED_ROOT, Flags, UpdateError, update


struct Machine(Movable):
    """A machine whose coordinator runs v0.1.218, the release v0.1.219
    published, and the download directory; the flags of a run on it."""

    var source: FakeSource
    """The published releases."""
    var engine: FakeEngine
    """Docker."""
    var flags: Flags
    """The flags of a run."""

    def __init__(out self, var source: FakeSource, var engine: FakeEngine, var flags: Flags):
        self.source = source^
        self.engine = engine^
        self.flags = flags^


def machine(name: String) raises -> Machine:
    var root = scratch(test_tmpdir(), name)
    var download = join(root, "downloads")
    make_dirs(download, "make " + download)
    var source = FakeSource()
    var tar = fake_image("amd64", "m")
    var image = image_name(v("0.1.219"), Platform.LINUX_X86_64)
    var sums = sha(tar) + "  " + image + "\n"
    var assets = List[FakeAsset]()
    assets.append(FakeAsset(image.copy(), tar^))
    assets.append(FakeAsset(bundle_of(image), utf8("{}")))
    assets.append(FakeAsset(String(SUMS), utf8(sums)))
    source.publish(String(REPO), "v0.1.219", nth_commit(7).as_str(), assets^)
    var engine = FakeEngine()
    engine.add_container(FakeContainer(String(OLD_ID), String(NAME), old_container(), True, False, 0, String()))
    engine.add_image("sha256:oldimage", old_image())
    var flags = Flags(
        String(NAME),
        download,
        "/run/docker.sock",
        "https://coordinator.example.com:8444",
        "/etc/ca.pem",
        Platform.LINUX_X86_64,
        Optional[Version](),
        1,
        5,
        30,
        "curl",
        String(GH),
        String(TRUSTED_ROOT),
        String(CA_BUNDLE),
        String(API),
        String(SITE),
    )
    return Machine(source^, engine^, flags^)


# Proves: when GitHub refuses the list for its limit, the run reports why and
# that the next run tries again, and returns success; docker, the coordinator
# and the verifier are asked nothing, and nothing is downloaded. Catches: a run
# that fails, or goes on, when the limit is used up on the list.
def test_a_used_up_limit_on_the_list_ends_the_run_before_anything_is_asked() raises:
    var m = machine("cu-wait-list")
    m.source.list_limited = True
    var verifier = FakeVerifier.good(nth_commit(7))
    var probe = FakeProbe(Probed.running(v("0.1.218")), List[Probed]())
    var pause = FakePause()
    var lines = update(m.source, verifier, m.engine, probe, pause, m.flags)
    var want: List[String] = [
        "coordinator-update: the list: HTTP 403: nothing changed; the next run tries again"
    ]
    assert_strings(lines, want)
    assert_equal(len(m.engine.calls()), 0)
    assert_equal(len(probe.calls), 0)
    assert_equal(len(verifier.calls), 0)
    assert_equal(len(m.source.downloads), 0)


# Proves: a download refused for the limit ends the run with success and its
# report so far, nothing loaded or created, the files already downloaded kept
# and no partial file left; the next run, under the limit again, downloads
# only what is missing and updates. Catches: a limit on a download that fails
# the run, leaves a partial file, or makes the next run start over.
def test_a_used_up_limit_on_a_download_ends_the_run_and_the_next_run_downloads_only_the_rest() raises:
    var m = machine("cu-wait-download")
    m.source.downloads_left = Optional[Int](1)
    m.source.limited = True
    # The fake image's config digest: what a classic image store names the
    # loaded image.
    m.engine.loads_as("hostkeeper-coordinator:0.1.219", config_id())
    var verifier = FakeVerifier.good(nth_commit(7))
    var probe = FakeProbe(Probed.running(v("0.1.218")), answers(Probed.running(v("0.1.219"))))
    var pause = FakePause()
    var image = image_name(v("0.1.219"), Platform.LINUX_X86_64)
    var lines = update(m.source, verifier, m.engine, probe, pause, m.flags)
    var want: List[String] = [
        "coordinator-update: target v0.1.219",
        "coordinator-update: hostkeeper-coordinator runs v0.1.218",
        "coordinator-update: download "
        + image
        + ".sigstore.json of komira-ai/hostkeeper v0.1.219: HTTP 429: nothing changed; the next run tries again",
    ]
    assert_strings(lines, want)
    var calls = m.engine.calls()
    for i in range(len(calls)):
        assert_false(calls[i].startswith("load "))
    assert_equal(len(m.engine.created_names), 0)
    assert_equal(len(verifier.calls), 0)
    var dir = join(m.flags.download_dir, "v0.1.219")
    assert_true(meta(join(dir, image)).is_file())
    assert_false(path_exists(join(join(dir, PART), bundle_of(image))))

    m.source.downloads_left = Optional[Int]()
    var next = update(m.source, verifier, m.engine, probe, pause, m.flags)
    assert_equal(
        next[len(next) - 1],
        "coordinator-update: hostkeeper-coordinator now runs v0.1.219 (was v0.1.218); its command line, mounts and volumes are the old container's",
    )
    var want_downloads: List[String] = [
        "komira-ai/hostkeeper v0.1.219 " + image,
        "komira-ai/hostkeeper v0.1.219 " + image + ".sigstore.json",
        "komira-ai/hostkeeper v0.1.219 SHA256SUMS",
    ]
    assert_strings(m.source.downloads, want_downloads)


# Proves: a list GitHub refuses for any other reason than its limit is the
# port's error of the run (exit 1), naming the request, and the limit alone is
# a wait. Catches: a failed list that is reported as a wait (and exits 0), or a
# limit that is reported as a failure.
def test_a_list_that_github_cannot_give_is_a_failure_of_the_run() raises:
    var request = "GET https://api.github.com/repos/komira-ai/hostkeeper/releases?per_page=100"
    var failed = UpdateError.from_fetch(FetchError.failed(PortError(request, "HTTP 404")))
    assert_true(failed == UpdateError.engine(PortError(request, "HTTP 404")))
    assert_equal(failed.kind, UpdateError.ENGINE)
    assert_equal(String(failed), request + ": HTTP 404")
    assert_true(UpdateError.from_fetch(FetchError.rate_limited("used up")) == UpdateError.wait("used up"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
