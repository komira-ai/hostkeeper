# =============================================================================
# ssh_ca.mojo -- the owner's offline verbs `ssh-ca init` and `ssh-ca sign`, as library functions.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_ca.rs (docs/design/ssh-through-coordinator.md, section 5). `init` makes the SSH
# user CA's private key file: a new Ed25519 key in the file `ssh-keygen` reads, in a directory at mode 0700, never replacing a key
# that is there. `sign` signs a certificate with a CA key file the owner holds, off the coordinator: for a host the coordinator is
# not there to reach, or when the coordinator is down. Its serial is random from a range above 2^62 (`OFFLINE_SERIALS`) so it cannot
# be a serial of the ledger's sequence, and the certificate is not recorded anywhere. The private key is never printed.
#
# The program that reads the flags and prints the report is step H14's: each verb is a function over the values the flags give, and
# answers the lines the report prints.
#
# Differences from the Rust code:
# - `SshCaError` is a kind and the text the Rust `Display` gives (`text`); an operating-system error's words are Mojo's, not Rust's
#   `io::Error` text, and the tests pin what this port says.
# - The random source is a trait value passed to each verb (`RandomSource`); `sign` draws 8 bytes for the serial and then the
#   certificate's 32 byte nonce, as the Rust does.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, mkdirat, openat
from libc.fd_write_all import write_all_fd
from libc.posix_io import fsync_path
from crypto.zeroize import zeroize_list
from std.os import stat
from std.os.path import exists

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.caller import TokenName
from hostkeeper_enrollment.names import HostId
from hostkeeper_wire.secret import SecretError, read_secret

from hostkeeper_coordinator_ssh.ssh_cert import CaKey, Generated, Parsed, Spec, generate, parse_secret, parse_user_key, secret_text
from hostkeeper_coordinator_ssh.ssh_sign import principal

comptime MAX_SECRET_BYTES: UInt64 = 16 * 1024
"""The most bytes of a CA key file `sign` reads."""

comptime MAX_PUBLIC_BYTES: Int = 8 * 1024
"""The most bytes of a public key file `sign` reads."""

comptime MAX_TTL_SECS: UInt64 = 28_800
"""The longest validity of an offline certificate, in seconds."""

comptime MIN_TTL_SECS: UInt64 = 60
comptime DEFAULT_TTL_SECS: UInt64 = 3600

comptime KEY_FILE: StaticString = "ssh_user_ca"
"""The name of the CA's private key file in the directory `init` makes."""

comptime COMMENT: StaticString = "hostkeeper-ssh-user-ca"
comptime OFFLINE_SERIALS: UInt64 = 1 << 62
"""The first serial of the range the offline certificates draw from."""


struct SshCaError(Copyable, Equatable, Movable, Writable):
    """Why `init` or `sign` did not do what it was asked: `text` is what the program prints."""

    var kind: UInt8
    var text: String

    comptime WRITE: UInt8 = 0
    """A path could not be made or written: `<path>: <why>`."""
    comptime SECRET: UInt8 = 1
    """The CA key file breaks the file rule or cannot be read: the text names the flag."""
    comptime READ: UInt8 = 2
    """The public key file could not be read: `<path>: <why>`."""
    comptime CA_KEY: UInt8 = 3
    comptime PUBLIC_KEY: UInt8 = 4
    comptime HOST_ID: UInt8 = 5
    comptime OPERATOR: UInt8 = 6
    comptime RANDOM: UInt8 = 7

    def __init__(out self, kind: UInt8, var text: String):
        self.kind = kind
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct SignArgs(Copyable, Movable):
    """The values of `ssh-ca sign`'s flags."""

    var ca_key_file: String
    var public_key_file: String
    var host_id: String
    var operator: String
    var ttl_s: UInt64
    """Seconds, `MIN_TTL_SECS` to `MAX_TTL_SECS`: the flag parser holds the range."""

    def __init__(
        out self,
        var ca_key_file: String,
        var public_key_file: String,
        var host_id: String,
        var operator: String,
        ttl_s: UInt64,
    ):
        self.ca_key_file = ca_key_file^
        self.public_key_file = public_key_file^
        self.host_id = host_id^
        self.operator = operator^
        self.ttl_s = ttl_s


def _join(dir: String, name: String) -> String:
    if dir.endswith("/"):
        return dir + name
    return dir + "/" + name


def _make_dirs(path: String) raises SshCaError:
    """Makes `path` and the directories above it that are missing, each at mode 0700 (less the umask): `create_dir_all`."""
    if exists(path):
        return
    var cut = -1
    var bytes = path.as_bytes()
    var end = len(bytes)
    while end > 1 and bytes[end - 1] == 0x2F:
        end -= 1
    for i in range(end - 1, 0, -1):
        if bytes[i] == 0x2F:
            cut = i
            break
    if cut > 0:
        _make_dirs(String(path[byte=:cut]))
    try:
        _ = mkdirat(at_cwd(), path, 0o700)
    except e:
        raise SshCaError(SshCaError.WRITE, path + ": " + String(e))


