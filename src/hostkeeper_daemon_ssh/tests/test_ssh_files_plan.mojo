# =============================================================================
# test_ssh_files_plan.mojo -- the record's checks, the bytes of each file of the sshd setup, where each goes, and the wire name of every state.
# =============================================================================
#
# Port of the first four tests of crates/hostkeeper-daemon/src/ssh_files_tests.rs (the record's checks and the bytes of each file);
# test_ssh_files_install.mojo ports the install tests and test_ssh_files_restore.mojo the snapshot and uninstall tests.
#
# Ported: a_good_record_is_a_plan, a_record_that_cannot_be_written_safely_is_refused_with_its_field,
# the_drop_in_sets_the_three_trust_keywords_and_passwords_only_on_request, the_wanted_files_and_the_names_of_the_states.
# New in the Mojo port: the_two_states_the_rust_test_leaves_out_have_their_wire_names (`no_include`, `blocked_by_access_group`,
# which the Rust test's list of wire names does not hold).
# Not ported: nothing.
# Deviations from the Rust: `plan` raises `Refused`, which `_refusal` catches; the serials are compared one by one (a `List[UInt64]`
# against literals); the scratch directory is `hostkeeper_steps.fakes.scratch` below the test temporary directory.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_ssh.link_seam import PushedSsh
from hostkeeper_daemon_ssh.ssh_files import (
    Plan,
    Refused,
    SshPaths,
    SshState,
    plan,
    render_ca_keys,
    render_drop_in,
    wanted,
)
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch

comptime ED = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
"""A CA public key, as the coordinator sends it."""


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    return List[UInt8](text.as_bytes())


def _text(bytes: List[UInt8]) -> String:
    """The text of `bytes`, which are UTF-8 in every file of the setup."""
    return String(unsafe_from_utf8=Span(bytes))


def _access() -> PushedSsh:
    """A good record: key `ED` with a comment, login user root, principal hk-host-web-04, serials 9, 3, 9, passwords kept."""
    return PushedSsh(4, True, [ED + " fleet-ca"], "root", "hk-host-web-04", [UInt64(9), UInt64(3), UInt64(9)], "keep")


def _planned(access: PushedSsh) raises -> Plan:
    """The plan of `access`; the test fails when it is refused."""
    try:
        return plan(access)
    except e:
        raise Error("plan was refused: " + String(e))


def _refusal(access: PushedSsh) raises -> Refused:
    """Why `access` is refused; the test fails when it is not."""
    try:
        _ = plan(access)
    except e:
        return e.copy()
    raise Error("the record was not refused")


def _is_refused(access: PushedSsh, state: SshState, detail: String, what: String) raises:
    """Asserts `access` is refused with `state` and the field `detail`; `what` says which record it is."""
    var refused = _refusal(access)
    assert_true(refused == Refused(state, detail), msg=what + ": refused as " + String(refused))


def _with_user(user: String) -> PushedSsh:
    """The good record with another login user."""
    var record = _access()
    record.login_user = user.copy()
    return record^


def _with_principal(principal: String) -> PushedSsh:
    """The good record with another principal."""
    var record = _access()
    record.principal = principal.copy()
    return record^


def _with_keys(keys: List[String]) -> PushedSsh:
    """The good record with other CA public keys."""
    var record = _access()
    record.ca_public_keys = keys.copy()
    return record^


# Proves a good record is a plan with the key's comment dropped, the serials sorted and deduplicated, and passwords off only for
# `off`, and that a second CA key is kept. Catches a plan that keeps the comment (a second line's worth of data in a file sshd reads
# as root), keeps a duplicate or unsorted serial, turns passwords off for any other word, or drops a rotation's second key.
def test_a_good_record_is_a_plan() raises:
    var made = _planned(_access())
    assert_equal(made.ca_keys, [String(ED)])
    assert_equal(made.login_user, "root")
    assert_equal(made.principal, "hk-host-web-04")
    assert_equal(len(made.serials), 2)
    assert_equal(Int(made.serials[0]), 3)
    assert_equal(Int(made.serials[1]), 9)
    assert_false(made.passwords_off)
    var off = _access()
    off.password_auth = "off"
    assert_true(_planned(off).passwords_off)
    off.password_auth = "anything else"
    assert_false(_planned(off).passwords_off)
    var two = _access()
    two.ca_public_keys.append("ecdsa-sha2-nistp256 AAAAE2VjZHNh")
    assert_equal(len(_planned(two).ca_keys), 2)


# Proves a record that cannot be written safely is refused with the field named: no login user (its own state), a login user or
# principal outside the alphabet or of the wrong shape, and CA keys that are none, three, of another type, with an option or a
# character outside base64. Catches a record with a newline, a space, a slash or a leading dash let into a file, a login user of 33
# bytes, a principal without the `hk-host-` prefix, and a CA key line with an option or a second field let through.
def test_a_record_that_cannot_be_written_safely_is_refused_with_its_field() raises:
    var no_user = _with_user("")
    _is_refused(no_user, SshState.NO_LOGIN_USER, "login_user", "no login user")
    var users = [String("-root"), String("ro ot"), String("a/b"), String("root\nx"), String("u" * 33)]
    for user in users:
        _is_refused(_with_user(user), SshState.CONFIG_INVALID, "login_user", "login user " + user)
    var principals = [
        String(""),
        String("hk-host-"),
        String("root"),
        String("hk-host-a b"),
        String("hk-host-a\nb"),
        String("hk-host--x"),
        String("hk-host-../x"),
    ]
    for principal in principals:
        _is_refused(
            _with_principal(principal), SshState.CONFIG_INVALID, "principal", "principal " + principal
        )
    var no_keys = List[String]()
    _is_refused(_with_keys(no_keys), SshState.CONFIG_INVALID, "ca_public_keys", "no keys")
    _is_refused(_with_keys([String(ED), String(ED), String(ED)]), SshState.CONFIG_INVALID, "ca_public_keys", "three keys")
    _is_refused(_with_keys(["ssh-dss AAAA"]), SshState.CONFIG_INVALID, "ca_public_keys", "another type")
    _is_refused(_with_keys([String('command="x" ' + ED)]), SshState.CONFIG_INVALID, "ca_public_keys", "an option")
    _is_refused(_with_keys(["ssh-ed25519 AA;AA"]), SshState.CONFIG_INVALID, "ca_public_keys", "a character outside base64")
    _is_refused(_with_keys(["ssh-ed25519"]), SshState.CONFIG_INVALID, "ca_public_keys", "no key body")
    _is_refused(_with_keys([String("")]), SshState.CONFIG_INVALID, "ca_public_keys", "an empty key")


