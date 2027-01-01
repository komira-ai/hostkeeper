# =============================================================================
# test_files.mojo -- the console's files: read at start, read again on the reload tick, a refused one kept out (files.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/files_tests.rs): no_operators_file_means_nobody,
# a_reload_takes_a_changed_file_and_keeps_the_last_good_one, a_broken_file_refuses_the_start_naming_its_flag,
# without_a_targets_file_no_address_is_configured.
#
# Differences from the Rust: the Rust prints the empty set of files as `ConsoleFiles { paths: None, .. }`; the Mojo has no
# `Debug`, so that line is not ported (`given()` says the same).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.operators import Denied, Need
from hostkeeper_console.testing_files import Scratch
from hostkeeper_enrollment.names import MacAddress
from hostkeeper_steps._sys import read_file

from hostkeeper_coordinator_console.files import ConsoleFiles, ConsoleFilesError
from hostkeeper_coordinator_console.testing import OPERATORS, write_files


def _denied(files: ConsoleFiles, name: String, need: Need) -> Int:
    """The number of the refusal of the grant, -1 when it is given."""
    try:
        _ = files.grant(name, need)
        return -1
    except why:
        return why.index


def _address(files: ConsoleFiles, name: String, mac: MacAddress) raises -> String:
    var grant = files.grant(name, Need.POWER)
    var address = grant.targets.address_of(mac)
    return String(address.value()) if address else String("none")


# Proves: with no operators file nobody has access, and a file's operators have what it says: alice everything, bob no power, a name
# the file does not list nothing; the devices' files for the clean-up after a stream are none without files.
# Catches: an absent file that lets everyone in, and a power flag that is ignored.
def test_no_operators_file_means_nobody() raises:
    var none = ConsoleFiles()
    none.reload()
    assert_false(none.given())
    assert_false(Bool(none.devices()))
    assert_equal(_denied(none, "alice", Need.CONSOLE), Denied.NO_CONSOLE_ACCESS.index)
    var dir = Scratch.new("console-files-grant")
    var files = ConsoleFiles.read(write_files(dir, String(OPERATORS)))
    assert_true(files.given())
    assert_true(Bool(files.devices()))
    assert_equal(_denied(files, "alice", Need.POWER), -1)
    assert_equal(_denied(files, "bob", Need.POWER), Denied.POWER_NOT_PERMITTED.index)
    assert_equal(_denied(files, "carol", Need.CONSOLE), Denied.NO_CONSOLE_ACCESS.index)
    _ = dir^


# Proves: a reload takes a changed file, and when every file is broken it keeps the last good one of each.
# Catches: a reload that empties the operators on a broken file (locking everyone out), and one that never reloads.
def test_a_reload_takes_a_changed_file_and_keeps_the_last_good_one() raises:
    var dir = Scratch.new("console-files-reload")
    var paths = write_files(dir, String(OPERATORS))
    var files = ConsoleFiles.read(paths)
    files.reload()
    assert_equal(_denied(files, "alice", Need.POWER), -1)
    _ = write_files(dir, String('[[operator]]\nname = "carol"\n'))
    var targets = paths.targets.value()
    _ = dir.put_text("console-targets.toml", String('[[target]]\nmac = "0c:c4:7a:00:00:01"\naddress = "192.0.2.99"\n'), 0o644)
    files.reload()
    assert_equal(_denied(files, "alice", Need.CONSOLE), Denied.NO_CONSOLE_ACCESS.index)
    var bmc = MacAddress.parse("0c:c4:7a:00:00:01")
    assert_equal(_address(files, "carol", bmc), "192.0.2.99")
    _ = dir.put_text("console-operators.toml", String("not toml ["), 0o644)
    _ = dir.put_text("console-targets.toml", String("not toml ["), 0o644)
    _ = dir.put_text("bmc.toml", String("not toml ["), 0o600)
    files.reload()
    var grant = files.grant("carol", Need.POWER)
    assert_equal(grant.credential[].user(), "ADMIN")
    assert_equal(_address(files, "carol", bmc), "192.0.2.99")
    assert_equal(targets, dir.join("console-targets.toml"))
    _ = dir^


# Proves: a broken file refuses the start and its error begins with the flag that names it.
# Catches: a start that runs with a file it could not read, and an error that does not say which file.
def test_a_broken_file_refuses_the_start_naming_its_flag() raises:
    var dir = Scratch.new("console-files-start")
    var paths = write_files(dir, String(OPERATORS))
    var names = List[String]()
    names.append(String("console-operators.toml"))
    names.append(String("console-targets.toml"))
    names.append(String("bmc.toml"))
    var flags = List[String]()
    flags.append(String("--console-operators-file"))
    flags.append(String("--console-targets-file"))
    flags.append(String("--console-bmc-credential-file"))
    for i in range(3):
        var path = dir.join(names[i])
        var good = read_file(path)
        _ = dir.put(names[i], String("not toml [").as_bytes(), 0o600)
        var text = String()
        try:
            _ = ConsoleFiles.read(paths)
        except why:
            text = String(why)
            assert_equal(why.kind, i)
        assert_true(text.startswith(flags[i]), text)
        _ = dir.put(names[i], Span(good), 0o600)
    _ = dir^


# Proves: without a targets file no address is configured, and a targets file written later is not read by a reload.
# Catches: a reload that starts reading a file the coordinator was started without.
def test_without_a_targets_file_no_address_is_configured() raises:
    var dir = Scratch.new("console-files-no-targets")
    var paths = write_files(dir, String(OPERATORS))
    var written = paths.targets.value()
    paths.targets = Optional[String]()
    var files = ConsoleFiles.read(paths)
    var bmc = MacAddress.parse("0c:c4:7a:00:00:01")
    assert_equal(_address(files, "alice", bmc), "none")
    _ = dir.put_text("console-targets.toml", String('[[target]]\nmac = "0c:c4:7a:00:00:01"\naddress = "192.0.2.99"\n'), 0o644)
    files.reload()
    assert_equal(_address(files, "alice", bmc), "none")
    assert_equal(written, dir.join("console-targets.toml"))
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
