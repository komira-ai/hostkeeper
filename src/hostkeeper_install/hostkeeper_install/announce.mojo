# =============================================================================
# announce.mojo -- which installers the daemon announces (packages.md section 5.4), decided once at its start from its
# platform and the host's `os-release`.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/announce.rs. No installer is announced by every host: `announce` gives none, and
# the daemon adds the native installer of the host's package database when the host may run it.
#
# A Linux host's family comes from `/etc/os-release`, or `/usr/lib/os-release` when that is missing or cannot be read, as
# `os-release(5)` orders them: its `ID`, then each token of `ID_LIKE` in order, and the first that names a family wins
# (`debian`, `ubuntu`: `Family.DEB`; `fedora`, `rhel`, `centos`, `amzn`, `suse`, `opensuse`: `Family.RPM`). An unknown `ID`, an
# empty file, both files missing, and a file with a malformed line (one with no `=`, or a value whose quote is not closed)
# give no family. A macOS host has no family and never reads `os-release`.
#
# Deviations from the Rust: the closure `announce_with` reads files through is the trait `OsReleaseReader`; `OS_RELEASE_FILES`
# is a value that has a length and is indexed (a `List[String]` cannot be a `comptime`); a file is read through Mojo's `open`,
# which follows a link as `File::open` does.
# =============================================================================

from hostkeeper_release.installer import Installer

from hostkeeper_install._sys import join
from hostkeeper_install._text import is_utf8, trim, utf8_lossy

comptime MAX_OS_RELEASE_BYTES: UInt64 = 64 * 1024
"""The most bytes of an `os-release` file read; a longer file is read as one that cannot be read, and the next file is tried."""


struct _ReleaseFiles(ImplicitlyCopyable, Movable, Sized):
    """The files `os-release(5)` names, in the order they are read, relative to the host's root."""

    def __init__(out self):
        pass

    def __len__(self) -> Int:
        return 2

    def __getitem__(self, at: Int) -> String:
        if at == 0:
            return "etc/os-release"
        return "usr/lib/os-release"


comptime OS_RELEASE_FILES = _ReleaseFiles()
"""The files `os-release(5)` names, in the order they are read, relative to the host's root: two of them."""


@fieldwise_init
struct Family(Equatable, ImplicitlyCopyable, Movable):
    """The package database a Linux host's distribution keeps, which decides the one native installer it may announce."""

    var _value: Int

    comptime DEB = Family(0)
    """Debian, Ubuntu and their derivatives: `dpkg`."""
    comptime RPM = Family(1)
    """RHEL, Fedora, Amazon Linux, SUSE and theirs: `rpm`."""

    def as_str(self) -> String:
        """The family's name: `deb` or `rpm`."""
        if self == Self.DEB:
            return "deb"
        return "rpm"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


def _of_token(token: String) -> Optional[Family]:
    """The family a token of `ID` or `ID_LIKE` names, if any."""
    if token == "debian" or token == "ubuntu":
        return Optional[Family](Family.DEB)
    if (
        token == "fedora"
        or token == "rhel"
        or token == "centos"
        or token == "amzn"
        or token == "suse"
        or token == "opensuse"
    ):
        return Optional[Family](Family.RPM)
    return None


struct Announcement(Copyable, Equatable, Movable):
    """What the daemon announces, decided at its start."""

    var installers: List[Installer]
    """The installers, in the order the heartbeat lists them."""
    var family: Optional[Family]
    """The host's family, `None` on macOS and on a Linux host whose `os-release` names none."""

    def __init__(out self):
        """What a daemon announces whose host's files were not read: no installer and no family."""
        self.installers = List[Installer]()
        self.family = None

    def __init__(out self, var installers: List[Installer], family: Optional[Family]):
        self.installers = installers^
        self.family = family.copy()

    def names(self) -> List[String]:
        """The names of the installers, as `HeartbeatRequest.installers` carries them."""
        var out = List[String]()
        for installer in self.installers:
            out.append(installer.as_str())
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.installers == other.installers and self.family == other.family

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct OsHost(Copyable, Movable):
    """The host the daemon decides for: whether it is a Mac, and the directory its files are read under (`/` on a host, a
    scratch directory in a test)."""

    var macos: Bool
    """Whether the host is macOS."""
    var root: String
    """The root the host's files are read under."""