# Proves the drop-in is exactly the three trust keywords, with the password keywords added only when passwords are turned off, and
# no `Match` block; and the CA keys file is one key per line. Catches a drop-in with a `Match` block (which would scope the trust
# keywords to a condition), password keywords written when passwords are kept, and a CA keys file without its line feeds.
def test_the_drop_in_sets_the_three_trust_keywords_and_passwords_only_on_request() raises:
    var dir = scratch(test_tmpdir(), "ssh_files_render")
    var paths = SshPaths(config_dir=join(dir, "sshd_config.d"), own_dir=join(dir, "hostkeeper"))
    var own = paths.own_dir.copy()
    var keep = _text(render_drop_in(paths, False))
    assert_equal(
        keep,
        "# Written by hostkeeper (ssh-v1); the coordinator's record replaces it. Do not edit.\n"
        + "TrustedUserCAKeys "
        + own
        + "/user_ca.pub\n"
        + "AuthorizedPrincipalsFile "
        + own
        + "/principals.%u\n"
        + "RevokedKeys "
        + own
        + "/revoked\n",
    )
    var off = _text(render_drop_in(paths, True))
    assert_equal(off, keep + "PasswordAuthentication no\nKbdInteractiveAuthentication no\n")
    assert_false("Match" in off)
    assert_equal(_text(render_ca_keys(["a b", "c d"])), "a b\nc d\n")


# Proves where each file goes, the wire name of every state, and that the wanted files are the drop-in, the CA keys and the login
# user's principals file, with the revoked list only when one is given. Catches a file at the wrong path, a wanted list that holds
# the revoked list when none is given or drops it when one is, a principals file without its line feed, and a state with another
# wire name than the coordinator reads.
def test_the_wanted_files_and_the_names_of_the_states() raises:
    var paths = SshPaths.linux()
    assert_equal(paths.drop_in(), "/etc/ssh/sshd_config.d/10-hostkeeper.conf")
    assert_equal(paths.ca_keys(), "/etc/ssh/hostkeeper/user_ca.pub")
    assert_equal(paths.revoked(), "/etc/ssh/hostkeeper/revoked")
    assert_equal(paths.principals("root"), "/etc/ssh/hostkeeper/principals.root")
    assert_equal(paths.candidate(), "/etc/ssh/hostkeeper/candidate.conf")
    assert_equal(paths.principals_template(), "/etc/ssh/hostkeeper/principals.%u")

    var made = _planned(_access())
    var without = wanted(paths, made, Optional[List[UInt8]]())
    assert_equal(len(without.files), 3)
    assert_equal(without.files[0].path, paths.drop_in())
    assert_equal(without.files[1].path, paths.ca_keys())
    assert_equal(without.files[2].path, paths.principals("root"))
    assert_true(without.files[2].bytes == _bytes("hk-host-web-04\n"))
    var with_list = wanted(paths, made, Optional(_bytes("list")))
    assert_equal(len(with_list.files), 4)
    assert_equal(with_list.files[3].path, paths.revoked())
    assert_true(with_list.files[3].bytes == _bytes("list"))

    var states = List[SshState]()
    states.append(SshState.APPLIED)
    states.append(SshState.DISABLED)
    states.append(SshState.BLOCKED_BY_ALLOW_LIST)
    states.append(SshState.SSHD_MISSING)
    states.append(SshState.CONFIG_INVALID)
    states.append(SshState.RELOAD_FAILED)
    states.append(SshState.WOULD_LOCK_OUT)
    states.append(SshState.NO_LOGIN_USER)
    states.append(SshState.CERT_LOGIN_NOT_POSSIBLE)
    states.append(SshState.SHADOWED_BY_STOCK)
    states.append(SshState.UNSUPPORTED)
    var names = List[String]()
    for state in states:
        names.append(state.as_str())
    assert_equal(
        names,
        [
            "applied",
            "disabled",
            "blocked_by_allow_list",
            "sshd_missing",
            "config_invalid",
            "reload_failed",
            "would_lock_out",
            "no_login_user",
            "cert_login_not_possible",
            "shadowed_by_stock",
            "unsupported",
        ],
    )


# Proves the two states the Rust test's list of names leaves out are named `no_include` and `blocked_by_access_group`. Catches a
# wire name of either that differs from the one the coordinator's report schema holds.
def test_the_two_states_the_rust_test_leaves_out_have_their_wire_names() raises:
    assert_equal(SshState.NO_INCLUDE.as_str(), "no_include")
    assert_equal(SshState.BLOCKED_BY_ACCESS_GROUP.as_str(), "blocked_by_access_group")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
