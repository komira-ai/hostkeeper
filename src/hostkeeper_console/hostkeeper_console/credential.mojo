# =============================================================================
# credential.mojo -- the one BMC credential (`--console-bmc-credential-file`, decision D5 of the console broker's design): the
# user and password every BMC shares, which the coordinator holds and no operator sees.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/credential.rs. The file is `user` and `password`, both strings, and a secret file:
# a regular file of the coordinator's user, mode 0600 or 0400, not followed through a link (the wire package's `read_secret`).
# `user` is 1 to 16 bytes and `password` 1 to 20 bytes, the most IPMI 2.0 takes, of printable ASCII (a space is allowed in the
# password only). No error and no printed value holds either of them or any text of the file.
#
# Differences from the Rust: a `BmcCredential` is `Movable` and not `Copyable`, as the Rust one is not `Clone`; a value that
# two owners must hold (the coordinator's state and a call's `Invocation`) is held in an `ArcPointer`, so the one read from the
# file is the one copy. It has no `Equatable`, as in Rust. Writing it (`String(credential)`, `repr`) prints the redacted text.
# =============================================================================

from toml import TomlKind, parse_toml

from hostkeeper_wire.secret import SecretError, read_secret

from hostkeeper_console.read_error import ReadError, checked

comptime FLAG: StaticString = "--console-bmc-credential-file"
"""The flag that names the file, which error texts name instead of its path."""

comptime MAX_FILE_BYTES: UInt64 = 4096
"""The longest file read."""

comptime _MAX_USER_BYTES = 16
comptime _MAX_PASSWORD_BYTES = 20


struct CredentialError(Copyable, Equatable, Movable, Writable):
    """Why the file is refused. The text names the flag and the rule, never the path or any of the file's text."""

    comptime SECRET = 0
    """The file breaks the secret file rule, or could not be read (`secret` says why)."""
    comptime READ = 1
    """The file is over its cap or not UTF-8 (`read_error` says why)."""
    comptime PARSE = 2
    """The text is not TOML of exactly `user` and `password`, both strings. The parser's own text is not kept: it quotes the file."""
    comptime USER = 3
    """The user is not 1 to 16 bytes of printable ASCII with no space."""
    comptime PASSWORD = 4
    """The password is not 1 to 20 bytes of printable ASCII."""

    var kind: Int
    var text: String
    """The whole message."""
    var secret: Optional[SecretError]
    """For `SECRET`, the reason."""
    var read_error: Optional[ReadError]
    """For `READ`, the reason."""

    def __init__(
        out self,
        kind: Int,
        text: String,
        secret: Optional[SecretError] = Optional[SecretError](),
        read_error: Optional[ReadError] = Optional[ReadError](),
    ):
        self.kind = kind
        self.text = text.copy()
        self.secret = secret.copy()
        self.read_error = read_error.copy()

    @staticmethod
    def of_secret(error: SecretError) -> Self:
        return Self(Self.SECRET, String(error), Optional[SecretError](error.copy()))

    @staticmethod
    def of_read(error: ReadError) -> Self:
        return Self(Self.READ, String(error), Optional[SecretError](), Optional[ReadError](error.copy()))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.text != other.text:
            return False
        if Bool(self.secret) != Bool(other.secret) or Bool(self.read_error) != Bool(other.read_error):
            return False
        if self.secret and self.secret.value() != other.secret.value():
            return False
        if self.read_error and self.read_error.value() != other.read_error.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _parse_error() -> CredentialError:
    return CredentialError(
        CredentialError.PARSE, String(FLAG, ": it is not TOML of exactly user and password")
    )


def printable(text: String, max: Int, space: Bool) -> Bool:
    """Whether `text` is 1 to `max` bytes of printable ASCII, a space among them only when `space`."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > max:
        return False
    for i in range(len(bytes)):
        var c = bytes[i]
        if not ((c > 32 and c < 127) or (space and c == 32)):
            return False
    return True


struct BmcCredential(Movable, Writable):
    """The BMC user and password. Printed, it shows neither; it is not copied and not compared, so the one held is the one copy."""

    var _user: String
    var _password: String

    def __init__(out self, *, _checked_user: String, _checked_password: String):
        """For `parse` alone."""
        self._user = _checked_user.copy()
        self._password = _checked_password.copy()

    @staticmethod
    def parse(text: String) raises CredentialError -> Self:
        """The credential of the file's text `text`: refused when the text is not the file's TOML, or the user or the password
        breaks its rule."""
        var user = String()
        var password = String()
        var shaped = False
        try:
            var document = parse_toml(text.as_bytes())
            if document.kind() == TomlKind.TABLE and len(document) == 2:
                if document.has("user") and document.has("password"):
                    ref found_user = document.get("user")
                    ref found_password = document.get("password")
                    if found_user.kind() == TomlKind.STRING and found_password.kind() == TomlKind.STRING:
                        user = found_user.as_string()
                        password = found_password.as_string()
                        shaped = True
        except:
            shaped = False
        if not shaped:
            raise _parse_error()
        if not printable(user, _MAX_USER_BYTES, False):
            raise CredentialError(
                CredentialError.USER,
                String(FLAG, ": user must be 1 to 16 bytes of printable ASCII with no space"),
            )
        if not printable(password, _MAX_PASSWORD_BYTES, True):
            raise CredentialError(
                CredentialError.PASSWORD, String(FLAG, ": password must be 1 to 20 bytes of printable ASCII")
            )
        return Self(_checked_user=user, _checked_password=password)

    @staticmethod
    def read(path: String) raises CredentialError -> Self:
        """The credential of the secret file at `path`: refused when the file breaks the secret file rule or cannot be read, is
        over `MAX_FILE_BYTES` or not UTF-8, or its text is refused as `parse` refuses it."""
        var bytes: List[UInt8]
        try:
            bytes = read_secret(path, String(FLAG), MAX_FILE_BYTES)
        except e:
            raise CredentialError.of_secret(e)
        var text: String
        try:
            text = checked(bytes, String(FLAG), MAX_FILE_BYTES)
        except e:
            raise CredentialError.of_read(e)
        return Self.parse(text)

    def user(self) -> String:
        """The BMC user."""
        return self._user.copy()

    def password(self) -> String:
        """The BMC password, for the environment of the BMC tool's process and nothing else."""
        return self._password.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("BmcCredential { user: <redacted>, password: <redacted> }")

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("BmcCredential { user: <redacted>, password: <redacted> }")
