# =============================================================================
# config_ssh.mojo -- the SSH flags' values, their defaults and ranges, and the start that builds the signing from them.
# =============================================================================
#
# The port of the flags and of `signing` of crates/hostkeeper-coordinator/src/config_ssh.rs (docs/design/ssh-through-coordinator.md,
# section 5). `SshFlags` is the value the flags give, with the defaults and ranges of the Rust's `clap` attributes; the parser that
# reads them off a command line is step H14's. `ssh_signing` is the start: it reads the CA secrets, checks the control-plane public
# file, the host ids, the login users and the operators file, and answers the signing, or the first thing that is wrong, with the
# words of the Rust's `SshStartError`.
#
# Not here: the tunnel flags' `limits`, `attach` and `drained` of the Rust file (they build the tunnels and wait for them to drain:
# they belong to the tunnel and to the serve loop, and are ported with them).
#
# Differences from the Rust code:
# - `SshStartError` is a kind and the text the Rust `Display` gives. The `io::ErrorKind` of an unreadable control-plane public file is
#   said as Rust's `Display` says it for the three kinds a file gives here (`entity not found`, `permission denied`,
#   `is a directory`), and `uncategorized error` for any other.
# - The flags' `requires` relations (the CA secret file needs the operators file and the database; every other SSH flag needs the CA
#   secret file) are the flag parser's, with its messages; `SshFlags.check_ranges` gives the ranges' message as clap words it.
# - `ssh_signing` takes the ledger and the random source to hold; a coordinator with no ledger (no database) gets none.
# =============================================================================

from log import ArgStr, Field, info
from std.os.path import exists, isdir

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_config import debug_str
from hostkeeper_enrollment.names import HostId
from hostkeeper_wire.secret import read_secret

from hostkeeper_coordinator_ssh.ssh_cert import CaKey, Parsed, UserKey, parse_secret, parse_user_key, secret_text
from hostkeeper_coordinator_ssh.ssh_ledger import Ledger
from hostkeeper_coordinator_ssh.ssh_operators import Operators
from hostkeeper_coordinator_ssh.ssh_sign import PasswordAuth, Signing

comptime MAX_SECRET_BYTES: UInt64 = 16 * 1024
"""The most bytes of a CA secret file."""

comptime MAX_PUBLIC_BYTES: Int = 4096
"""The most bytes of the control-plane public key file."""

comptime SSHD_PORT: UInt16 = 22
"""The port the tunnels dial on a host."""


