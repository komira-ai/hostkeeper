# =============================================================================
# test_cli_help_text_goldens.mojo -- every help text of the `hostkeeper` command line equals its shared golden, byte for byte.
# =============================================================================
#
# The goldens are crates/hostkeeper-daemon/tests/fixtures/shared/cli/help_<name>.txt, the text clap renders for the program and
# for each command with `--help` (`_long`) and `-h` (`_short`). The Rust test
# `each_help_text_equals_its_shared_golden` (crates/hostkeeper-daemon/tests/cli_removed_verbs.rs) holds clap's text to the same
# files, so the Mojo constants and clap's output are held to one text.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/shared/cli/help_<name>.txt` from
# //crates/hostkeeper-daemon:tests/fixtures/shared.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon.cli_help_text import help_of
from hostkeeper_steps._sys import read_text

comptime SHARED = "fixtures/shared/cli/help_"


def _golden(name: String) raises -> String:
    return read_text(String(SHARED) + name + ".txt")


def _path(command: String) -> List[String]:
    var out = List[String]()
    if command.byte_length() > 0:
        out.append(command)
    return out^


def _check(command: String, name: String) raises:
    assert_equal(help_of(_path(command), True), _golden(name + "_long"), msg="help_" + name + "_long")
    assert_equal(help_of(_path(command), False), _golden(name + "_short"), msg="help_" + name + "_short")


# Proves the program's help, `--help` and `-h`, is its golden byte for byte. Catches a Mojo text that drifted from clap's.
def test_the_programs_help_equals_its_goldens() raises:
    _check("", "top")


# Proves the help of `daemon`, `--help` and `-h`, is its golden byte for byte. Catches a flag or a default the Mojo text
# words otherwise than clap.
def test_the_daemons_help_equals_its_goldens() raises:
    _check("daemon", "daemon")


# Proves the help of `maintenance-hook`, `--help` and `-h`, is its golden byte for byte. Catches a hook flag worded or ordered
# otherwise than clap.
def test_the_maintenance_hooks_help_equals_its_goldens() raises:
    _check("maintenance-hook", "maintenance_hook")


# Proves the help of the local verbs `activate`, `pin`, `unpin` and `renew`, `--help` and `-h`, is each its golden byte for
# byte. Catches a local verb whose help drifted from clap's.
def test_the_local_verbs_help_equals_their_goldens() raises:
    _check("activate", "activate")
    _check("pin", "pin")
    _check("unpin", "unpin")
    _check("renew", "renew")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