trait OsReleaseReader(Copyable, Deinitable, Movable):
    """Reads one file `announce_with` asks for: its text, or nothing when it cannot be read."""

    def read(self, path: String) -> Optional[String]:
        ...


struct _BoundedReader(OsReleaseReader, Copyable, Movable):
    """The reader of a host: `read_bounded`."""

    def __init__(out self):
        pass

    def read(self, path: String) -> Optional[String]:
        return read_bounded(path)


def announce(host: OsHost) -> Announcement:
    """The announcement of `host`, reading its files with `read_bounded`."""
    return announce_with(host, _BoundedReader())


def announce_with[R: OsReleaseReader](host: OsHost, reader: R) -> Announcement:
    """The announcement of `host`, reading each file it needs through `reader`."""
    var found = Optional[Family]()
    if not host.macos:
        var text = _os_release(host.root, reader)
        if text:
            found = family(text.value())
    return Announcement(List[Installer](), found)


def _os_release[R: OsReleaseReader](root: String, reader: R) -> Optional[String]:
    """The text of the first `os-release` file under `root` that can be read."""
    for i in range(len(OS_RELEASE_FILES)):
        var text = reader.read(join(root, OS_RELEASE_FILES[i]))
        if text:
            return text^
    return None


def read_bounded(path: String) -> Optional[String]:
    """The text of `path` when it is a readable file of at most `MAX_OS_RELEASE_BYTES` bytes of UTF-8, following a link
    (`/etc/os-release` is often one to `/usr/lib/os-release`)."""
    var bytes: List[UInt8]
    try:
        with open(path, "r") as file:
            bytes = file.read_bytes(Int(MAX_OS_RELEASE_BYTES) + 1)
    except:
        return None
    if UInt64(len(bytes)) > MAX_OS_RELEASE_BYTES or not is_utf8(Span(bytes)):
        return None
    return Optional[String](String(unsafe_from_utf8=Span(bytes)))


def family(text: String) -> Optional[Family]:
    """The family `text`, an `os-release` file, names: its `ID`, then each token of `ID_LIKE`, the first that names one.
    `None` for a file with a malformed line."""
    var id = Optional[String]()
    var like = String()
    for raw in text.split("\n"):
        var line = trim(String(raw))
        if line.byte_length() == 0 or line.startswith("#"):
            continue
        var cut = line.find("=").or_else(-1)
        if cut < 0:
            return None
        var value = _unquote(String(line[byte = cut + 1 :]))
        if not value:
            return None
        var key = String(line[byte=:cut])
        if key == "ID":
            id = value.copy()
        elif key == "ID_LIKE":
            like = value.value().copy()
    if id:
        var named = _of_token(id.value())
        if named:
            return named
    for token in like.split():
        var named = _of_token(String(token))
        if named:
            return named
    return None


def _unquote(value: String) -> Optional[String]:
    """The value of an assignment, as a shell reads it: unquoted, or inside one pair of double or single quotes, a backslash in
    double quotes escaping the next character. `None` when a quote is not closed or text follows the closing one."""
    var bytes = value.as_bytes()
    var n = len(bytes)
    if n == 0 or (bytes[0] != UInt8(ord('"')) and bytes[0] != UInt8(ord("'"))):
        return Optional[String](value.copy())
    var quote = bytes[0]
    var out = List[UInt8]()
    var i = 1
    while i < n:
        var c = bytes[i]
        i += 1
        if c == quote:
            if i != n:
                return None
            return Optional[String](String(unsafe_from_utf8=Span(out)))
        if c == UInt8(ord("\\")) and quote == UInt8(ord('"')):
            if i == n:
                return None
            out.append(bytes[i])
            i += 1
        else:
            out.append(c)
    return None