def ssh_ca_init[R: RandomSource](out_dir: String, mut random: R) raises SshCaError -> List[String]:
    """Makes the directory `out_dir` (mode 0700, with the ones above it that are missing) and in it the CA's private key file
    `ssh_user_ca` (mode 0600, created new: a key that is there is never replaced). Answers the three lines to print: where the key
    was written, its public line and its fingerprint; never the private key.

    Raises `SshCaError`: `WRITE` naming the path, or `RANDOM` when the system gave no bytes."""
    _make_dirs(out_dir)
    var made: Generated
    try:
        made = generate(String(COMMENT), random)
    except:
        raise SshCaError(SshCaError.RANDOM, String("the system gave no random bytes"))
    var path = _join(out_dir, String(KEY_FILE))
    try:
        var fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, 0o600)
        var bytes = List[UInt8](made.pem.as_bytes())
        _ = write_all_fd(fd.raw(), Span(bytes), "write " + path)
        _ = fd^
        fsync_path(path)
    except e:
        raise SshCaError(SshCaError.WRITE, path + ": " + String(e))
    var lines = List[String]()
    lines.append(String("wrote the private key ") + path)
    lines.append(String("public key: ") + made.key.public_line() + " " + String(COMMENT))
    lines.append(String("fingerprint: ") + made.key.fingerprint())
    return lines^


def _read_public(path: String) raises SshCaError -> String:
    """The text of the public key file at `path`: at most `MAX_PUBLIC_BYTES`."""
    var size = 0
    var text = String()
    var failed = Optional[String]()
    if not exists(path):
        raise SshCaError(SshCaError.READ, path + ": No such file or directory (os error 2)")
    try:
        size = Int(stat(path).st_size)
        if size <= MAX_PUBLIC_BYTES:
            with open(path, "r") as file:
                text = file.read()
    except e:
        failed = Optional[String](String(e))
    if size > MAX_PUBLIC_BYTES:
        raise SshCaError(SshCaError.READ, path + ": too long for a public key")
    if failed:
        raise SshCaError(SshCaError.READ, path + ": " + failed.take())
    return text^


def ssh_ca_sign[
    R: RandomSource
](args: SignArgs, now: UInt64, mut random: R) raises SshCaError -> List[String]:
    """Signs a certificate with the CA key file `args.ca_key_file` (its first key) for the public key in `args.public_key_file`, for
    the host `args.host_id`, valid from a minute before `now` for `args.ttl_s` seconds. Answers the one line to print: the certificate.

    Raises `SshCaError` in the Rust's order: `SECRET` (the file rule), `CA_KEY`, `HOST_ID`, `OPERATOR`, `READ` or `PUBLIC_KEY`, and
    `RANDOM` when either draw gave no bytes."""
    var secret: List[UInt8]
    try:
        secret = read_secret(args.ca_key_file, "--ca-key-file", MAX_SECRET_BYTES)
    except why:
        raise SshCaError(SshCaError.SECRET, String(why))
    var keys: List[CaKey]
    try:
        keys = parse_secret(secret_text(secret))
    except why:
        zeroize_list(secret)
        raise SshCaError(SshCaError.CA_KEY, String("--ca-key-file: ") + String(why))
    zeroize_list(secret)
    try:
        _ = HostId.parse(args.host_id)
    except:
        raise SshCaError(SshCaError.HOST_ID, String("--host-id: ") + String(HostId.GRAMMAR))
    try:
        _ = TokenName.parse(args.operator)
    except:
        raise SshCaError(SshCaError.OPERATOR, String("--operator: not a token name"))
    var public = _read_public(args.public_key_file)
    var parsed: Parsed
    try:
        parsed = parse_user_key(String(public.strip()))
    except why:
        raise SshCaError(SshCaError.PUBLIC_KEY, String("--public-key-file: ") + String(why))
    var draw = List[UInt8](length=8, fill=0)
    if not random.fill(draw):
        raise SshCaError(SshCaError.RANDOM, String("the system gave no random bytes"))
    var drawn = UInt64(0)
    for i in range(8):
        drawn = (drawn << 8) | UInt64(draw[i])
    var serial = OFFLINE_SERIALS | (drawn >> 2)
    var expires = now + args.ttl_s
    if expires < now:
        expires = UInt64.max
    var key_id = args.operator + "/" + String(serial)
    var valid_after = UInt64(0)
    if now > 60:
        valid_after = now - 60
    var valid_before = expires
    if valid_before < UInt64.max:
        valid_before += 1
    var spec = Spec(parsed.key.copy(), serial, key_id^, principal(args.host_id), valid_after, valid_before)
    var certificate: String
    try:
        certificate = keys[0].sign_user(spec, random)
    except:
        raise SshCaError(SshCaError.RANDOM, String("the system gave no random bytes"))
    var lines = List[String]()
    lines.append(certificate^)
    return lines^
