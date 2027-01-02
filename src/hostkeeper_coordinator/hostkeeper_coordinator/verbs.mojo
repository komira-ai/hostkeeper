# =============================================================================
# verbs.mojo -- the offline verbs `ssh-ca init`, `ssh-ca sign`, `check-ca enrollment` and `check-ca ssh`: the program half.
# =============================================================================
#
# The port of the program half of crates/hostkeeper-coordinator/src/ssh_ca.rs (`run`, with the report printed as
# `backup::finish` prints it) and of crates/hostkeeper-coordinator/src/ca_check.rs. The two verbs of `ssh-ca` are the library
# functions of hostkeeper_coordinator_ssh.ssh_ca (`ssh_ca_init`, `ssh_ca_sign`); this module reads the flags' values, gives them
# the wall clock and the system's random bytes, and prints their report. `check-ca` reads, never writes, and prints fingerprints
# and file names only: no byte of a key is printed, in a report or in a refusal.
#
# A verb that finishes prints its report, one line each, on stdout and answers 0. A verb refused prints
# `hostkeeper-coordinator: <why>` on stderr and answers 1 (the Rust `backup::finish`).
#
# The functions the wrappers `ssh_ca` and `check_ca` call (`ssh_ca_init_verb`, `ssh_ca_sign_verb`, `check_enrollment`,
# `check_ssh`) are public and take plain values, so a test runs each with a random source and a clock of its own.
#
# Differences from the Rust, stated:
# - `check-ca enrollment` reads the key file with `hostkeeper_wire.secret.read_secret`, the rule of a secret file of this
#   repository's Mojo programs (a regular file of this user, mode exactly 0600 or 0400, no link followed), not the Rust `Ca::open`'s
#   `KeyNotPrivate` (any mode with no group or other bit). A key file that breaks the rule is refused as `--key-file: <why>`. A
#   missing certificate file is `<path> does not exist; make the CA first`, as the Rust `Missing`.
# - An operating-system error of a file that is not there is worded as `<why> (os error 2)`, Rust's `io::Error` text, for the
#   public key file; other operating-system errors are Mojo's words.
# - The SHA-256 of the certificate and the certificate's check (DER, the key's public key) are `hostkeeper_enrollment`'s
#   `Ca.load` and `CaBundle.sha256_hex`, which the coordinator's start uses too.
# =============================================================================

from clock import now_unix_ms
from crypto.zeroize import zeroize_list
from std.os import stat
from std.os.path import exists

from hostkeeper_coordinator_enrollment.random import OsRandom, RandomSource
from hostkeeper_coordinator_ssh.ssh_ca import SignArgs, SshCaError, ssh_ca_init, ssh_ca_sign
from hostkeeper_coordinator_ssh.ssh_cert import parse_secret, parse_user_key, secret_text
from hostkeeper_enrollment.issue import Ca
from hostkeeper_enrollment.key import CaFiles
from hostkeeper_enrollment.validity import SystemClock
from hostkeeper_wire.secret import read_secret

from hostkeeper_coordinator.flags import CheckCaCall, SshCaCall

comptime MAX_SECRET_BYTES: UInt64 = 16 * 1024
"""The most bytes of an SSH CA key file: two keys, with room (as `--ssh-ca-secret-file`)."""

comptime MAX_PUBLIC_BYTES: Int = 8 * 1024
"""The most bytes of a public key file."""

comptime MAX_ENROLLMENT_KEY_BYTES: UInt64 = 64 * 1024
"""The most bytes of the enrollment CA's key file (a PKCS#8 P-256 key is about 140)."""

comptime PROGRAM: StaticString = "hostkeeper-coordinator"
"""The name a refusal is printed under."""


struct CheckCaError(Copyable, Movable, Writable):
    """Why a copy is not the CA, or could not be checked: `text` is the Rust `Display`. Nothing was written."""

    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _print_report(lines: List[String], mut out: Some[Writer]):
    """Prints a report: each line and a newline."""
    for i in range(len(lines)):
        out.write(lines[i], "\n")


def _refuse(why: String, mut err: Some[Writer]) -> Int:
    """Prints `hostkeeper-coordinator: <why>` on the error stream and answers the exit 1 of a refused verb."""
    err.write(String(PROGRAM), ": ", why, "\n")
    return 1


