# =============================================================================
# test_config_ssh.mojo -- the SSH flags' values and the start's use of them (config_ssh).
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/config_ssh_tests.rs, each under its Rust name:
# - the_ssh_flags_are_off_by_default_and_have_the_designs_defaults
# - signing_is_made_from_the_files_and_flags
# - signing_refuses_what_is_wrong_with_a_file_or_a_flag_at_start
# - an_account_name_is_a_plain_one
# - the_public_key_and_password_flags_are_required_with_the_ca_and_carried_to_the_signing: the carrying to the signing; the
#   `requires` of the flags are the flag parser's (step H14).
# - a_public_key_file_that_is_not_the_control_planes_key_stops_the_start
# - the_tunnel_flags_have_defaults_and_ranges_and_need_the_ca: the defaults and the ranges (`check_ranges`); the `requires` is H14's.
# Not ported: the_ssh_flags_require_each_other_and_the_ttl_has_bounds (clap's `requires`, and the parser: step H14; the ttl's range is
# held by the test of the ranges here), the_limits_of_the_tunnels_are_the_flags_values, attach_gives_the_coordinator_its_tunnels_exactly_when_it_signs
# and the_drain_of_a_stop_waits_for_tunnels_while_serving_goes_on (the tunnels and the serve loop: the tunnel step).
# Differences: the error of a file that others can read is the file rule's text (`hostkeeper_wire.secret`), held by kind.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_ssh.config_ssh import (
    SigningKey,
    SshFlags,
    SshStartError,
    account,
    kind_text,
    ssh_signing,
)
from hostkeeper_coordinator_ssh.ssh_cert import generate, parse_secret
from hostkeeper_coordinator_ssh.ssh_ledger_memory import MemoryLedger
from hostkeeper_coordinator_ssh.ssh_sign import PasswordAuth, Signing
from hostkeeper_coordinator_ssh.ssh_testing import ECDSA_KEY, ED25519_KEY, TestRandom, scratch, write_bytes, write_file
from hostkeeper_coordinator_ssh.ssh_ledger_any import AnyLedger

comptime OPERATORS: StaticString = '[[operator]]\nname = "alice"\nclasses = ["fleet"]\n'


def _key_file(seed: Int) raises -> String:
    var random = TestRandom.constant(UInt8(seed))
    return generate("t", random).pem.copy()


def _secret(dir: String, name: String, text: String) raises -> String:
    var path = dir + "/" + name
    write_file(path, text, 0o600)
    return path^


def _start(flags: SshFlags) raises SshStartError -> Optional[Signing[AnyLedger, TestRandom]]:
    return ssh_signing(flags, Optional[AnyLedger](AnyLedger(MemoryLedger(1))), TestRandom.counting(1))


def _made(flags: SshFlags) raises -> Signing[AnyLedger, TestRandom]:
    var got = _start(flags)
    return got.take()


def _refused(flags: SshFlags) raises -> SshStartError:
    try:
        _ = _start(flags)
    except why:
        return why^
    raise Error("the signing was made")


def _flags(ca: String, operators: String) -> SshFlags:
    var flags = SshFlags()
    flags.ssh_ca_secret_file = Optional[String](ca.copy())
    flags.ssh_operators_file = Optional[String](operators.copy())
    return flags^


# Proves: the SSH flags are off by default, and each has the design's default: the signing key `current`, an hour, `root` on Linux,
# and no login user for the Macs; with none given the signing is none.
# Catches: a default that turns the feature on, or a default that is not the design's.
def test_the_ssh_flags_are_off_by_default_and_have_the_designs_defaults() raises:
    var flags = SshFlags()
    assert_true(not flags.ssh_ca_secret_file)
    assert_true(flags.ssh_signing_key == SigningKey.CURRENT)
    assert_equal(flags.ssh_cert_ttl_s, 3600)
    assert_equal(flags.ssh_login_user_linux, "root")
    assert_equal(flags.ssh_login_user_macos, "")
    assert_true(flags.ssh_password_auth == PasswordAuth.KEEP)
    assert_true(not flags.ssh_cp_ca_public_file)
    assert_equal(len(flags.ssh_control_plane_host), 0)
    assert_true(not _start(flags))
    assert_equal(String(SigningKey.CURRENT), "current")
    assert_equal(String(SigningKey.NEXT), "next")


