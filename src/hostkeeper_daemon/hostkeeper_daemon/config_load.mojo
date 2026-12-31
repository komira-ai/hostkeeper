# =============================================================================
# config_load.mojo -- reading the daemon config from a file the host trusts.
# =============================================================================
#
# The port of crates/hostkeeper-config/src/trust.rs (`read_trusted`, `judge`) and of
# `DaemonConfig::load` (daemon.rs). The file is opened without following a link or
# waiting on a pipe (`O_NOFOLLOW | O_NONBLOCK`), and the checks are made on the open
# file, so the file that is checked is the file that is read: a regular file, owned by
# the trusted uid, not writable by the group or others.
#
# Deviations from the Rust: `hostkeeper_config` has no `load`, so it is built here from
# the parts it does have (`DaemonConfig.parse`). The error is this module's own
# `ConfigLoadError` (Rust `ConfigError::Untrusted` / `Unreadable` / the parse errors),
# never a `StartError`: `start.load_config` turns its text into one, so this module and
# `start_error` stay leaves. `check_dir` (a directory check) is not needed by this step.
# =============================================================================

from hostkeeper_config.daemon import ConfigError, DaemonConfig

from hostkeeper_steps._sys import IoError, fstat_fd, open_nofollow, read_some
from hostkeeper_steps._text import is_utf8

from libc.path_calls import FileKind

comptime _CHUNK: Int = 65536
"""How many bytes one read of the config takes."""


struct ConfigLoadError(Copyable, Equatable, Movable, Writable):
    """Why the daemon config could not be loaded: the file is not trusted, it is not UTF-8 text, or its text is refused."""

    comptime UNTRUSTED: Int = 0
    """The file is not one the host trusts (`ConfigError::Untrusted`)."""
    comptime NOT_UTF8: Int = 1
    """The file is not UTF-8 text (`ConfigError::Unreadable`)."""
    comptime CONFIG: Int = 2
    """The text is refused by `DaemonConfig.parse`."""

    var kind: Int
    """Which failure this is."""
    var why: String
    """For `UNTRUSTED`: what is wrong with the file (the `TrustError` text)."""
    var config: ConfigError
    """For `CONFIG`: the refusal (for the other kinds a placeholder that is never printed)."""

    def __init__(out self, kind: Int, why: String, config: ConfigError):
        self.kind = kind
        self.why = why.copy()
        self.config = config

    @staticmethod
    def untrusted(why: String) -> Self:
        """The file is not trusted, for `why`."""
        return Self(Self.UNTRUSTED, why, ConfigError.invalid(String(), String()))

    @staticmethod
    def not_utf8() -> Self:
        """The file is not UTF-8 text."""
        return Self(Self.NOT_UTF8, String(), ConfigError.invalid(String(), String()))

    @staticmethod
    def refused(config: ConfigError) -> Self:
        """The text of the file is refused."""
        return Self(Self.CONFIG, String(), config)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Display text of the Rust `ConfigError`."""
        if self.kind == Self.UNTRUSTED:
            writer.write("the daemon config is not a file the host trusts: ", self.why)
        elif self.kind == Self.NOT_UTF8:
            writer.write("the daemon config is not UTF-8 text")
        else:
            writer.write(self.config)


def _octal(value: Int) -> String:
    """`value` in octal, as Rust's `{:o}` writes it."""
    if value == 0:
        return String("0")
    var digits = String()
    var rest = value
    while rest > 0:
        var prefixed = String(chr(48 + rest % 8)) + digits
        digits = prefixed^
        rest = rest // 8
    return digits


def _judged(path: String, trusted_uid: UInt32, mut bytes: List[UInt8]) raises IoError -> String:
    """Opens `path`, judges the open file and, when it is trusted, reads it into `bytes`. The answer is why the file is not
    trusted, empty when it is."""
    var fd = open_nofollow(path, True)
    var meta = fstat_fd(fd)
    if meta.kind != FileKind.REGULAR:
        return "not a regular file"
    if meta.uid != trusted_uid:
        return "owned by uid " + String(meta.uid) + ", not the trusted uid " + String(trusted_uid)
    if meta.mode & 0o022 != 0:
        return "mode " + _octal(meta.mode & 0o7777) + " lets the group or others write it"
    var chunk = List[UInt8]()
    while True:
        var n = read_some(fd, chunk, _CHUNK)
        if n == 0:
            break
        bytes.extend(Span(chunk))
    return String()


def read_trusted(path: String, trusted_uid: UInt32) raises ConfigLoadError -> List[UInt8]:
    """The bytes of the regular file `path`, which `trusted_uid` owns and only its owner can write. It is opened without
    following a link or waiting on a pipe, and the checks are made on the open file. An open or read failure is `UNTRUSTED`
    with the `IoError` text."""
    var bytes = List[UInt8]()
    var why = String()
    try:
        why = _judged(path, trusted_uid, bytes)
    except e:
        raise ConfigLoadError.untrusted(String(e))
    if why.byte_length() > 0:
        raise ConfigLoadError.untrusted(why)
    return bytes^


def load_daemon_config(path: String, trusted_uid: UInt32) raises ConfigLoadError -> DaemonConfig:
    """Reads the config at `path`: a regular file, not a link, owned by `trusted_uid` (root, 0, on a host) and not writable by the
    group or others, checked on the open file; then `DaemonConfig.parse`."""
    var bytes = read_trusted(path, trusted_uid)
    if not is_utf8(Span(bytes)):
        raise ConfigLoadError.not_utf8()
    var text = String(unsafe_from_utf8=Span(bytes))
    try:
        return DaemonConfig.parse(text)
    except refusal:
        raise ConfigLoadError.refused(refusal)
