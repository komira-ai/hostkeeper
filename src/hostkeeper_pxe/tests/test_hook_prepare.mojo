# =============================================================================
# test_hook_prepare.mojo -- the `prepare` step: what it checks before it fetches, what it hands the fetch, and how it ends for a
# sealed, a refused and a wrong-version boot set.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/hook/tests/prepare.rs, with the same names, cases and expected values:
# prepare_fetches_and_seals_the_target_version, a_sealed_directory_of_the_version_is_done,
# the_platforms_of_the_settings_decide_what_is_fetched, a_directory_that_is_not_sealed_is_removed_and_fetched,
# a_refused_fetch_is_boot_set_refused, a_boot_set_of_another_version_is_wrong_version,
# the_fetch_carries_the_settings_and_the_config_bounds, each_settings_problem_is_bad_settings and
# a_settings_file_of_another_owner_is_refused. The kit is hook_kit.mojo.
#
# The texts of the parser's refusals are komira `cli_flags`', which writes clap's (without clap's `tip:` line).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Outcome, Step
from hostkeeper_steps._sys import join, mkdir_p, read_text, unlink

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.hook import run
from hostkeeper_pxe.hook_flags import GH, TRUSTED_ROOT
from hostkeeper_pxe.hook_host import Host
from hostkeeper_pxe.hook_kit import (
    FakeSystemctl,
    Fetches,
    Recording,
    Refusing,
    Sealing,
    Setup,
    Unreached,
    VERSION,
    exists,
    expect_list,
    none,
    some,
    step,
    strings,
)

comptime ARM = BootPlatform.LINUX_ARM64
comptime X86 = BootPlatform.LINUX_X86_64


def _names(platforms: List[BootPlatform]) -> String:
    var out = List[String]()
    for platform in platforms:
        out.append(platform.as_str())
    return String(", ").join(out)


def test_prepare_fetches_and_seals_the_target_version() raises:
    """Proves prepare fetches both platforms from the release of the params into `<boot>/<version>`, logs the sealed line,
    prints nothing on standard output, and changes no `current` link. Catches a fetch started with another release or
    directory than the params name, and a prepare that points the served directory at a set before cutover."""
    var setup = Setup.new("prepare")
    var fetches = Fetches()
    var params = setup.params(some(VERSION), none(), "")
    var ended = step(setup, Step.PREPARE, params, FakeSystemctl(), Sealing(fetches, VERSION))
    assert_equal(
        ended.err,
        "pxe prepare: sealed "
        + join(setup.boot, VERSION)
        + ": hostkeeper 1.2.3, Ubuntu 26.04.1, linux-arm64 and linux-x86_64\n",
    )
    assert_equal(ended.code, 0)
    assert_equal(ended.stdout, "")
    assert_equal(fetches.count(), 1)
    assert_equal(fetches.at(0).dir, join(setup.boot, VERSION))
    assert_equal(_names(fetches.at(0).platforms), "linux-arm64, linux-x86_64")
    assert_equal(fetches.at(0).release, "https://releases.example/v1.2.3")
    expect_list(setup.listing(), strings(VERSION))


def test_a_sealed_directory_of_the_version_is_done() raises:
    """Proves a rerun finds the directory sealed with the version and a boot set of each platform asked for and does not fetch
    again. Catches a rerun after a timeout that downloads several GiB a second time."""
    var setup = Setup.new("prepare-again")
    var fetches = Fetches()
    var params = setup.params(some(VERSION), none(), "")
    var systemctl = FakeSystemctl()
    step(setup, Step.PREPARE, params, systemctl, Sealing(fetches, VERSION)).succeeded()
    var again = step(setup, Step.PREPARE, params, systemctl, Unreached())
    assert_equal(again.err, "pxe prepare: " + join(setup.boot, VERSION) + " is already sealed\n")
    assert_equal(again.code, 0)
    assert_equal(again.stdout, "")
    assert_equal(fetches.count(), 1)
    assert_equal(len(systemctl.called()), 0)