# Proves: the tunnel flags and the certificate's ttl have the defaults and the ranges of the design, and a value outside its range is
# refused with clap's words naming the flag.
# Catches: a default or a bound that moved, and a value out of its range that is taken.
def test_the_tunnel_flags_have_defaults_and_ranges_and_need_the_ca() raises:
    var flags = SshFlags()
    assert_true(not flags.check_ranges())
    var ranges = SshFlags.ranges()
    assert_equal(len(ranges), 9)
    assert_equal(ranges[0].flag, "--ssh-cert-ttl-s")
    assert_equal(ranges[0].low, 60)
    assert_equal(ranges[0].high, 28_800)
    var values: List[UInt64] = [3600, 120, 900, 28_800, 5, 16, 4, 10, 600]
    for n in range(len(ranges)):
        var low = SshFlags()
        var high = SshFlags()
        var over = SshFlags()
        var under = SshFlags()
        _set(low, n, ranges[n].low)
        _set(high, n, ranges[n].high)
        _set(over, n, ranges[n].high + 1)
        assert_true(not low.check_ranges(), ranges[n].flag)
        assert_true(not high.check_ranges(), ranges[n].flag)
        assert_true(over.check_ranges(), ranges[n].flag)
        var name = String(ranges[n].flag[byte=2:]).upper().replace("-", "_")
        assert_equal(
            over.check_ranges().value(),
            "invalid value '"
            + String(ranges[n].high + 1)
            + "' for '"
            + ranges[n].flag
            + " <"
            + name
            + ">': "
            + String(ranges[n].high + 1)
            + " is not in "
            + String(ranges[n].low)
            + "..="
            + String(ranges[n].high),
        )
        if ranges[n].low > 0:
            _set(under, n, ranges[n].low - 1)
            assert_true(under.check_ranges(), ranges[n].flag)
        assert_true(values[n] >= ranges[n].low and values[n] <= ranges[n].high)


def _set(mut flags: SshFlags, n: Int, value: UInt64):
    if n == 0:
        flags.ssh_cert_ttl_s = value
    elif n == 1:
        flags.ssh_live_s = value
    elif n == 2:
        flags.ssh_idle_s = value
    elif n == 3:
        flags.ssh_max_session_s = value
    elif n == 4:
        flags.ssh_dial_timeout_s = value
    elif n == 5:
        flags.ssh_max_tunnels = value
    elif n == 6:
        flags.ssh_max_tunnels_per_operator = value
    elif n == 7:
        flags.ssh_revoke_poll_s = value
    else:
        flags.ssh_drain_s = value


# Proves: the signing is made from the files and the flags: the fleet's two keys in order, `next` as the signing key, the control
# plane's key, its hosts, the ttl, the login users and the operators file's path; with the defaults it signs with the first key and
# holds no control-plane key.
# Catches: a flag read and dropped, two flags swapped, and a rotation that signs with the wrong key.
def test_signing_is_made_from_the_files_and_flags() raises:
    var dir = scratch("config_signing")
    var one = _key_file(1)
    var two = _key_file(2)
    var both = _secret(dir, "both", one + two)
    var cp = _secret(dir, "cp", _key_file(3))
    var operators = _secret(dir, "operators.toml", String(OPERATORS))
    var flags = _flags(both, operators)
    flags.ssh_cp_ca_secret_file = Optional[String](cp.copy())
    flags.ssh_control_plane_host.append("nuc")
    flags.ssh_control_plane_host.append("nuc-2")
    flags.ssh_control_plane_host.append("nuc")
    flags.ssh_signing_key = SigningKey.NEXT
    flags.ssh_cert_ttl_s = 900
    flags.ssh_login_user_linux = "ops"
    flags.ssh_login_user_macos = "admin"
    var made = _made(flags)
    assert_equal(len(made.fleet), 2)
    assert_equal(made.signing, 1)
    assert_true(Bool(made.control_plane))
    assert_equal(len(made.control_plane_hosts), 2)
    assert_equal(made.control_plane_hosts[0], "nuc")
    assert_equal(made.control_plane_hosts[1], "nuc-2")
    assert_equal(made.ttl_secs, 900)
    assert_equal(made.login_linux, "ops")
    assert_equal(made.login_macos, "admin")
    assert_equal(made.operators, operators)
    assert_equal(made.fleet[0].public_line(), parse_secret(one)[0].public_line())
    var plain = _made(_flags(both, operators))
    assert_equal(plain.signing, 0)
    assert_true(not plain.control_plane)
    assert_true(plain.write_text().startswith("Signing"))


