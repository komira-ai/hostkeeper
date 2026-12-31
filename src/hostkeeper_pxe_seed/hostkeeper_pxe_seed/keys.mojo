# =============================================================================
# keys.mojo -- the file of `--ssh-authorized-keys`: the SSH public keys of the
# installed system's operator account.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/src/keys.rs. One key per line, in the
# `authorized_keys` form `<type> <base64 blob> [comment]`; blank lines and lines
# starting with `#` are skipped. A line of a private key (a PEM or OpenSSH
# `PRIVATE KEY` block, or a PuTTY key file) refuses the whole file. A refusal
# names the line by number and never holds the line's text, so a private key
# given by mistake is not repeated into a log.
#
# Each line is read by `hostkeeper_wire.operator_keys.public_key`, the rule of
# the operator keys a coordinator sends.
# =============================================================================

from hostkeeper_pxe_seed._text import lines, trim
from hostkeeper_wire.operator_keys import KEY_TYPES as _wire_key_types
from hostkeeper_wire.operator_keys import KeyLineError, public_key


def KEY_TYPES() -> List[String]:
    """The key types accepted: the rule of the operator keys a coordinator sends (`hostkeeper_wire.operator_keys`),
    which reads each line of this file too."""
    return _wire_key_types()


struct KeysError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the file of SSH public keys was refused. Each line number counts from 1."""

    comptime PRIVATE_KEY: Int = 0
    """A line of a private key (`line`)."""
    comptime NOT_A_PUBLIC_KEY: Int = 1
    """A line that is not `<type> <base64> [comment]` with a known key type (`line`)."""
    comptime BLOB: Int = 2
    """A line whose blob is not base64 of its key type (`line`)."""
    comptime COMMENT: Int = 3
    """A line whose comment is not printable ASCII (`line`)."""
    comptime EMPTY: Int = 4
    """The file holds no public key."""

    var kind: Int
    """Which refusal this is."""
    var line: Int
    """The line, from 1; 0 for `EMPTY`."""

    def __init__(out self, kind: Int, line: Int):
        self.kind = kind
        self.line = line

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.line == other.line

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.PRIVATE_KEY:
            writer.write(
                "the SSH keys file holds a private key at line ", self.line, "; it must hold public keys only"
            )
        elif self.kind == Self.NOT_A_PUBLIC_KEY:
            writer.write(
                "the SSH keys file's line ", self.line, " is not <type> <base64> [comment] with a known key type"
            )
        elif self.kind == Self.BLOB:
            writer.write(
                "the SSH keys file's line ", self.line, " has a key blob that is not base64 of its key type"
            )
        elif self.kind == Self.COMMENT:
            writer.write("the SSH keys file's line ", self.line, " has a comment that is not printable ASCII")
        else:
            writer.write("the SSH keys file holds no public key")


def _is_private(line: String) -> Bool:
    """Whether `line` belongs to a private key: the armour line of a PEM or OpenSSH private key, or the header of a
    PuTTY key file."""
    return line.find("PRIVATE KEY").or_else(-1) >= 0 or line.startswith("PuTTY-User-Key-File-")


struct AuthorizedKeys(Copyable, Equatable, Movable):
    """The public keys of the file, in its order, each as `<type> <blob>` or `<type> <blob> <comment>` with single
    spaces."""

    var _keys: List[String]

    def __init__(out self, *, _checked: List[String]):
        """For `parse` alone, with the keys of a file that keeps the rules."""
        self._keys = _checked.copy()

    @staticmethod
    def parse(text: String) raises KeysError -> AuthorizedKeys:
        """The keys of `text`, refused as `KeysError` says."""
        var rows = lines(text)
        # A private key anywhere refuses the file before any other line is judged.
        for index in range(len(rows)):
            if _is_private(rows[index]):
                raise KeysError(KeysError.PRIVATE_KEY, index + 1)
        var keys = List[String]()
        for index in range(len(rows)):
            var line_text = trim(rows[index])
            if line_text.byte_length() == 0 or line_text.startswith("#"):
                continue
            try:
                keys.append(public_key(line_text))
            except why:
                if why.kind == KeyLineError.NOT_A_PUBLIC_KEY:
                    raise KeysError(KeysError.NOT_A_PUBLIC_KEY, index + 1)
                if why.kind == KeyLineError.BLOB:
                    raise KeysError(KeysError.BLOB, index + 1)
                raise KeysError(KeysError.COMMENT, index + 1)
        if len(keys) == 0:
            raise KeysError(KeysError.EMPTY, 0)
        return AuthorizedKeys(_checked=keys)

    def keys(self) -> List[String]:
        """The keys, in the file's order."""
        return self._keys.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._keys == other._keys

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
