# =============================================================================
# test_linux_scope.mojo -- `LinuxScope`, which Linux updates a host reports due (`--maintenance-linux-scope`).
# =============================================================================
#
# The type moved here from the daemon's flags unchanged, so the look and the hook name one type; its flag parsing is also read
# through the daemon's tests (test_cli_start_hosts, test_daemon_flags_text), and these tests call it on its own. The wire enum
# `hostkeeper_proto.agent_maintenance.LinuxScope` is another type.
#
# Deviation from the Rust: the Rust `Default` is Security; here it is `LinuxScope(LinuxScope.SECURITY)`.
#
# Tests:
#   * test_the_two_words_are_the_two_scopes -- `security` and `all` parse to their scope, and the constants are 0 and 1. Catches a
#     word read as the other scope.
#   * test_any_other_word_is_refused_with_the_flags_words -- another word, a capital, an empty word and a padded word are refused
#     with `invalid value '<w>' for the maintenance linux scope: security or all`. Catches a parse that ignores case or trims.
#   * test_scopes_compare_by_their_kind -- equal for the same scope, unequal for the other. Catches an equality on identity.
#   * test_a_scope_is_written_as_the_rust_debug_text -- `Security` and `All`. Catches a lower case text in the help of a flag.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.linux_scope import LinuxScope


def _refusal(word: String) -> String:
    try:
        _ = LinuxScope.parse(word)
    except e:
        return String(e)
    return String()


# Proves the word `security` is the Security scope and `all` the All scope, and the constants are 0 and 1. Catches a word read as the
# other scope.
def test_the_two_words_are_the_two_scopes() raises:
    assert_equal(LinuxScope.parse("security").kind, LinuxScope.SECURITY)
    assert_equal(LinuxScope.parse("all").kind, LinuxScope.ALL)
    assert_equal(LinuxScope.SECURITY, 0)
    assert_equal(LinuxScope.ALL, 1)


# Proves any other word, a capital, an empty word and a padded one are each refused with the text the flag parser gives. Catches a
# parse that ignores case or trims.
def test_any_other_word_is_refused_with_the_flags_words() raises:
    assert_equal(_refusal("everything"), "invalid value 'everything' for the maintenance linux scope: security or all")
    assert_equal(_refusal("Security"), "invalid value 'Security' for the maintenance linux scope: security or all")
    assert_equal(_refusal("ALL"), "invalid value 'ALL' for the maintenance linux scope: security or all")
    assert_equal(_refusal(""), "invalid value '' for the maintenance linux scope: security or all")
    assert_equal(_refusal(" all"), "invalid value ' all' for the maintenance linux scope: security or all")


# Proves two scopes are equal when they are the same scope and unequal otherwise, by `==` and by `!=`. Catches an equality that is
# always true or always false.
def test_scopes_compare_by_their_kind() raises:
    var security = LinuxScope(LinuxScope.SECURITY)
    var all = LinuxScope(LinuxScope.ALL)
    assert_true(security == LinuxScope(LinuxScope.SECURITY))
    assert_true(all == LinuxScope(LinuxScope.ALL))
    assert_false(security == all)
    assert_true(security != all)
    assert_false(all != LinuxScope(LinuxScope.ALL))


# Proves a scope is written as the Rust `Debug` text, `Security` and `All`. Catches a lower case text.
def test_a_scope_is_written_as_the_rust_debug_text() raises:
    assert_equal(String(LinuxScope(LinuxScope.SECURITY)), "Security")
    assert_equal(String(LinuxScope(LinuxScope.ALL)), "All")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