# Proves: `ssh_signing` refuses at start, naming the flag: a CA secret file that others can read, or is not keys, `next` with one key,
# a control-plane secret of two keys, a control-plane host that is not a host id, a login user that is not an account name, and an
# operators file that does not parse.
# Catches: a coordinator that starts and then cannot sign, or signs with a key it read from a file anyone could read.
def test_signing_refuses_what_is_wrong_with_a_file_or_a_flag_at_start() raises:
    var dir = scratch("config_refused")
    var one = _secret(dir, "one", _key_file(1))
    var two = _secret(dir, "two", _key_file(1) + _key_file(2))
    var operators = _secret(dir, "operators.toml", String(OPERATORS))
    var junk = _secret(dir, "junk", "not keys")
    var broken = _secret(dir, "broken.toml", "not [ toml")
    var open = dir + "/open"
    write_file(open, _key_file(1), 0o644)
    assert_equal(_refused(_flags(open, operators)).kind, SshStartError.SECRET)
    var on_junk = _refused(_flags(junk, operators))
    assert_equal(on_junk.kind, SshStartError.KEY)
    assert_equal(on_junk.text, "--ssh-ca-secret-file: not an unencrypted Ed25519 OpenSSH private key")
    var not_text = dir + "/not_text"
    write_bytes(not_text, [UInt8(0xFF), UInt8(0xFE), UInt8(0x0A)], 0o600)
    var on_bytes = _refused(_flags(not_text, operators))
    assert_equal(on_bytes.kind, SshStartError.KEY)
    assert_equal(on_bytes.text, "--ssh-ca-secret-file: not an unencrypted Ed25519 OpenSSH private key")
    var flags = _flags(one, operators)
    flags.ssh_signing_key = SigningKey.NEXT
    assert_equal(_refused(flags).kind, SshStartError.NO_NEXT_KEY)
    assert_equal(_refused(flags).text, "--ssh-signing-key next: --ssh-ca-secret-file holds one key")
    flags = _flags(one, operators)
    flags.ssh_cp_ca_secret_file = Optional[String](two.copy())
    assert_equal(_refused(flags).kind, SshStartError.CONTROL_PLANE_KEYS)
    assert_equal(_refused(flags).text, "--ssh-cp-ca-secret-file holds 2 keys: the control-plane CA has one")
    flags = _flags(one, operators)
    flags.ssh_control_plane_host.append("Nuc")
    assert_equal(_refused(flags).kind, SshStartError.HOST_ID)
    assert_equal(
        _refused(flags).text,
        '--ssh-control-plane-host "Nuc": not a host id (1 to 63 of a-z, 0-9 and -, not starting or ending with -)',
    )
    flags = _flags(one, operators)
    flags.ssh_login_user_linux = ""
    assert_equal(_refused(flags).text, "--ssh-login-user-linux: not an account name")
    flags = _flags(one, operators)
    flags.ssh_login_user_macos = "-x"
    assert_equal(_refused(flags).text, "--ssh-login-user-macos: not an account name")
    flags = _flags(one, operators)
    flags.ssh_login_user_linux = "a b"
    assert_equal(_refused(flags).kind, SshStartError.LOGIN_USER)
    var on_broken = _refused(_flags(one, broken))
    assert_equal(on_broken.kind, SshStartError.OPERATORS)
    assert_true(on_broken.text.startswith("--ssh-operators-file: the operators file does not parse"))


# Proves: an account name is 1 to 32 bytes of letters, digits, `_`, `-` and `.` that does not start with `-`.
# Catches: a login user with a space or a leading dash that reaches a command line.
def test_an_account_name_is_a_plain_one() raises:
    var good: List[String] = ["root", "admin", "ops_1", "a.b-c", String("a") * 32]
    for i in range(len(good)):
        assert_true(account(good[i]), good[i])
    var bad: List[String] = ["", "-x", "a b", "a/b", "a;b", String("a") * 33]
    for i in range(len(bad)):
        assert_true(not account(bad[i]), bad[i])


# Proves: the reason a control-plane public file is not read is said with the words of Rust's `io::ErrorKind` for the three kinds a file
# gives and a generic word for the others; a start error prints as its text.
# Catches: a start error whose text differs from the Rust's, which an owner's runbook quotes.
def test_a_start_error_and_the_kind_of_an_unread_file_say_what_the_rust_says() raises:
    assert_equal(kind_text("No such file or directory"), "entity not found")
    assert_equal(kind_text("Permission denied (os error 13)"), "permission denied")
    assert_equal(kind_text("Is a directory"), "is a directory")
    assert_equal(kind_text("Input/output error"), "uncategorized error")
    assert_equal(String(SshStartError(SshStartError.CP_PUBLIC_UNREAD, "x: cannot be read")), "x: cannot be read")


