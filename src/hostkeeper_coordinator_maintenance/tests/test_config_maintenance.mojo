# =============================================================================
# test_config_maintenance.mojo -- the value of `--macos-update-via` (config_maintenance.mojo).
# =============================================================================
#
# Ports the three tests of crates/hostkeeper-coordinator/src/config_maintenance_tests.rs at the value parser:
# without_the_flag_or_with_daemon_the_way_is_the_daemon, apple_business_is_refused_naming_the_flag_and_the_reason and
# any_other_value_is_refused. Differences: the Rust tests drive clap, so they also assert that the refusal names the flag
# (`--macos-update-via`, `'apple-business'`) and is clap's `ValueValidation`; the flag's registration and its default are step
# H14's, so here the parser's own text is asserted whole and the default is the value `DEFAULT_VIA`. Not ported: the flag name
# and clap's error kind (step H14), and `tests/start_maintenance.rs` (it starts the binary: step H14).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_maintenance.config_maintenance import (
    APPLE_BUSINESS,
    DEFAULT_VIA,
    MacosUpdateVia,
    UpdateViaRefused,
    update_via,
)


def _refusal(text: String) raises -> String:
    try:
        _ = update_via(text)
    except refused:
        return String(refused)
    return String("no refusal")


# Proves: the default value of the flag is `daemon`, `daemon` given is the daemon and the way with no value is the daemon.
# Catches: a default other than the one way this build can apply a Mac's update.
def test_without_the_flag_or_with_daemon_the_way_is_the_daemon() raises:
    assert_equal(String(DEFAULT_VIA), "daemon")
    assert_true(update_via(String(DEFAULT_VIA)) == MacosUpdateVia.DAEMON)
    assert_true(update_via("daemon") == MacosUpdateVia.DAEMON)
    assert_true(MacosUpdateVia() == MacosUpdateVia.DAEMON)


# Proves: `apple-business` is refused with the reason, word for word (no call installs an update on one Mac).
# Catches: a way that is accepted at start and then never runs, or a refusal that does not say why.
def test_apple_business_is_refused_naming_the_reason() raises:
    assert_equal(String(APPLE_BUSINESS), "apple-business")
    assert_equal(
        _refusal(String(APPLE_BUSINESS)),
        "apple-business is not built: Apple Business offers no call that installs an update on one Mac; only daemon is taken",
    )


# Proves: any other value, the empty one and one the design does not name included, is refused with the reason
# `only daemon is taken`, and not with the one of `apple-business`. Catches: a value that falls through to the default way.
def test_any_other_value_is_refused() raises:
    var others: List[String] = ["mdm", "", "Daemon", "daemon ", " daemon", "apple-business "]
    for i in range(len(others)):
        assert_equal(_refusal(others[i]), "only daemon is taken")


# Proves: a refusal is the text it says and is equal only to a refusal of the same text, and a way other than the daemon is not the
# daemon. Catches: two refusals of different reasons read as one.
def test_refusals_and_ways_compare_by_what_they_say() raises:
    var only = UpdateViaRefused("only daemon is taken")
    assert_true(only == UpdateViaRefused("only daemon is taken"))
    assert_true(only != UpdateViaRefused(String(APPLE_BUSINESS)))
    assert_true(MacosUpdateVia(1) != MacosUpdateVia.DAEMON)
    assert_false(MacosUpdateVia(1) == MacosUpdateVia.DAEMON)
    var got = UpdateViaRefused("")
    try:
        _ = update_via("mdm")
    except refused:
        got = refused.copy()
    assert_true(got == only)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
