# =============================================================================
# test_ssh_effective_cert.mojo -- whether a certificate alone logs a user in under an effective configuration, which keyword fails,
# whether the trust files are the drop-in's, and which failures are the stock configuration shadowing the drop-in.
# =============================================================================
#
# Port of the last three tests of crates/hostkeeper-daemon/src/ssh_effective_tests.rs; test_ssh_effective_parse.mojo ports the first
# four.
#
# Ported: a_certificate_login_needs_public_keys_alone_and_root_login_for_root,
# the_trust_files_are_ours_only_when_each_keyword_carries_our_path, only_the_trust_keywords_are_shadowed.
# Not ported: nothing.
# Deviations from the Rust: `cert_login` raises `Failing` instead of returning it, so the tests read its answer as `ok` or the failing
# keyword (`_judged`); `Ours` is built by field name.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_ssh.ssh_effective import Effective, Failing, Ours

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

comptime PRINCIPALS = "/etc/ssh/hostkeeper/principals.%u"
"""The principals file with its `%u`, as the drop-in writes it."""

comptime OK = "ok"
"""What a judged login is shown as when nothing fails."""


def _ours() -> Ours:
    """The drop-in's three paths, for the login user `root`."""
    return Ours(
        ca_keys="/etc/ssh/hostkeeper/user_ca.pub",
        principals=PRINCIPALS,
        principals_expanded="/etc/ssh/hostkeeper/principals.root",
        revoked="/etc/ssh/hostkeeper/revoked",
    )


def _with_ours(base: String) -> Effective:
    """The effective configuration `base` with the drop-in's three trust keywords, as sshd prints them."""
    return Effective.parse(
        base
        + "trustedusercakeys /etc/ssh/hostkeeper/user_ca.pub\n"
        + "authorizedprincipalsfile "
        + PRINCIPALS
        + "\n"
        + "revokedkeys /etc/ssh/hostkeeper/revoked\n"
    )


def _judged(effective: Effective, user: String, ours: Optional[Ours]) -> String:
    """`ok` when a certificate logs `user` in, else the keyword that fails."""
    try:
        effective.cert_login(user, ours)
    except failing:
        return failing.keyword.copy()
    return String(OK)


def _ok(text: String, user: String) -> String:
    """The judgment of the configuration `text`, with no trust files to hold."""
    return _judged(Effective.parse(text), user, Optional[Ours]())


def _methods(value: String) -> String:
    """The stock configuration with its `authenticationmethods` set to `value`."""
    return _stock().replace("authenticationmethods any", "authenticationmethods " + value)


def _root(value: String) -> String:
    """The stock configuration with its `permitrootlogin` set to `value`."""
    return _stock().replace("prohibit-password", value)


# Proves a certificate alone logs a user in under the stock settings, and each setting that would stop it is named: public keys off,
# a method list with no alternative of `publickey` alone, and for root a `permitrootlogin` of `no` or `forced-commands-only`; an
# account other than root is not held to `permitrootlogin`. Catches a login judged possible with public keys off, with a method list
# that needs a password as well, or for root with root login refused, and a deploy account refused for root's setting.
def test_a_certificate_login_needs_public_keys_alone_and_root_login_for_root() raises:
    assert_equal(_ok(_stock(), "root"), OK)
    # No method list at all is no restriction.
    assert_equal(_ok("pubkeyauthentication yes\npermitrootlogin yes\n", "root"), OK)
    assert_equal(_ok(_stock().replace("yes\nauth", "no\nauth"), "root"), "pubkeyauthentication")
    assert_equal(_ok("port 22\n", "root"), "pubkeyauthentication")

    assert_equal(_ok(_methods("publickey,password"), "root"), "authenticationmethods")
    assert_equal(_ok(_methods("publickey,password publickey"), "root"), OK)
    assert_equal(_ok(_methods("password"), "root"), "authenticationmethods")

    assert_equal(_ok(_root("yes"), "root"), OK)
    assert_equal(_ok(_root("without-password"), "root"), OK)
    assert_equal(_ok(_root("no"), "root"), "permitrootlogin")
    assert_equal(_ok(_root("forced-commands-only"), "root"), "permitrootlogin")
    assert_equal(_ok(_root("no"), "deploy"), OK)


# Proves the trust files are ours only when each of the three keywords has exactly the one path the drop-in names (the principals
# file with `%u` or expanded), and the keyword that is not is named and read as shadowed by the stock configuration. Catches a trust
# keyword that is not checked, a different CA file accepted as ours, a keyword with two paths accepted, and a failure named after the
# wrong keyword.
def test_the_trust_files_are_ours_only_when_each_keyword_carries_our_path() raises:
    var ours = _ours()
    assert_equal(_judged(_with_ours(_stock()), "root", Optional(ours.copy())), OK)
    var expanded = Effective.parse(
        _stock()
        + "trustedusercakeys "
        + ours.ca_keys
        + "\nauthorizedprincipalsfile "
        + ours.principals_expanded
        + "\nrevokedkeys "
        + ours.revoked
        + "\n"
    )
    assert_equal(_judged(expanded, "root", Optional(ours.copy())), OK)

    assert_equal(_judged(Effective.parse(_stock()), "root", Optional(ours.copy())), "trustedusercakeys")
    var other_ca = (
        _stock()
        + "trustedusercakeys /etc/ssh/other.pub\nauthorizedprincipalsfile /etc/ssh/hostkeeper/principals.%u\nrevokedkeys"
        " /etc/ssh/hostkeeper/revoked\n"
    )
    assert_equal(_judged(Effective.parse(other_ca), "root", Optional(ours.copy())), "trustedusercakeys")
    var no_principals = _stock() + "trustedusercakeys /etc/ssh/hostkeeper/user_ca.pub\n"
    assert_equal(_judged(Effective.parse(no_principals), "root", Optional(ours.copy())), "authorizedprincipalsfile")
    var no_revoked = no_principals + "authorizedprincipalsfile /etc/ssh/hostkeeper/principals.%u\n"
    assert_equal(_judged(Effective.parse(no_revoked), "root", Optional(ours.copy())), "revokedkeys")


# Proves only the three trust keywords are read as shadowed. Catches a failing public-key, method or root-login setting read as the
# stock file shadowing the drop-in (the report would then blame the stock file for a setting the drop-in does not set), and a trust
# keyword that is not.
def test_only_the_trust_keywords_are_shadowed() raises:
    for keyword in ["trustedusercakeys", "authorizedprincipalsfile", "revokedkeys"]:
        assert_true(Failing(keyword.copy()).is_shadowed(), msg=keyword)
    for keyword in ["pubkeyauthentication", "authenticationmethods", "permitrootlogin"]:
        assert_false(Failing(keyword.copy()).is_shadowed(), msg=keyword)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
