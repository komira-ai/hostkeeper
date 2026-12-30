# =============================================================================
# test_daemon_flags_text.mojo -- the text of the flags of `hostkeeper daemon` and of the scope of the Linux updates: Rust's Debug
# text, for the scope `all` and for a given ready file.
# =============================================================================
#
# The port of the `Debug` derive of `DaemonFlags` and `LinuxScope` of crates/hostkeeper-daemon/src/cli.rs (lines 172 to 253). The
# Rust has no test of the Debug text; its tests of the flags (ported in test_flag_table_reading.mojo and test_cli_parse_top.mojo)
# compare the structs. The text is what a test failure prints, so these tests assert the parts of it that name the scope and the
# ready file.
#
# Deviations from the Rust: a `Bool` is written `True` and `False` (the standard library's text), where Rust's Debug writes `true`
# and `false`; the tests do not assert that part.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.daemon_flags import DaemonFlags
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope


# Proves the scope writes Rust's variant names: `Security` for the default and `All` for `all`. Catches a scope that writes its
# number.
def test_a_scope_is_written_as_its_variant() raises:
    assert_equal(String(LinuxScope(LinuxScope.SECURITY)), "Security")
    assert_equal(String(LinuxScope(LinuxScope.ALL)), "All")


# Proves the flags write a ready file as `Some("<path>")` and none as `None`, and the scope in its place, the others untouched.
# Catches flags whose text drops the ready file or the scope.
def test_the_flags_write_the_ready_file_and_the_scope() raises:
    var flags = DaemonFlags.defaults()
    var plain = String(flags)
    assert_true(plain.startswith("DaemonFlags { config: "), plain)
    assert_true(", ready_file: None, " in plain, plain)
    assert_true(", maintenance_linux_scope: Security, " in plain, plain)
    assert_true(plain.endswith(" } }"), plain)

    flags.ready_file = Optional[String]("ready.pid")
    flags.maintenance_linux_scope = LinuxScope(LinuxScope.ALL)
    var given = String(flags)
    assert_true(', ready_file: Some("ready.pid"), ' in given, given)
    assert_true(", maintenance_linux_scope: All, " in given, given)
    assert_true(", ready_file: None" not in given, given)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