def test_the_platforms_of_the_settings_decide_what_is_fetched() raises:
    """Proves `[prepare] platform` names the platforms fetched, and a sealed directory that lacks one the settings now ask for
    is removed and fetched again. Catches a farm of one architecture made to download both, and an old directory kept that
    lacks the boot set a machine needs."""
    var setup = Setup.new("prepare-platforms")
    var fetches = Fetches()
    var params = setup.params(some(VERSION), none(), "")
    var systemctl = FakeSystemctl()
    setup.settings_with('platform = ["linux-arm64"]\n')
    step(setup, Step.PREPARE, params, systemctl, Sealing(fetches, VERSION)).succeeded()
    step(setup, Step.PREPARE, params, systemctl, Unreached()).succeeded()
    setup.settings_with('platform = ["linux-x86_64", "linux-arm64"]\n')
    step(setup, Step.PREPARE, params, systemctl, Sealing(fetches, VERSION)).succeeded()
    setup.settings_with("")
    step(setup, Step.PREPARE, params, systemctl, Unreached()).succeeded()
    assert_equal(fetches.count(), 2)
    assert_equal(_names(fetches.at(0).platforms), "linux-arm64")
    assert_equal(_names(fetches.at(1).platforms), "linux-arm64, linux-x86_64")


def test_a_directory_that_is_not_sealed_is_removed_and_fetched() raises:
    """Proves a directory that is there but not sealed is removed before the fetch, which then makes it. Catches a rerun after
    a crash that is refused for a half-made directory."""
    var setup = Setup.new("prepare-stale")
    setup.versions(strings(VERSION))
    var fetches = Fetches()
    var params = setup.params(some(VERSION), none(), "")
    step(setup, Step.PREPARE, params, FakeSystemctl(), Sealing(fetches, VERSION)).succeeded()
    assert_equal(fetches.count(), 1)


def test_a_refused_fetch_is_boot_set_refused() raises:
    """Proves a fetch that is refused is `boot_set_refused` of class `release`, with the fetch's own text as the detail, and
    nothing is left in the boot directory. Catches a refused boot set reported as done, and a refusal blamed on the host."""
    var setup = Setup.new("prepare-refused")
    var params = setup.params(some(VERSION), none(), "")
    var ended = step(
        setup, Step.PREPARE, params, FakeSystemctl(), Refusing("netboot.json: not attested by the signer")
    )
    var detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "boot_set_refused")
    assert_equal(detail, "netboot.json: not attested by the signer")
    assert_equal(ended.err, "pxe prepare: netboot.json: not attested by the signer\n")
    assert_equal(len(setup.listing()), 0)


def test_a_boot_set_of_another_version_is_wrong_version() raises:
    """Proves a directory sealed as another version than the target, and a fetch that seals another version, are
    `wrong_version` of class `release` and the directory is removed. Catches a boot set of one release served as the next
    one's."""
    var setup = Setup.new("prepare-wrong")
    var both = List[BootPlatform]()
    both.append(ARM)
    both.append(X86)
    _ = setup.seal("2.0.0", both)
    var params = setup.params(some("2.0.0"), none(), "")
    var ended = step(setup, Step.PREPARE, params, FakeSystemctl(), Unreached())
    var detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "wrong_version")
    assert_equal(detail, join(setup.boot, "2.0.0") + " holds the boot sets of hostkeeper 1.2.3, not 2.0.0")
    assert_false(exists(join(setup.boot, "2.0.0")))

    var fetches = Fetches()
    params = setup.params(some("1.2.4"), none(), "")
    ended = step(setup, Step.PREPARE, params, FakeSystemctl(), Sealing(fetches, VERSION))
    detail = ended.refused(Outcome.FAILURE, Class.RELEASE, "wrong_version")
    assert_equal(detail, join(setup.boot, "1.2.4") + " holds the boot sets of hostkeeper 1.2.3, not 1.2.4")
    assert_false(exists(join(setup.boot, "1.2.4")))


def test_the_fetch_carries_the_settings_and_the_config_bounds() raises:
    """Proves the fetch is handed the settings: the `[prepare]` keys, the daemon config's signer and bounds, and the connect
    bound, and that its defaults are the paths the hostkeeper deb installs. Catches a `[prepare]` key that is parsed and then
    ignored, and a config bound passed to the wrong field."""
    var setup = Setup.new("prepare-job")
    var params = setup.params(some(VERSION), none(), "")
    var record = Recording()
    _ = step(setup, Step.PREPARE, params, FakeSystemctl(), record)
    setup.settings_with(
        'gh = "/opt/pinned/gh"\ntrusted-root = "/opt/pinned/root.json"\ndownload-timeout-secs = 123\n'
    )
    _ = step(setup, Step.PREPARE, params, FakeSystemctl(), record)
    expect_list(
        record.seen(),
        strings(
            "gh "
            + String(GH)
            + " root "
            + String(TRUSTED_ROOT)
            + " connect 30 total 14400 attestation 45 deb 1048576 roots 1",
            "gh /opt/pinned/gh root /opt/pinned/root.json connect 30 total 123 attestation 45 deb 1048576 roots 1",
        ),
    )


