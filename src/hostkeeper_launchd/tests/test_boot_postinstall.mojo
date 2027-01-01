# =============================================================================
# test_boot_postinstall.mojo -- the boot id of a Mac, read from `kern.bootsessionuuid`, and the text of the pkg's postinstall
# script.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/bootid.rs and postinstall.rs. The boot id is read by `sysctl -n` through a command
# runner (komira's `macos_sys` reads integer sysctls only), the runner the fake of `hostkeeper_observe.fake_io`; the fixture is
# the file of crates/hostkeeper-launchd/tests/fixtures, staged by `test_data` as fixtures/sysctl-bootsessionuuid.txt.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_launchd.bootid import BOOT_SESSION_UUID, SysctlBootId, parse_boot_session_uuid
from hostkeeper_launchd.postinstall import (
    DAEMON_CONFIG,
    MANAGED_CONFIG,
    MANAGED_MACOS_PKG,
    MANAGED_STORES,
    Postinstall,
)
from hostkeeper_observe.error import RunError
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import CommandOutput
from hostkeeper_steps.clock import BootIdError


def _fixture() raises -> String:
    with open("fixtures/sysctl-bootsessionuuid.txt", "r") as f:
        return f.read()


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _output(code: Int32, text: String) -> CommandOutput:
    return CommandOutput(Optional[Int32](code), _bytes(text), False)


def _refused(text: String) -> BootIdError:
    try:
        _ = parse_boot_session_uuid(text)
    except e:
        return e^
    return BootIdError.empty("no error")


# Proves the boot id is the UUID of the sysctl's text, trimmed, and an empty text or one that is no UUID is refused naming the
# sysctl. Catches an id that keeps the line feed, or an empty id taken.
def test_the_boot_id_is_the_trimmed_uuid() raises:
    assert_equal(parse_boot_session_uuid(_fixture()).as_str(), "6F1E9C2A-4B3D-4E8F-A1C7-0D5B9E2F3A64")
    assert_equal(BOOT_SESSION_UUID, "kern.bootsessionuuid")
    assert_equal(String(_refused("  \n")), "the boot id read from kern.bootsessionuuid is empty")
    assert_equal(
        String(_refused("not-a-uuid\n")),
        'the boot id read from kern.bootsessionuuid is not a UUID: "not-a-uuid"',
    )


# Proves the source runs `/usr/sbin/sysctl -n kern.bootsessionuuid` and reads its output, and a command that fails, exits with a
# code, or ends by a signal is a read error naming what failed. Catches a boot id taken from a failed command.
def test_the_source_runs_sysctl_and_reports_its_failures() raises:
    var runner = FakeCommandRunner()
    runner.then(_output(0, _fixture()))
    var source = SysctlBootId[FakeCommandRunner](runner.copy())
    assert_equal(source.read().as_str(), "6F1E9C2A-4B3D-4E8F-A1C7-0D5B9E2F3A64")
    var calls = runner.calls()
    assert_equal(" ".join(calls[0].argv), "/usr/sbin/sysctl -n kern.bootsessionuuid")
    var failures = List[String]()
    runner.then_error(RunError.failed("/usr/sbin/sysctl", "gone"))
    runner.then(_output(1, ""))
    runner.then(CommandOutput(Optional[Int32](), List[UInt8](), False))
    for _ in range(3):
        try:
            _ = source.read()
        except e:
            failures.append(String(e))
    assert_equal(len(failures), 3)
    assert_equal(
        failures[0],
        "the boot id cannot be read from kern.bootsessionuuid: cannot run /usr/sbin/sysctl: gone",
    )
    assert_equal(
        failures[1], "the boot id cannot be read from kern.bootsessionuuid: sysctl exited with Some(1)"
    )
    assert_equal(
        failures[2], "the boot id cannot be read from kern.bootsessionuuid: sysctl ended by a signal"
    )


# Proves the postinstall script is exactly the expected text, loads the job only when launchd does not hold it, never boots out,
# and holds no seed and no managed-config write. Catches a script that boots out the running daemon (a self-update runs it).
def test_the_postinstall_script_text() raises:
    var script = Postinstall.pkg().script()
    var expected = (
        "#!/bin/sh\n"
        "# The hostkeeper pkg's postinstall: load the daemon's launchd job when launchd does\n"
        "# not have it loaded, and leave it alone when it does. An installer the daemon\n"
        "# itself runs (its self-update) must not boot the running daemon out, so the job is\n"
        "# never booted out here; its new plist takes effect at the next boot. A first\n"
        "# install, or a host where the job is not loaded, gets it enabled (a job marked\n"
        "# disabled is not loaded by bootstrap) and then loaded.\n"
        "'/bin/launchctl' print 'system/dev.hostkeeper.hostkeeper' >/dev/null 2>&1 && exit 0\n"
        "'/bin/launchctl' enable 'system/dev.hostkeeper.hostkeeper'\n"
        "exec '/bin/launchctl' bootstrap system '/Library/LaunchDaemons/dev.hostkeeper.hostkeeper.plist'\n"
    )
    assert_equal(script, expected)
    assert_true("bootout" not in script)


# Proves a path with a space or a quote is one shell word: a quote is written as `'\''`. Catches a path that splits or breaks
# out of its quotes.
def test_a_path_with_a_space_or_a_quote_is_one_shell_word() raises:
    var script = Postinstall("/Applications/My Tools/launchctl", "/tmp/it's.plist").script()
    assert_true("'/Applications/My Tools/launchctl' print " in script)
    assert_true("bootstrap system '/tmp/it'\\''s.plist'\n" in script)


# Proves the daemon's config paths. Catches a path that drifted from the one the daemon reads.
def test_the_config_paths() raises:
    assert_equal(DAEMON_CONFIG, "/etc/hostkeeper/hostkeeper.toml")
    assert_equal(MANAGED_CONFIG, "/Library/Managed Preferences/dev.hostkeeper.config.plist")
    assert_equal(MANAGED_STORES, "/Library/Managed Preferences/dev.hostkeeper.stores.plist")
    assert_equal(MANAGED_MACOS_PKG, "/Library/Managed Preferences/dev.hostkeeper.macos-pkg.plist")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
