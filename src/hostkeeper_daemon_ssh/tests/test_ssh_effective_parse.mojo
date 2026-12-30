# =============================================================================
# test_ssh_effective_parse.mojo -- what `sshd -T` printed, read: the words of each keyword, the recorded auth settings, the address a
# banner is read from, and the allow and deny lists.
# =============================================================================
#
# Port of the first four tests of crates/hostkeeper-daemon/src/ssh_effective_tests.rs; test_ssh_effective_cert.mojo ports the
# other three (the certificate login judgments).
#
# Ported: the_parse_keeps_each_keywords_words_in_order, the_auth_settings_name_every_keyword_of_the_rule,
# the_listening_address_is_one_a_connection_reaches, the_allow_and_deny_lists_say_who_is_kept_out.
# Not ported: nothing.
# Deviations from the Rust: `Settings` has no length in the contract, so "holds every keyword of the rule" is asserted by removing
# each of the ten keywords in turn and seeing the settings differ from the whole (a keyword missing from the record would not
# differ); an `Optional` result is compared through a sentinel string (`<none>`), which no keyword or word is.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_ssh.ssh_effective import AUTH_KEYWORDS, Effective

def _stock() -> String:
    """The stock effective configuration of a Debian host."""
    return (
        String("port 22\n")
        + "listenaddress 0.0.0.0:22\n"
        + "pubkeyauthentication yes\n"
        + "authenticationmethods any\n"
        + "permitrootlogin prohibit-password\n"
        + "passwordauthentication yes\n"
        + "kbdinteractiveauthentication no\n"
        + "usepam yes\n"
    )

comptime NONE = "<none>"
"""What an absent `Optional[String]` is shown as."""


def _shown(value: Optional[String]) -> String:
    """The value of an optional word, or the sentinel `<none>` when it is absent."""
    if value:
        return value.value().copy()
    return String(NONE)


def _excluded(effective: Effective, user: String, groups: List[String]) -> String:
    """The keyword that keeps `user` out, or `<none>`."""
    return _shown(effective.excluded(user, groups))


def _at(text: String, host: String, port: Int) raises:
    """Asserts the address a connection to the sshd of `text` goes to is `host` and `port`."""
    var listen = Effective.parse(text).listening()
    assert_equal(listen.host, host, msg=text)
    assert_equal(Int(listen.port), port, msg=text)


# Proves a keyword's lines are kept in order, a keyword with several values keeps all of them, the keyword's case is folded and a
# keyword with no value has no words. Catches a parse that keeps only the last line of a keyword, keeps the keyword's case, or
# reads a bare keyword as having a word.
def test_the_parse_keeps_each_keywords_words_in_order() raises:
    var text = String(
        "AllowUsers alice bob\nallowusers carol\nauthenticationmethods publickey,password keyboard-interactive\nbanner\n\n"
    )
    var effective = Effective.parse(text)
    assert_equal(effective.words("allowusers"), ["alice", "bob", "carol"])
    assert_equal(_shown(effective.first("allowusers")), "alice")
    assert_equal(effective.words("authenticationmethods"), ["publickey,password", "keyboard-interactive"])
    assert_equal(len(effective.words("banner")), 0)
    assert_equal(_shown(effective.first("banner")), NONE)
    assert_equal(_shown(effective.first("nothing")), NONE)


# Proves the recorded auth settings hold every keyword of the rule, an unset one as empty, and differ when one value differs.
# Catches a record that leaves a keyword out (a change of it goes unseen) or reads an unset one as a value, and a comparison that
# ignores a changed value.
def test_the_auth_settings_name_every_keyword_of_the_rule() raises:
    assert_equal(len(AUTH_KEYWORDS()), 10)
    var settings = Effective.parse(_stock()).auth_settings()
    for keyword in AUTH_KEYWORDS():
        var without = settings.copy()
        without.remove(keyword)
        assert_false(without == settings, msg=keyword + " is a key of the settings")
    var pubkey = settings.get("pubkeyauthentication")
    assert_equal(len(pubkey), 1)
    assert_equal(pubkey[0], ["yes"])
    assert_equal(len(settings.get("allowusers")), 0)
    var changed = Effective.parse(_stock().replace("passwordauthentication yes", "passwordauthentication no"))
    assert_false(changed.auth_settings() == settings)
    assert_true(Effective.parse(_stock()).auth_settings() == settings)


# Proves the address a banner is read from: the first listen address with every-address read as the loopback, its own port when it
# has one, else the `port`, else 22, and an IPv6 address in brackets or bare. Catches a banner read from 0.0.0.0 or ::, a listen
# address that ignores its own port, a bracketed address that keeps its brackets, and a bare IPv6 address cut at its last colon.
def test_the_listening_address_is_one_a_connection_reaches() raises:
    _at("", "127.0.0.1", 22)
    _at("port 2222\n", "127.0.0.1", 2222)
    _at("port x\n", "127.0.0.1", 22)
    _at("port 22\nlistenaddress 0.0.0.0:2200\n", "127.0.0.1", 2200)
    _at("port 2222\nlistenaddress 192.0.2.3\n", "192.0.2.3", 2222)
    _at("listenaddress [::]:22\n", "::1", 22)
    _at("listenaddress [fe80::1]:2200\n", "fe80::1", 2200)
    _at("listenaddress [fe80::1]\n", "fe80::1", 22)
    _at("listenaddress [fe80::1\n", "fe80::1", 22)
    _at("listenaddress fe80::1\n", "fe80::1", 22)
    _at("listenaddress 192.0.2.9:x\n", "192.0.2.9", 22)
    _at("listenaddress :22\n", "127.0.0.1", 22)


# Proves each allow and deny list keeps out the user it names, in sshd's order, and patterns with `*`, `?` and a host part name
# users; with no list the user is in. Catches a deny list that loses to an allow list, a `*` or `?` that does not match, a host
# part that is taken as part of the name, an allow group list that lets a user with no group in, and a user in no list that is kept
# out.
def test_the_allow_and_deny_lists_say_who_is_kept_out() raises:
    var none = List[String]()

    var free = Effective.parse(_stock())
    assert_equal(_excluded(free, "root", ["root"]), NONE)

    var deny_user = Effective.parse("denyusers ro*\nallowusers root\n")
    assert_equal(_excluded(deny_user, "root", none), "denyusers")

    var allow_user = Effective.parse("allowusers alice b?b admin@10.0.0.*\n")
    assert_equal(_excluded(allow_user, "root", none), "allowusers")
    assert_equal(_excluded(allow_user, "alice", none), NONE)
    assert_equal(_excluded(allow_user, "bob", none), NONE)
    assert_equal(_excluded(allow_user, "admin", none), NONE)
    assert_equal(_excluded(allow_user, "alicex", none), "allowusers")
    var one_more = Effective.parse("allowusers ab?\n")
    assert_equal(_excluded(one_more, "ab", none), "allowusers")
    assert_equal(_excluded(one_more, "abc", none), NONE)

    var deny_group = Effective.parse("denygroups wheel\n")
    assert_equal(_excluded(deny_group, "root", ["staff", "wheel"]), "denygroups")
    assert_equal(_excluded(deny_group, "root", ["staff"]), NONE)

    var allow_group = Effective.parse("allowgroups ops\n")
    assert_equal(_excluded(allow_group, "root", ["staff"]), "allowgroups")
    assert_equal(_excluded(allow_group, "root", none), "allowgroups")
    assert_equal(_excluded(allow_group, "root", ["staff", "ops"]), NONE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