def test_each_settings_problem_is_bad_settings() raises:
    """Proves each settings problem is `bad_settings` of class `environment`, found before anything is fetched or removed: a
    file that is not there, a flag `serve` does not take, one it needs that is missing, a `dir` or `settings` the file may not
    set, a value of the wrong type, a `[prepare]` key that is not a flag, a daemon config that does not load, and a CA bundle
    holding no certificate. Catches a prepare that fetches gigabytes for an install whose serve would then refuse its
    settings."""
    var setup = Setup.new("prepare-settings")
    setup.versions(strings("keep"))
    var params = setup.params(some(VERSION), none(), "")
    var original = read_text(setup.settings)
    var shown = setup.settings.copy()
    var config = setup.path("hostkeeper.toml")
    var empty = setup.path("empty.pem")
    write_bytes(empty, String("").as_bytes())
    var texts = List[String]()
    var details = List[String]()
    texts.append(original.replace('mode = "router"\n', ""))
    details.append(shown + ": [serve]: the following required arguments were not provided: --mode <MODE>")
    texts.append(original.replace("[prepare]", "bogus = 1\n[prepare]"))
    details.append(shown + ": [serve]: unexpected argument '--bogus' found")
    texts.append(original.replace("[prepare]", 'dir = "/x"\n[prepare]'))
    details.append(shown + ": [serve]: the argument '--dir <DIR>' cannot be used multiple times")
    texts.append(original.replace("[prepare]", 'settings = "/x"\n[prepare]'))
    details.append(shown + ": [serve]: the argument '--settings <SETTINGS>' cannot be used multiple times")
    texts.append(original.replace('mode = "router"', 'mode = "both"'))
    details.append(
        shown + ": [serve]: invalid value 'both' for '--mode <MODE>' [possible values: proxy, router]"
    )
    texts.append(original.replace("[prepare]", "tftp-timeout-ms = true\n[prepare]"))
    details.append(
        shown + ': [serve] "tftp-timeout-ms": a value is a string or an integer, or an array of them'
    )
    texts.append(original + "bogus = 1\n")
    details.append(shown + ": [prepare]: unexpected argument '--bogus' found")
    texts.append(original + 'platform = ["macos-arm64"]\n')
    details.append(
        shown
        + ": [prepare]: invalid value 'macos-arm64' for '--platform <PLATFORMS>': \"macos-arm64\" is not a platform with a"
        " boot set: linux-x86_64 or linux-arm64"
    )
    texts.append(
        original.replace('daemon-config = "' + config + '"', 'daemon-config = "/nonexistent/daemon.toml"')
    )
    details.append("")
    texts.append(original.replace('ca-bundle = "' + setup.path("ca.pem") + '"', 'ca-bundle = "' + empty + '"'))
    details.append("ca-bundle " + empty + ": no certificate could be read")
    for i in range(len(texts)):
        setup.write_settings(texts[i])
        var ended = step(setup, Step.PREPARE, params, FakeSystemctl(), Unreached())
        var found = ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "bad_settings")
        if details[i].byte_length() == 0:
            assert_true(found.startswith("/nonexistent/daemon.toml: "), found)
        else:
            assert_equal(found, details[i])
        expect_list(setup.listing(), strings("keep"))
    unlink(setup.settings)
    var ended = step(setup, Step.PREPARE, params, FakeSystemctl(), Unreached())
    var found = ended.refused(Outcome.FAILURE, Class.ENVIRONMENT, "bad_settings")
    assert_true(found.startswith(shown + ": "), found)


def test_a_settings_file_of_another_owner_is_refused() raises:
    """Proves a settings file owned by another user than the host's owner is refused. Catches settings that anyone could write
    being obeyed as root."""
    var setup = Setup.new("prepare-owner")
    var params = setup.params(some(VERSION), none(), "")
    var host = Host[FakeSystemctl, Unreached](setup.owner + 1, FakeSystemctl(), Unreached())
    var out = String()
    var err = String()
    assert_equal(run(host, Step.PREPARE, params, Optional[String](), out, err), 1)
    assert_true(err.startswith("pxe prepare: " + setup.settings + ": "), err)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