# --- ssh-ca ------------------------------------------------------------------


def ssh_ca_init_verb[
    R: RandomSource
](out_dir: String, mut random: R, mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """`ssh-ca init --out <out_dir>`: the three lines of the key it made on `out` and 0, or why not on `err` and 1."""
    try:
        var lines = ssh_ca_init(out_dir, random)
        _print_report(lines, out)
        return 0
    except why:
        return _refuse(String(why), err)


def ssh_ca_sign_verb[
    R: RandomSource
](args: SignArgs, now: UInt64, mut random: R, mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """`ssh-ca sign`: the certificate line on `out` and 0, or why not on `err` and 1. `now` is the wall clock's second."""
    try:
        var lines = ssh_ca_sign(args, now, random)
        _print_report(lines, out)
        return 0
    except why:
        return _refuse(String(why), err)


def ssh_ca(call: SshCaCall, mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """Runs the verb of `call` (`init` or `sign`) with the system's random bytes and the wall clock, and answers its exit: the
    report on `out` and 0, or `hostkeeper-coordinator: <why>` on `err` and 1."""
    var random = OsRandom()
    if call.verb == "init":
        return ssh_ca_init_verb(call.out_dir.copy(), random, out, err)
    var now = UInt64(max(now_unix_ms(), 0)) // 1000
    var args = SignArgs(
        call.ca_key_file.copy(),
        call.public_key_file.copy(),
        call.host_id.copy(),
        call.operator.copy(),
        call.ttl_s,
    )
    return ssh_ca_sign_verb(args, now, random, out, err)


# --- check-ca ----------------------------------------------------------------


def _pin(text: String) raises CheckCaError -> String:
    """`text` as the daemon config reads `ca_sha256`: 64 hex digits of either case, lowercased."""
    var bytes = text.as_bytes()
    if len(bytes) != 64:
        raise CheckCaError(String("--ca-sha256: not a SHA-256 of 64 hex digits"))
    for i in range(64):
        var b = Int(bytes[i])
        var hex = (b >= 0x30 and b <= 0x39) or (b >= 0x41 and b <= 0x46) or (b >= 0x61 and b <= 0x66)
        if not hex:
            raise CheckCaError(String("--ca-sha256: not a SHA-256 of 64 hex digits"))
    return text.lower()


def _read_bytes(path: String) raises CheckCaError -> List[UInt8]:
    """The bytes of the file at `path`."""
    if not exists(path):
        raise CheckCaError(path + " does not exist; make the CA first")
    try:
        with open(path, "r") as file:
            return file.read_bytes()
    except e:
        raise CheckCaError(String("cannot use ") + path + ": " + String(e))


def check_enrollment(key_file: String, certificate_file: String, ca_sha256: String) raises CheckCaError -> List[String]:
    """`check-ca enrollment`: the key and the certificate load as one CA, as the coordinator's start loads them, and the
    certificate's SHA-256 is `ca_sha256`. Answers the three lines of the report.

    Raises `CheckCaError` in the Rust's order: the pin, the key file, the certificate file, the pair, then the pin against the
    certificate."""
    var pinned = _pin(ca_sha256)
    var key: List[UInt8]
    try:
        key = read_secret(key_file, "--key-file", MAX_ENROLLMENT_KEY_BYTES)
    except why:
        raise CheckCaError(String(why))
    if UInt64(len(key)) > MAX_ENROLLMENT_KEY_BYTES:
        raise CheckCaError(String("--key-file: larger than ") + String(MAX_ENROLLMENT_KEY_BYTES) + " bytes")
    var certificate = _read_bytes(certificate_file)
    var found: String
    try:
        # The clock is never read: `load` checks, it does not sign.
        var ca = Ca[SystemClock].load(CaFiles(key_file.copy(), certificate_file.copy()), key, certificate, SystemClock())
        found = ca.bundle().sha256_hex()
    except why:
        raise CheckCaError(String(why))
    if found != pinned:
        raise CheckCaError(
            String("the certificate's SHA-256 is ")
            + found
            + ", not the --ca-sha256 the daemons pin, "
            + pinned
        )
    var lines = List[String]()
    lines.append(String("the key ") + key_file + " is the key of the certificate " + certificate_file)
    lines.append(String("ca_sha256: ") + found)
    lines.append(String("the certificate is the one --ca-sha256 pins"))
    return lines^


def _trusted(path: String) raises CheckCaError -> List[String]:
    """The fingerprints of the public keys in the file at `path`; blank lines and `#` comments are skipped, as sshd skips them
    in `TrustedUserCAKeys`."""
    if not exists(path):
        raise CheckCaError(String("--public-file: ") + path + ": No such file or directory (os error 2)")
    var text = String()
    var failed = Optional[String]()
    var size = 0
    try:
        size = Int(stat(path).st_size)
        if size <= MAX_PUBLIC_BYTES:
            with open(path, "r") as file:
                text = file.read()
    except e:
        failed = Optional[String](String(e))
    if size > MAX_PUBLIC_BYTES:
        raise CheckCaError(String("--public-file: ") + path + ": too long for a public key file")
    if failed:
        raise CheckCaError(String("--public-file: ") + path + ": " + failed.take())
    var fingerprints = List[String]()
    var lines = text.split("\n")
    for index in range(len(lines)):
        var line = String(String(lines[index]).strip())
        if line.byte_length() == 0 or line.startswith("#"):
            continue
        try:
            fingerprints.append(parse_user_key(line).fingerprint.copy())
        except why:
            raise CheckCaError(String("--public-file: line ") + String(index + 1) + ": " + String(why))
    if len(fingerprints) == 0:
        raise CheckCaError(String("--public-file: holds no public key"))
    return fingerprints^


def check_ssh(key_file: String, public_file: String) raises CheckCaError -> List[String]:
    """`check-ca ssh`: every key of the key file (one, or two while a rotation runs) is a line of the public file. Answers the
    report: a fingerprint line per key, then the closing line.

    Raises `CheckCaError` in the Rust's order: the key file's rule, its size, its keys, the public file, the first key the hosts
    do not trust."""
    var secret: List[UInt8]
    try:
        secret = read_secret(key_file, "--key-file", MAX_SECRET_BYTES)
    except why:
        raise CheckCaError(String(why))
    if UInt64(len(secret)) > MAX_SECRET_BYTES:
        raise CheckCaError(String("--key-file: larger than ") + String(MAX_SECRET_BYTES) + " bytes")
    var prints = List[String]()
    try:
        var keys = parse_secret(secret_text(secret))
        for i in range(len(keys)):
            prints.append(keys[i].fingerprint())
    except why:
        zeroize_list(secret)
        raise CheckCaError(String("--key-file: ") + String(why))
    zeroize_list(secret)
    var trusted = _trusted(public_file)
    var lines = List[String]()
    for i in range(len(prints)):
        var known = False
        for j in range(len(trusted)):
            if trusted[j] == prints[i]:
                known = True
        if not known:
            raise CheckCaError(String("the key ") + prints[i] + " is not a line of --public-file")
        lines.append(String("fingerprint: ") + prints[i])
    lines.append(String("every key of ") + key_file + " is a line of " + public_file)
    return lines^


def check_enrollment_verb(
    key_file: String, certificate_file: String, ca_sha256: String, mut out: Some[Writer], mut err: Some[Writer]
) -> Int:
    """`check-ca enrollment`: the report on `out` and 0, or `hostkeeper-coordinator: <why>` on `err` and 1."""
    try:
        _print_report(check_enrollment(key_file, certificate_file, ca_sha256), out)
        return 0
    except why:
        return _refuse(String(why), err)


def check_ssh_verb(key_file: String, public_file: String, mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """`check-ca ssh`: the report on `out` and 0, or `hostkeeper-coordinator: <why>` on `err` and 1."""
    try:
        _print_report(check_ssh(key_file, public_file), out)
        return 0
    except why:
        return _refuse(String(why), err)


def check_ca(call: CheckCaCall, mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """Runs the verb of `call` (`enrollment` or `ssh`) and answers its exit: the report on `out` and 0, or
    `hostkeeper-coordinator: <why>` on `err` and 1."""
    if call.verb == "enrollment":
        return check_enrollment_verb(call.key_file, call.certificate_file, call.ca_sha256, out, err)
    return check_ssh_verb(call.key_file, call.public_file, out, err)
