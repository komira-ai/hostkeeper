# =============================================================================
# test_unit_file.mojo -- the unit the `pxe` .deb ships, `packaging/pxe/deb/pxe.service`, against the program: its `ExecStart`
# runs the program the .deb installs, with arguments `pxe serve` accepts.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/tests/unit_file.rs (the_unit_runs_the_installed_program_with_flags_it_accepts,
# a_unit_with_a_flag_the_program_lacks_is_refused).
#
# Files read, staged from //:packaging/pxe/deb/pxe.service under golden/:
#   golden/pxe.service
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import read_text

from hostkeeper_pxe.cli import ServeLine, parse_serve_line
from hostkeeper_pxe.hook_kit import strings

comptime GOLDEN = "golden/pxe.service"


def _from_settings() -> List[String]:
    """The flags the settings file's `[serve]` table adds at run time, which the unit's line does not carry."""
    return strings(
        "--mode", "router", "--address", "192.0.2.10", "--coordinator", "https://192.0.2.1:8444", "--ca-file",
        "/etc/pxe/ca.pem", "--token-file", "/etc/pxe/token", "--daemon-config", "/etc/hostkeeper/hostkeeper.toml",
        "--ssh-authorized-keys", "/etc/pxe/keys", "--user-id", "65534", "--group-id", "65534",
    )


def exec_start(unit: String) raises -> List[String]:
    """The words of the `ExecStart` line of `unit`."""
    var lines = List[String]()
    for piece in unit.split("\n"):
        var line = String(piece)
        if line.startswith("ExecStart="):
            lines.append(String(line[byte=10:]))
    assert_equal(len(lines), 1, String("one ExecStart: ", unit))
    var words = List[String]()
    for word in lines[0].split():
        words.append(String(word))
    return words^


def test_the_unit_runs_the_installed_program_with_flags_it_accepts() raises:
    """Proves that the unit runs `/usr/lib/pxe/pxe`, where the .deb installs the program, and that its arguments are a `serve`
    command line the program's own parser reads: the settings file `/etc/pxe/pxe.toml`, the directory `/var/lib/pxe/current`
    and the readiness notice for its `Type=notify`. Catches a unit whose program path or flags drift from the program and the
    hook's boot directory."""
    var golden = read_text(GOLDEN)
    var words = exec_start(golden)
    assert_equal(words[0], "/usr/lib/pxe/pxe")
    var args = List[String]()
    for i in range(1, len(words)):
        args.append(words[i].copy())
    var line = parse_serve_line(args, _from_settings())
    assert_true(line == ServeLine(Optional[String]("/etc/pxe/pxe.toml"), "/var/lib/pxe/current", True))
    assert_true("\nType=notify\n" in golden, golden)


def test_a_unit_with_a_flag_the_program_lacks_is_refused() raises:
    """Proves that a unit line with a flag the program does not have is refused by the same check. Catches a check that would
    pass any line."""
    var drifted = read_text(GOLDEN).replace("--notify-systemd", "--notify-systemd --archive-dir /x")
    var words = exec_start(drifted)
    var args = List[String]()
    for i in range(1, len(words)):
        args.append(words[i].copy())
    var refused = String()
    try:
        _ = parse_serve_line(args, _from_settings())
    except e:
        refused = String(e)
    assert_equal(refused, "unexpected argument '--archive-dir' found")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
