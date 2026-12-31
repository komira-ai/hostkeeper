# =============================================================================
# repository_credential.mojo -- the credential file of a private repository.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/repository_credential.rs (docs/design/hostgroups.md, section 6.6): the one line
# the coordinator sends a private repository's origin as the `Authorization` header (`Bearer <token>`, `Basic <base64>`), so any
# scheme an origin takes works.
#
# `read_credential` judges the file each time it is called, and `Repositories.Put` and every read of the origin call it, so a
# rotated file needs no restart. The file is a regular file the coordinator's own user owns, with mode `0600` or `0400`, not
# followed if it is a link and not opened if it is a FIFO (`read_secret` of hostkeeper_wire, the rule the operator token file is
# held to); it is 1 to `MAX_BYTES` bytes: one line of printable ASCII, with a final newline allowed. An error names the rule it
# breaks, never the path or a byte of the content.
# =============================================================================

from hostkeeper_wire.secret import SecretError, read_secret

comptime MAX_BYTES: UInt64 = 4096
"""The most bytes the file may hold."""

comptime FLAG: StaticString = "credential_file"
"""What names the file in an error: not its path."""


struct CredentialError(Copyable, Equatable, Movable, Writable):
    """Why a credential file is unusable."""

    comptime FILE: UInt8 = 0
    """The file cannot be opened or read, or is not a regular file of the coordinator's user with mode `0600` or `0400`:
    `secret` says which."""
    comptime LINE: UInt8 = 1
    """The file is empty, longer than `MAX_BYTES`, or not one line of printable ASCII."""

    var kind: UInt8
    var secret: Optional[SecretError]

    def __init__(out self, kind: UInt8, var secret: Optional[SecretError]):
        self.kind = kind
        self.secret = secret^

    @staticmethod
    def file(var why: SecretError) -> Self:
        """The file broke the rule of a secret file, or could not be read."""
        return Self(Self.FILE, Optional[SecretError](why^))

    @staticmethod
    def line() -> Self:
        """The file is no line of 1 to 4096 printable ASCII characters."""
        return Self(Self.LINE, Optional[SecretError]())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.secret == other.secret

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FILE:
            writer.write(self.secret.value())
        else:
            writer.write("the credential file must hold one line of 1 to 4096 printable ASCII characters")


def read_credential(path: String) raises CredentialError -> String:
    """The line of the credential file at `path`, without its final newline. Raises `CredentialError`."""
    var bytes: List[UInt8]
    try:
        bytes = read_secret(path, String(FLAG), MAX_BYTES)
    except why:
        raise CredentialError.file(why^)
    var end = len(bytes)
    if end > 0 and bytes[end - 1] == 10:
        end -= 1
    var fits = end > 0 and UInt64(len(bytes)) <= MAX_BYTES
    var line = String()
    for i in range(end):
        var b = Int(bytes[i])
        if b < 0x20 or b >= 0x7F:
            fits = False
            break
        line += chr(b)
    if not fits:
        raise CredentialError.line()
    return line^