def _public_of(seed: Int) raises -> String:
    return parse_secret(_key_file(seed))[0].public_line()


# Proves: the signing carries `--ssh-cp-ca-public-file` and `--ssh-password-auth`: the public key as `ssh-ed25519 <base64>` without
# its comment or the file's line end, and the policy; the same key as the private half the coordinator holds is accepted.
# Catches: a flag that is read and not carried to the heartbeat, a comment sent to hosts as part of the CA's key, and a policy word
# the daemon does not know.
def test_the_public_key_and_password_flags_are_carried_to_the_signing() raises:
    var dir = scratch("config_public")
    var ca = _secret(dir, "ca", _key_file(1))
    var operators = _secret(dir, "operators.toml", String(OPERATORS))
    assert_equal(PasswordAuth.KEEP.as_str(), "keep")
    assert_equal(PasswordAuth.OFF.as_str(), "off")
    var public = _public_of(3)
    var file = _secret(dir, "cp.pub", public + " cp-ca\n")
    var flags = _flags(ca, operators)
    flags.ssh_cp_ca_public_file = Optional[String](file.copy())
    flags.ssh_password_auth = PasswordAuth.OFF
    var made = _made(flags)
    assert_equal(made.control_plane_public.value(), public)
    assert_true(not made.control_plane)
    assert_true(made.password_auth == PasswordAuth.OFF)
    var plain = _made(_flags(ca, operators))
    assert_true(not plain.control_plane_public)
    assert_true(plain.password_auth == PasswordAuth.KEEP)
    var cp = _secret(dir, "cp", _key_file(3))
    flags.ssh_cp_ca_secret_file = Optional[String](cp.copy())
    var both = _made(flags)
    assert_equal(both.control_plane_public.value(), public)
    assert_true(Bool(both.control_plane))


# Proves: a public key file that cannot be read, is not one `ssh-ed25519` line (empty, text, two lines, an ECDSA key, a private key,
# over 4 KiB) or names another key than the control-plane private key the coordinator holds, stops the start with the flag named and
# exactly this text.
# Catches: a start that goes on with no control-plane key and so reverts those hosts, or trusts a key the owner did not mean, and an
# error that prints the file's content.
def test_a_public_key_file_that_is_not_the_control_planes_key_stops_the_start() raises:
    var dir = scratch("config_public_refused")
    var ca = _secret(dir, "ca", _key_file(1))
    var operators = _secret(dir, "operators.toml", String(OPERATORS))
    var path = dir + "/cp.pub"
    var flags = _flags(ca, operators)
    flags.ssh_cp_ca_public_file = Optional[String](path.copy())
    var not_one = "--ssh-cp-ca-public-file: not one ssh-ed25519 public key line"
    var missing = _refused(flags)
    assert_equal(missing.kind, SshStartError.CP_PUBLIC_UNREAD)
    assert_equal(missing.text, "--ssh-cp-ca-public-file: cannot be read (entity not found)")
    var texts = List[String]()
    texts.append("")
    texts.append("not a key")
    texts.append(String(ED25519_KEY) + "\n" + String(ED25519_KEY) + "\n")
    texts.append(String(ECDSA_KEY))
    texts.append(_key_file(3))
    texts.append(String(ED25519_KEY) + " " + String("c") * 5000)
    for i in range(len(texts)):
        write_file(path, texts[i], 0o644)
        var error = _refused(flags)
        assert_equal(error.kind, SshStartError.CP_PUBLIC_KEY)
        assert_equal(error.text, not_one)
    write_file(path, _public_of(4), 0o644)
    flags.ssh_cp_ca_secret_file = Optional[String](_secret(dir, "cp", _key_file(3)))
    var mismatch = _refused(flags)
    assert_equal(mismatch.kind, SshStartError.CP_PUBLIC_MISMATCH)
    assert_equal(mismatch.text, "--ssh-cp-ca-public-file is not the public half of --ssh-cp-ca-secret-file")
    var directory = SshFlags()
    directory = _flags(ca, operators)
    directory.ssh_cp_ca_public_file = Optional[String](dir.copy())
    assert_equal(_refused(directory).text, "--ssh-cp-ca-public-file: cannot be read (is a directory)")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
