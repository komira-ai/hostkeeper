# =============================================================================
# test_start_error_texts.mojo -- the text and the exit status of the start errors a build for Linux does not raise yet: the pass
# over the step records, and the two files of a Mac's managed preferences.
# =============================================================================
#
# Behaviour tests of the `Display` and `exit_code` of `StartError` (crates/hostkeeper-daemon/src/start.rs) for the variants `Boot`,
# `MacConfig` and `MacFiles`, which the start tests of the Rust do not raise on a Linux host.
#
# Not ported: none. Deviation: `MAC_CONFIG` and `MAC_FILES` have no constructor (reserved for step H29), so the tests build them
# from their fields.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon.boot_error import BootError
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_FAILED, EXIT_LOCKED
from hostkeeper_daemon.start_error import StartError
from hostkeeper_steps._sys import IoError


# Proves a start stopped by the pass over the step records says what failed and ends with the failed status: the text is `the start
# pass could not run: ` and then the text of the boot error, which names the directory and the operating system's reason. Catches
# a start that ends with no cause, or with the config's status for a fault of the host's files.
def test_a_start_pass_that_could_not_run_says_why_and_ends_failed() raises:
    var source = BootError("/var/lib/updater/state/records", IoError.os(13))
    var error = StartError.boot(source)
    assert_equal(error.kind, StartError.BOOT)
    assert_equal(
        String(error),
        "the start pass could not run: cannot list the step records under /var/lib/updater/state/records: "
        + String(IoError.os(13)),
    )
    assert_equal(error.exit_code(), EXIT_FAILED)


# Proves the two errors of a Mac's managed preferences write their own sentence and the config's status: the config is `the daemon
# config is not made from the managed preferences: <why>` and the files are `a file is not made from the managed preferences:
# <why>`, each with status 3. Catches a Mac host that fails a start with the plain I/O text, or with a status that a unit restarts.
def test_a_mac_whose_managed_preferences_make_no_file_says_which_and_ends_with_the_config_status() raises:
    var config = StartError(StartError.MAC_CONFIG, String(), "no key for the heartbeat")
    assert_equal(String(config), "the daemon config is not made from the managed preferences: no key for the heartbeat")
    assert_equal(config.exit_code(), EXIT_CONFIG)

    var files = StartError(StartError.MAC_FILES, String(), "stores.toml is not writable")
    assert_equal(String(files), "a file is not made from the managed preferences: stores.toml is not writable")
    assert_equal(files.exit_code(), EXIT_CONFIG)


# Proves the exit status of every kind: the config, Mac config, Mac files, stores, Mac package and repositories errors end with
# the config status, a held lock with the locked status, and every other kind with the failed status. Catches a kind added to the
# wrong group, which a unit's restart policy would read wrongly.
def test_every_kind_ends_with_its_status() raises:
    var config = List[Int]()
    config.append(StartError.CONFIG)
    config.append(StartError.MAC_CONFIG)
    config.append(StartError.MAC_FILES)
    config.append(StartError.STORES)
    config.append(StartError.MACOS_PKG)
    config.append(StartError.REPOSITORIES)
    for kind in config:
        assert_equal(StartError(kind, String(), String()).exit_code(), EXIT_CONFIG, String(kind))
    assert_equal(StartError(StartError.LOCKED, String(), String()).exit_code(), EXIT_LOCKED)
    var failed = List[Int]()
    failed.append(StartError.IO)
    failed.append(StartError.RUNTIME)
    failed.append(StartError.OWN_VERSION)
    failed.append(StartError.BOOT)
    failed.append(StartError.NO_NOTIFY_SOCKET)
    failed.append(StartError.NO_ADAPTERS)
    for kind in failed:
        assert_equal(StartError(kind, String(), String()).exit_code(), EXIT_FAILED, String(kind))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