struct SigningKey(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which key of the fleet CA signs: `current`, the first in the file (the default), or `next`, the second, during a rotation."""

    var _kind: Int

    comptime CURRENT = SigningKey(0)
    comptime NEXT = SigningKey(1)

    def __init__(out self, kind: Int):
        self._kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write("next" if self == SigningKey.NEXT else "current")


struct Range(Copyable, Movable):
    """The range a flag's value is in, both ends included."""

    var flag: String
    var low: UInt64
    var high: UInt64

    def __init__(out self, var flag: String, low: UInt64, high: UInt64):
        self.flag = flag^
        self.low = low
        self.high = high


struct SshFlags(Copyable, Movable):
    """The values of the SSH flags of `serve`, with the defaults of the Rust: an unset path is none, an unset number its default."""

    var ssh_ca_secret_file: Optional[String]
    var ssh_operators_file: Optional[String]
    var ssh_cp_ca_secret_file: Optional[String]
    var ssh_cp_ca_public_file: Optional[String]
    var ssh_control_plane_host: List[String]
    var ssh_signing_key: SigningKey
    var ssh_cert_ttl_s: UInt64
    var ssh_login_user_linux: String
    var ssh_login_user_macos: String
    var ssh_password_auth: PasswordAuth
    var ssh_live_s: UInt64
    var ssh_idle_s: UInt64
    var ssh_max_session_s: UInt64
    var ssh_dial_timeout_s: UInt64
    var ssh_max_tunnels: UInt64
    var ssh_max_tunnels_per_operator: UInt64
    var ssh_revoke_poll_s: UInt64
    var ssh_drain_s: UInt64

    def __init__(out self):
        """The flags as a command line with none of them gives them."""
        self.ssh_ca_secret_file = Optional[String]()
        self.ssh_operators_file = Optional[String]()
        self.ssh_cp_ca_secret_file = Optional[String]()
        self.ssh_cp_ca_public_file = Optional[String]()
        self.ssh_control_plane_host = List[String]()
        self.ssh_signing_key = SigningKey.CURRENT
        self.ssh_cert_ttl_s = 3600
        self.ssh_login_user_linux = String("root")
        self.ssh_login_user_macos = String()
        self.ssh_password_auth = PasswordAuth.KEEP
        self.ssh_live_s = 120
        self.ssh_idle_s = 900
        self.ssh_max_session_s = 28_800
        self.ssh_dial_timeout_s = 5
        self.ssh_max_tunnels = 16
        self.ssh_max_tunnels_per_operator = 4
        self.ssh_revoke_poll_s = 10
        self.ssh_drain_s = 600

    @staticmethod
    def ranges() -> List[Range]:
        """The flags that take a number, each with the range it is held to, in the order of the flags."""
        var out = List[Range]()
        out.append(Range(String("--ssh-cert-ttl-s"), 60, 28_800))
        out.append(Range(String("--ssh-live-s"), 10, 3600))
        out.append(Range(String("--ssh-idle-s"), 10, 86_400))
        out.append(Range(String("--ssh-max-session-s"), 60, 86_400))
        out.append(Range(String("--ssh-dial-timeout-s"), 1, 60))
        out.append(Range(String("--ssh-max-tunnels"), 1, 1024))
        out.append(Range(String("--ssh-max-tunnels-per-operator"), 1, 64))
        out.append(Range(String("--ssh-revoke-poll-s"), 1, 300))
        out.append(Range(String("--ssh-drain-s"), 0, 3600))
        return out^

    def _value_of(self, flag: String) -> UInt64:
        if flag == "--ssh-cert-ttl-s":
            return self.ssh_cert_ttl_s
        if flag == "--ssh-live-s":
            return self.ssh_live_s
        if flag == "--ssh-idle-s":
            return self.ssh_idle_s
        if flag == "--ssh-max-session-s":
            return self.ssh_max_session_s
        if flag == "--ssh-dial-timeout-s":
            return self.ssh_dial_timeout_s
        if flag == "--ssh-max-tunnels":
            return self.ssh_max_tunnels
        if flag == "--ssh-max-tunnels-per-operator":
            return self.ssh_max_tunnels_per_operator
        if flag == "--ssh-revoke-poll-s":
            return self.ssh_revoke_poll_s
        return self.ssh_drain_s

    def check_ranges(self) -> Optional[String]:
        """The first flag whose value is outside its range, as clap words it (`invalid value '59' for '--ssh-cert-ttl-s
        <SSH_CERT_TTL_S>': 59 is not in 60..=28800`); none when every value is in its range."""
        var all = Self.ranges()
        for i in range(len(all)):
            var value = self._value_of(all[i].flag)
            if value < all[i].low or value > all[i].high:
                var name = String(all[i].flag[byte=2:]).upper().replace("-", "_")
                return Optional[String](
                    String("invalid value '")
                    + String(value)
                    + "' for '"
                    + all[i].flag
                    + " <"
                    + name
                    + ">': "
                    + String(value)
                    + " is not in "
                    + String(all[i].low)
                    + "..="
                    + String(all[i].high)
                )
        return Optional[String]()


struct SshStartError(Copyable, Equatable, Movable, Writable):
    """Why the SSH signing did not start: `text` is what the program prints."""

    var kind: UInt8
    var text: String

    comptime SECRET: UInt8 = 0
    """A secret file breaks the file rule or cannot be read (the text names its flag)."""
    comptime KEY: UInt8 = 1
    comptime CONTROL_PLANE_KEYS: UInt8 = 2
    comptime NO_NEXT_KEY: UInt8 = 3
    comptime CP_PUBLIC_UNREAD: UInt8 = 4
    comptime CP_PUBLIC_KEY: UInt8 = 5
    comptime CP_PUBLIC_MISMATCH: UInt8 = 6
    comptime HOST_ID: UInt8 = 7
    comptime OPERATORS: UInt8 = 8
    comptime LOGIN_USER: UInt8 = 9

    def __init__(out self, kind: UInt8, var text: String):
        self.kind = kind
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def account(name: String) -> Bool:
    """Whether `name` is an account name: 1 to 32 bytes of ASCII letters, digits, `_`, `-` and `.`, not starting with `-`."""
    var bytes = name.as_bytes()
    if len(bytes) < 1 or len(bytes) > 32 or bytes[0] == 0x2D:
        return False
    for i in range(len(bytes)):
        var b = bytes[i]
        var alnum = (b >= 0x30 and b <= 0x39) or (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A)
        if not (alnum or b == 0x5F or b == 0x2D or b == 0x2E):
            return False
    return True


def keys_of(path: String, flag: String) raises SshStartError -> List[CaKey]:
    """The keys of the CA secret file `path` (`flag` names it in an error): one or two."""
    var text: List[UInt8]
    try:
        text = read_secret(path, flag, MAX_SECRET_BYTES)
    except why:
        raise SshStartError(SshStartError.SECRET, String(why))
    try:
        return parse_secret(secret_text(text))
    except why:
        raise SshStartError(SshStartError.KEY, flag + ": " + String(why))


def kind_text(why: String) -> String:
    """Rust's `io::ErrorKind` words for an error of opening or reading a file."""
    if "No such file" in why:
        return String("entity not found")
    if "Permission denied" in why:
        return String("permission denied")
    if "Is a directory" in why:
        return String("is a directory")
    return String("uncategorized error")


def public_line_of(path: String) raises SshStartError -> String:
    """The public key line of the control-plane CA's public file `path`: one `ssh-ed25519` line of at most 4096 bytes, the comment
    dropped (`ssh-ed25519 <blob>`)."""
    var text = String()
    var failed = Optional[String]()
    if not exists(path):
        failed = Optional[String]("No such file or directory")
    elif isdir(path):
        failed = Optional[String]("Is a directory")
    else:
        try:
            with open(path, "r") as file:
                text = file.read()
        except e:
            failed = Optional[String](String(e))
    if failed:
        raise SshStartError(
            SshStartError.CP_PUBLIC_UNREAD,
            String("--ssh-cp-ca-public-file: cannot be read (") + kind_text(failed.value()) + ")",
        )
    var not_one = String("--ssh-cp-ca-public-file: not one ssh-ed25519 public key line")
    if len(text.as_bytes()) > MAX_PUBLIC_BYTES:
        raise SshStartError(SshStartError.CP_PUBLIC_KEY, not_one.copy())
    var line = String(text.strip())
    var parsed: Parsed
    try:
        parsed = parse_user_key(line)
    except:
        raise SshStartError(SshStartError.CP_PUBLIC_KEY, not_one.copy())
    if parsed.key.kind != UserKey.ED25519:
        raise SshStartError(SshStartError.CP_PUBLIC_KEY, not_one.copy())
    # `parse_user_key` read a type and a blob, so the second field is there.
    var fields = line.split()
    return String("ssh-ed25519 ") + String(fields[1])


def ssh_signing[
    L: Ledger, R: RandomSource
](flags: SshFlags, var ledger: Optional[L], var random: R) raises SshStartError -> Optional[Signing[L, R]]:
    """The signing the flags ask for, held with `ledger` and `random`; none unless the CA secret file, the operators file and the
    ledger (the database) are all there. Checks, in this order: the fleet keys, `--ssh-signing-key next` against the number of keys,
    the control-plane secret (exactly one key), its public file and that the two are one key, each `--ssh-control-plane-host`, the
    two login users, and the operators file (which must parse; it is read again at every call).

    Raises `SshStartError` with the Rust's words."""
    if not flags.ssh_ca_secret_file or not flags.ssh_operators_file or not ledger:
        return Optional[Signing[L, R]]()
    var fleet = keys_of(flags.ssh_ca_secret_file.value(), "--ssh-ca-secret-file")
    var index = 0
    if flags.ssh_signing_key == SigningKey.NEXT:
        if len(fleet) < 2:
            raise SshStartError(
                SshStartError.NO_NEXT_KEY, String("--ssh-signing-key next: --ssh-ca-secret-file holds one key")
            )
        index = 1
    var control_plane = Optional[CaKey]()
    if flags.ssh_cp_ca_secret_file:
        var keys = keys_of(flags.ssh_cp_ca_secret_file.value(), "--ssh-cp-ca-secret-file")
        if len(keys) != 1:
            raise SshStartError(
                SshStartError.CONTROL_PLANE_KEYS,
                String("--ssh-cp-ca-secret-file holds ") + String(len(keys)) + " keys: the control-plane CA has one",
            )
        control_plane = Optional[CaKey](keys.pop())
    var control_plane_public = Optional[String]()
    if flags.ssh_cp_ca_public_file:
        control_plane_public = Optional[String](public_line_of(flags.ssh_cp_ca_public_file.value()))
    if control_plane_public and control_plane:
        if control_plane_public.value() != control_plane.value().public_line():
            raise SshStartError(
                SshStartError.CP_PUBLIC_MISMATCH,
                String("--ssh-cp-ca-public-file is not the public half of --ssh-cp-ca-secret-file"),
            )
    var control_plane_hosts = List[String]()
    for i in range(len(flags.ssh_control_plane_host)):
        var host = flags.ssh_control_plane_host[i].copy()
        var normalized: String
        try:
            normalized = HostId.parse(host).as_str()
        except:
            raise SshStartError(
                SshStartError.HOST_ID,
                String("--ssh-control-plane-host ") + debug_str(host) + ": not a host id (" + String(HostId.GRAMMAR) + ")",
            )
        var seen = False
        for j in range(len(control_plane_hosts)):
            if control_plane_hosts[j] == normalized:
                seen = True
        if not seen:
            control_plane_hosts.append(normalized^)
    if not account(flags.ssh_login_user_linux):
        raise SshStartError(SshStartError.LOGIN_USER, String("--ssh-login-user-linux: not an account name"))
    if flags.ssh_login_user_macos.byte_length() > 0 and not account(flags.ssh_login_user_macos):
        raise SshStartError(SshStartError.LOGIN_USER, String("--ssh-login-user-macos: not an account name"))
    # A file that does not parse is refused now; the same file is read again at every call.
    try:
        _ = Operators.read(flags.ssh_operators_file.value())
    except why:
        raise SshStartError(SshStartError.OPERATORS, String("--ssh-operators-file: ") + String(why))
    for i in range(len(fleet)):
        info["an SSH user CA key of the fleet is loaded", "hostkeeper_coordinator_ssh"](
            Field("fingerprint", ArgStr(fleet[i].fingerprint()))
        )
    return Optional[Signing[L, R]](
        Signing[L, R](
            fleet^,
            index,
            control_plane^,
            control_plane_public^,
            flags.ssh_password_auth,
            control_plane_hosts^,
            flags.ssh_operators_file.value(),
            flags.ssh_cert_ttl_s,
            flags.ssh_login_user_linux.copy(),
            flags.ssh_login_user_macos.copy(),
            ledger.take(),
            random^,
        )
    )
