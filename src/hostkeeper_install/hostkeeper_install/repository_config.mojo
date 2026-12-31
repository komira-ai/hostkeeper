# =============================================================================
# repository_config.mojo -- the host's repository configuration (packages-repositories.md section 3.1):
# `/etc/hostkeeper/repositories/`, one `<name>.sources` file per repository entry, a deb822 stanza, and the keyrings those
# stanzas name.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/config.rs. The daemon reads it at start and refuses to start on any
# defect (rule S2: configuration is files); a missing or empty directory is no repository, and such a host never
# announces a repository installer.
#
# A stanza is exactly `Types: deb`, one `URIs:` of `https://` or `file:/`, one `Suites:`, at least one `Components:`, and
# `Signed-By:` the absolute path of a keyring in the same directory. The keyring is read too, once, without following a
# link: it is at most `MAX_KEYRING_BYTES`, and it is what apt reads at that name: a keyring named `.asc` is an armored one
# (it begins `ARMOR_HEADER`), any other a binary OpenPGP keyring (its first byte an OpenPGP packet header); an empty one,
# or one of the other kind, is refused. Every key that would turn off apt's checks (`Trusted`, `Allow-Insecure`,
# `Allow-Weak`, `Allow-Downgrade-To-Insecure`, `Check-Valid-Until: no`) is refused, and so is any key not named here: an
# entry is the trust root of every package installed from it.
#
# Deviations from the Rust: `FileFault`, `Rule` and `RepositoriesError` are structs with a `kind`, a static constructor per
# variant and the Rust `Display` as their text (`String(...)`), equal by value; `KEYS` and `WEAKENING` are functions; a
# path is a `String`; the `BTreeMap<PathBuf, Vec<u8>>` of `Loaded.keyrings` is a `List[KeyringFile]` in the order of the
# paths, and `Repositories` keeps its entries in the order of their names; the operating system's words are those of
# `IoError`. A name in the directory that is not UTF-8 is refused as unreadable (komira's `list_dir` raises) where Rust lists
# it as a stray file.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat

from hostkeeper_config import debug_str
from hostkeeper_release import REPOSITORIES_DIR as _REPOSITORIES_DIR, is_repository_name
from hostkeeper_steps._sys import IoError

from hostkeeper_install._path import file_name, insert_sorted, parent_is
from hostkeeper_install._sys import fstat_fd, join, list_names, lstat, open_nofollow, read_up_to
from hostkeeper_install._text import ascii_lower, is_utf8, is_white_space, lines, trim

comptime REPOSITORIES_DIR = _REPOSITORIES_DIR
"""Where a host keeps its repository entries."""

comptime SOURCES_SUFFIX = ".sources"
"""The suffix of an entry's file; the stem is the entry's name."""

comptime MAX_SOURCES_BYTES: Int = 16 * 1024
"""The most bytes of a `.sources` file read; a longer file is refused."""

comptime MAX_KEYRING_BYTES: Int = 1024 * 1024
"""The most bytes of a keyring read: 1 MiB. A repository's keyring is some KiB; a larger file is a mistake, refused rather
than read."""

comptime ARMOR_HEADER = "-----BEGIN PGP PUBLIC KEY BLOCK-----"
"""The first line of an armored OpenPGP public key, as a keyring named `.asc` begins."""

comptime ARMORED_SUFFIX = ".asc"
"""The suffix of a keyring apt reads as armor; apt reads any other keyring as binary."""


def KEYS() -> List[String]:
    """The keys a stanza may hold, lower-cased (deb822 keys are read without regard to case)."""
    var out = List[String]()
    out.append("types")
    out.append("uris")
    out.append("suites")
    out.append("components")
    out.append("signed-by")
    out.append("check-valid-until")
    return out^


def WEAKENING() -> List[String]:
    """The keys that turn off a check of apt's, refused whatever their value."""
    var out = List[String]()
    out.append("trusted")
    out.append("allow-insecure")
    out.append("allow-weak")
    out.append("allow-downgrade-to-insecure")
    return out^


def _has(items: List[String], item: String) -> Bool:
    for other in items:
        if other == item:
            return True
    return False


struct Repository(Copyable, Equatable, Movable):
    """One repository entry."""

    var name: String
    """The entry's name: its file's stem."""
    var uri: String
    """The one URI."""
    var suite: String
    """The one suite."""
    var components: List[String]
    """The components, in their order."""
    var keyring: String
    """The keyring `Signed-By` names, absolute."""
    var text: String
    """The file's text, which a run copies into its work directory."""

    def __init__(
        out self,
        name: String,
        uri: String,
        suite: String,
        var components: List[String],
        keyring: String,
        text: String,
    ):
        self.name = name.copy()
        self.uri = uri.copy()
        self.suite = suite.copy()
        self.components = components^
        self.keyring = keyring.copy()
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.uri == other.uri
            and self.suite == other.suite
            and self.components == other.components
            and self.keyring == other.keyring
            and self.text == other.text
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Repositories(Copyable, Equatable, Movable):
    """A host's repository entries, by name."""

    var _entries: List[Repository]

    def __init__(out self):
        """No entry."""
        self._entries = List[Repository]()

    def __init__(out self, var entries: List[Repository]):
        """The entries of `entries`, by their names (the last of two of one name stands)."""
        self._entries = List[Repository]()
        for i in range(len(entries)):
            var at = 0
            while at < len(self._entries) and self._entries[at].name < entries[i].name:
                at += 1
            if at < len(self._entries) and self._entries[at].name == entries[i].name:
                self._entries[at] = entries[i].copy()
            else:
                self._entries.insert(at, entries[i].copy())

    def get(self, name: String) -> Optional[Repository]:
        """The entry named `name`."""
        for i in range(len(self._entries)):
            if self._entries[i].name == name:
                return Optional[Repository](self._entries[i].copy())
        return None

    def is_empty(self) -> Bool:
        """Whether the host has no entry."""
        return len(self._entries) == 0

    def names(self) -> List[String]:
        """The entries' names, in order."""
        var out = List[String]()
        for i in range(len(self._entries)):
            out.append(self._entries[i].name.copy())
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self._entries == other._entries

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _octal4(value: Int) -> String:
    """`value` in octal, at least four digits: Rust's `{:04o}`."""
    var digits = String()
    var rest = value
    if rest == 0:
        digits = "0"
    while rest > 0:
        var prefixed = chr(ord("0") + rest % 8) + digits
        digits = prefixed^
        rest //= 8
    while digits.byte_length() < 4:
        var prefixed = "0" + digits
        digits = prefixed^
    return digits^


struct FileFault(Copyable, Equatable, Movable, Writable):
    """What is wrong with a file or the directory."""

    comptime LINK: Int = 0
    """Is a symbolic link."""
    comptime NOT_REGULAR: Int = 1
    """Is not a regular file."""
    comptime NOT_DIRECTORY: Int = 2
    """Is not a directory."""
    comptime WRONG_OWNER: Int = 3
    """Is owned by another user (`found`, `expected`)."""
    comptime WRITABLE: Int = 4
    """Has a mode group or others can write (`found`)."""
    comptime TOO_LARGE: Int = 5
    """Is over `MAX_SOURCES_BYTES`."""
    comptime OVER: Int = 6
    """Is over a bound (`found`)."""
    comptime NOT_UTF8: Int = 7
    """Is not UTF-8."""
    comptime UNREADABLE: Int = 8
    """Cannot be read (`text` is the system's words)."""
    comptime NOT_BINARY_KEYRING: Int = 9
    """Is no binary OpenPGP keyring."""
    comptime NOT_ARMORED_KEYRING: Int = 10
    """Is named `.asc` but is no armor."""
    var kind: Int
    """Which fault."""
    var found: Int
    """`WRONG_OWNER`: the owner's uid; `WRITABLE`: the mode; `OVER`: the bound."""
    var expected: Int
    """`WRONG_OWNER`: the uid wanted."""
    var text: String
    """`UNREADABLE`: why."""

    def __init__(out self, kind: Int, found: Int, expected: Int, text: String):
        self.kind = kind
        self.found = found
        self.expected = expected
        self.text = text.copy()

    @staticmethod
    def link() -> Self:
        return Self(Self.LINK, 0, 0, String())

    @staticmethod
    def not_regular() -> Self:
        return Self(Self.NOT_REGULAR, 0, 0, String())

    @staticmethod
    def not_directory() -> Self:
        return Self(Self.NOT_DIRECTORY, 0, 0, String())

    @staticmethod
    def wrong_owner(found: Int, expected: Int) -> Self:
        return Self(Self.WRONG_OWNER, found, expected, String())

    @staticmethod
    def writable(found: Int) -> Self:
        return Self(Self.WRITABLE, found, 0, String())

    @staticmethod
    def too_large() -> Self:
        return Self(Self.TOO_LARGE, 0, 0, String())

    @staticmethod
    def over(bound: Int) -> Self:
        return Self(Self.OVER, bound, 0, String())

    @staticmethod
    def not_utf8() -> Self:
        return Self(Self.NOT_UTF8, 0, 0, String())

    @staticmethod
    def unreadable(why: String) -> Self:
        return Self(Self.UNREADABLE, 0, 0, why)

    @staticmethod
    def not_binary_keyring() -> Self:
        return Self(Self.NOT_BINARY_KEYRING, 0, 0, String())

    @staticmethod
    def not_armored_keyring() -> Self:
        return Self(Self.NOT_ARMORED_KEYRING, 0, 0, String())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.found == other.found
            and self.expected == other.expected
            and self.text == other.text
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.LINK:
            writer.write("is a symbolic link")
        elif self.kind == Self.NOT_REGULAR:
            writer.write("is not a regular file")
        elif self.kind == Self.NOT_DIRECTORY:
            writer.write("is not a directory")
        elif self.kind == Self.WRONG_OWNER:
            writer.write("is owned by uid ", self.found, ", not ", self.expected)
        elif self.kind == Self.WRITABLE:
            writer.write("has mode ", _octal4(self.found), ": group or others can write it")
        elif self.kind == Self.TOO_LARGE:
            writer.write("is over ", MAX_SOURCES_BYTES, " bytes")
        elif self.kind == Self.OVER:
            writer.write("is over ", self.found, " bytes")
        elif self.kind == Self.NOT_UTF8:
            writer.write("is not UTF-8")
        elif self.kind == Self.UNREADABLE:
            writer.write("cannot be read: ", self.text)
        elif self.kind == Self.NOT_BINARY_KEYRING:
            writer.write(
                "is not a binary OpenPGP keyring (it is empty or armored text); apt reads armor only from a keyring"
                " named .asc"
            )
        else:
            writer.write(
                "is named .asc but does not begin ",
                debug_str(ARMOR_HEADER),
                "; apt reads a .asc keyring as armor",
            )


struct Rule(Copyable, Equatable, Movable, Writable):
    """What is wrong with a stanza."""

    comptime NO_STANZA: Int = 0
    """Holds no stanza."""
    comptime STANZAS: Int = 1
    """Holds `count` stanzas, not one."""
    comptime SYNTAX: Int = 2
    """Line `count` is neither a field, a continuation nor a comment."""
    comptime WEAKENING: Int = 3
    """Has the key `text`, which turns off a check of apt's."""
    comptime VALID_UNTIL: Int = 4
    """Has `Check-Valid-Until: text`."""
    comptime UNKNOWN_KEY: Int = 5
    """Has the unknown key `text`."""
    comptime DUPLICATE: Int = 6
    """Has the key `text` twice."""
    comptime MISSING: Int = 7
    """Has no key `text`."""
    comptime TYPES: Int = 8
    """Has Types `text`, not exactly `deb`."""
    comptime URIS: Int = 9
    """Has `count` URIs, not one."""
    comptime SCHEME: Int = 10
    """Has the URI `text`, neither `https://` nor `file:/`."""
    comptime SUITES: Int = 11
    """Has `count` suites, not one."""
    comptime NO_COMPONENT: Int = 12
    """Has no component."""
    comptime INLINE_KEY: Int = 13
    """Has a `Signed-By` that is an inline key, not a path."""
    comptime SIGNED_BY: Int = 14
    """Has the `Signed-By` `text`, not an absolute path of a keyring in its directory."""
    var kind: Int
    """Which rule."""
    var count: Int
    """The number the rule names."""
    var text: String
    """The text the rule names."""

    def __init__(out self, kind: Int, count: Int, text: String):
        self.kind = kind
        self.count = count
        self.text = text.copy()

    @staticmethod
    def no_stanza() -> Self:
        return Self(Self.NO_STANZA, 0, String())

    @staticmethod
    def stanzas(count: Int) -> Self:
        return Self(Self.STANZAS, count, String())

    @staticmethod
    def syntax(line: Int) -> Self:
        return Self(Self.SYNTAX, line, String())

    @staticmethod
    def weakening(key: String) -> Self:
        return Self(Self.WEAKENING, 0, key)

    @staticmethod
    def valid_until(value: String) -> Self:
        return Self(Self.VALID_UNTIL, 0, value)

    @staticmethod
    def unknown_key(key: String) -> Self:
        return Self(Self.UNKNOWN_KEY, 0, key)

    @staticmethod
    def duplicate(key: String) -> Self:
        return Self(Self.DUPLICATE, 0, key)

    @staticmethod
    def missing(key: String) -> Self:
        return Self(Self.MISSING, 0, key)

    @staticmethod
    def types(value: String) -> Self:
        return Self(Self.TYPES, 0, value)

    @staticmethod
    def uris(count: Int) -> Self:
        return Self(Self.URIS, count, String())

    @staticmethod
    def scheme(uri: String) -> Self:
        return Self(Self.SCHEME, 0, uri)

    @staticmethod
    def suites(count: Int) -> Self:
        return Self(Self.SUITES, count, String())

    @staticmethod
    def no_component() -> Self:
        return Self(Self.NO_COMPONENT, 0, String())

    @staticmethod
    def inline_key() -> Self:
        return Self(Self.INLINE_KEY, 0, String())

    @staticmethod
    def signed_by(value: String) -> Self:
        return Self(Self.SIGNED_BY, 0, value)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.count == other.count and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NO_STANZA:
            writer.write("holds no stanza")
        elif self.kind == Self.STANZAS:
            writer.write("holds ", self.count, " stanzas, not one")
        elif self.kind == Self.SYNTAX:
            writer.write("line ", self.count, " is neither a field, a continuation nor a comment")
        elif self.kind == Self.WEAKENING:
            writer.write("has the key ", debug_str(self.text), ", which turns off a check of apt's")
        elif self.kind == Self.VALID_UNTIL:
            writer.write("has `Check-Valid-Until: ", self.text, "`; only `yes` is accepted")
        elif self.kind == Self.UNKNOWN_KEY:
            writer.write("has the unknown key ", debug_str(self.text))
        elif self.kind == Self.DUPLICATE:
            writer.write("has the key ", debug_str(self.text), " twice")
        elif self.kind == Self.MISSING:
            writer.write("has no ", debug_str(self.text))
        elif self.kind == Self.TYPES:
            writer.write("has Types ", debug_str(self.text), ', not exactly "deb"')
        elif self.kind == Self.URIS:
            writer.write("has ", self.count, " URIs, not one")
        elif self.kind == Self.SCHEME:
            writer.write("has the URI ", debug_str(self.text), ", neither https:// nor file:/")
        elif self.kind == Self.SUITES:
            writer.write("has ", self.count, " suites, not one")
        elif self.kind == Self.NO_COMPONENT:
            writer.write("has no component")
        elif self.kind == Self.INLINE_KEY:
            writer.write("has a Signed-By that is an inline key, not a path")
        else:
            writer.write(
                "has the Signed-By ", debug_str(self.text), ", not an absolute path of a keyring in its directory"
            )


struct RepositoriesError(Copyable, Equatable, Movable, Writable):
    """Why the repository configuration was refused."""

    comptime FILE: Int = 0
    """A file or the directory has a fault."""
    comptime NAME: Int = 1
    """A `.sources` file's stem is no repository name."""
    comptime STRAY: Int = 2
    """A file is neither a `.sources` file nor a keyring one names."""
    comptime KEYRING: Int = 3
    """The keyring an entry names has a fault."""
    comptime STANZA: Int = 4
    """A stanza breaks a rule."""
    var kind: Int
    """Which refusal."""
    var path: String
    """The file the refusal names."""
    var fault: FileFault
    """`FILE` and `KEYRING`: the fault."""
    var stem: String
    """`NAME`: the stem."""
    var rule: Rule
    """`STANZA`: the rule."""

    def __init__(out self, kind: Int, path: String, fault: FileFault, stem: String, rule: Rule):
        self.kind = kind
        self.path = path.copy()
        self.fault = fault.copy()
        self.stem = stem.copy()
        self.rule = rule.copy()

    @staticmethod
    def file(path: String, fault: FileFault) -> Self:
        return Self(Self.FILE, path, fault, String(), Rule.no_stanza())

    @staticmethod
    def name(path: String, name: String) -> Self:
        return Self(Self.NAME, path, FileFault.link(), name, Rule.no_stanza())

    @staticmethod
    def stray(path: String) -> Self:
        return Self(Self.STRAY, path, FileFault.link(), String(), Rule.no_stanza())

    @staticmethod
    def keyring(path: String, fault: FileFault) -> Self:
        return Self(Self.KEYRING, path, fault, String(), Rule.no_stanza())

    @staticmethod
    def stanza(path: String, rule: Rule) -> Self:
        return Self(Self.STANZA, path, FileFault.link(), String(), rule)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path == other.path
            and self.fault == other.fault
            and self.stem == other.stem
            and self.rule == other.rule
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FILE:
            writer.write(self.path, ": ", self.fault)
        elif self.kind == Self.NAME:
            writer.write(self.path, ": the name ", debug_str(self.stem), " is not 1 to 32 bytes of [a-z0-9-]")
        elif self.kind == Self.STRAY:
            writer.write(self.path, ": neither a .sources file nor a keyring one names")
        elif self.kind == Self.KEYRING:
            writer.write(self.path, ": the keyring it names ", self.fault)
        else:
            writer.write(self.path, ": ", self.rule)


struct KeyringFile(Copyable, Movable):
    """The bytes of one keyring, as they were read and judged, and the path the entries name it by."""

    var path: String
    var bytes: List[UInt8]

    def __init__(out self, path: String, var bytes: List[UInt8]):
        self.path = path.copy()
        self.bytes = bytes^


struct Loaded(Copyable, Movable):
    """The entries of a directory and what was read of the keyrings they name (`load_with_keyrings`)."""

    var repositories: Repositories
    """The entries."""
    var keyrings: List[KeyringFile]
    """The bytes of each keyring the entries name, as they were read and judged, by the path the entries name it by (under
    `placed`), in the order of the paths, each once."""

    def __init__(out self):
        self.repositories = Repositories()
        self.keyrings = List[KeyringFile]()

    def __init__(out self, var repositories: Repositories, var keyrings: List[KeyringFile]):
        self.repositories = repositories^
        self.keyrings = keyrings^


def load(dir: String, owner_uid: UInt32) raises RepositoriesError -> Repositories:
    """The entries of `dir`, every file owned by `owner_uid`. A missing directory is no entry."""
    return load_as(dir, dir, owner_uid)


def load_as(dir: String, placed: String, owner_uid: UInt32) raises RepositoriesError -> Repositories:
    """The entries of `dir` as a host will see them at `placed`: `load`'s rules over the files in `dir`, with each stanza's
    `Signed-By` judged against `placed` (so a keyring is `placed/<file>`) and the keyring itself judged at `dir/<file>`.
    Every error names a file in `dir`; an entry's `keyring` is the path under `placed`. `pxe serve` checks the operator's
    directory this way before it writes the files to `placed` on an installed host."""
    return load_with_keyrings(dir, placed, owner_uid).repositories.copy()


def _unreadable(error: IoError) -> FileFault:
    """A file that cannot be read, with the system's words."""
    return FileFault.unreadable(String(error))


def _judge(meta: FileStat, owner_uid: UInt32, dir: Bool) raises FileFault:
    """The rule of every file and the directory: what it is, its owner, and that group and others cannot write it."""
    if meta.kind == FileKind.SYMLINK:
        raise FileFault.link()
    if dir and meta.kind != FileKind.DIRECTORY:
        raise FileFault.not_directory()
    if not dir and meta.kind != FileKind.REGULAR:
        raise FileFault.not_regular()
    if meta.uid != owner_uid:
        raise FileFault.wrong_owner(Int(meta.uid), Int(owner_uid))
    var mode = meta.mode & 0o7777
    if mode & 0o022 != 0:
        raise FileFault.writable(mode)


def load_with_keyrings(dir: String, placed: String, owner_uid: UInt32) raises RepositoriesError -> Loaded:
    """`load_as`, with the bytes of each keyring the entries name, from the one read that judged it: `pxe serve` carries
    them in its seeds."""
    var meta: Optional[FileStat]
    try:
        meta = lstat(dir)
    except e:
        raise RepositoriesError.file(dir, _unreadable(e))
    if not meta:
        return Loaded()
    try:
        _judge(meta.value(), owner_uid, True)
    except fault:
        raise RepositoriesError.file(dir, fault.copy())
    var names: List[String]
    try:
        names = list_names(dir)
    except e:
        raise RepositoriesError.file(dir, _unreadable(e))
    var entries = List[Repository]()
    var others = List[String]()
    for name in names:
        var path = join(dir, name)
        if name.endswith(SOURCES_SUFFIX):
            var stem = String(name[byte = 0 : name.byte_length() - SOURCES_SUFFIX.byte_length()])
            entries.append(_load_entry(placed, path, stem, owner_uid))
        else:
            others.append(path^)
    var named = List[String]()
    for entry in entries:
        insert_sorted(named, _in_dir(dir, entry))
    for path in others:
        if not _has(named, path):
            raise RepositoriesError.stray(path)
    var keyrings = List[KeyringFile]()
    for entry in entries:
        var bytes: List[UInt8]
        try:
            bytes = _read_keyring(_in_dir(dir, entry), owner_uid)
        except fault:
            raise RepositoriesError.keyring(join(dir, entry.name + SOURCES_SUFFIX), fault.copy())
        _keep(keyrings, entry.keyring, bytes^)
    return Loaded(Repositories(entries^), keyrings^)


def _in_dir(dir: String, entry: Repository) -> String:
    """The file of the entry's keyring in `dir`."""
    var name = file_name(entry.keyring)
    if name:
        return join(dir, name.value())
    return dir.copy()


def _keep(mut keyrings: List[KeyringFile], path: String, var bytes: List[UInt8]):
    """Puts the keyring at `path` in the list sorted by path; one already there is replaced (`BTreeMap::insert`)."""
    var at = 0
    while at < len(keyrings) and keyrings[at].path < path:
        at += 1
    if at < len(keyrings) and keyrings[at].path == path:
        keyrings[at] = KeyringFile(path, bytes^)
    else:
        keyrings.insert(at, KeyringFile(path, bytes^))


def _load_entry(
    placed: String, path: String, stem: String, owner_uid: UInt32
) raises RepositoriesError -> Repository:
    """The entry of the file `path`, named `stem`, its keyring in `placed`."""
    if not is_repository_name(stem):
        raise RepositoriesError.name(path, stem)
    var text: String
    try:
        text = _read_checked(path, owner_uid)
    except fault:
        raise RepositoriesError.file(path, fault.copy())
    try:
        return parse(stem, text, placed)
    except rule:
        raise RepositoriesError.stanza(path, rule.copy())


def _read_keyring(path: String, owner_uid: UInt32) raises FileFault -> List[UInt8]:
    """The bytes of the keyring at `path`, read by `read_file`'s rule up to `MAX_KEYRING_BYTES` and judged as apt reads it:
    a keyring named `ARMORED_SUFFIX` must begin `ARMOR_HEADER`; any other must begin with an OpenPGP packet header (bit 7
    set), so an empty file or armored text there is refused."""
    var bytes = read_file(path, owner_uid, MAX_KEYRING_BYTES)
    if path.endswith(ARMORED_SUFFIX):
        var header = ARMOR_HEADER.as_bytes()
        var armored = len(bytes) >= len(header)
        if armored:
            for i in range(len(header)):
                if bytes[i] != header[i]:
                    armored = False
        if not armored:
            raise FileFault.not_armored_keyring()
    elif len(bytes) == 0 or (Int(bytes[0]) & 0x80) == 0:
        raise FileFault.not_binary_keyring()
    return bytes^


def _read_checked(path: String, owner_uid: UInt32) raises FileFault -> String:
    """The text of `path`, opened without following a link and judged on the open file."""
    var bytes: List[UInt8]
    try:
        bytes = read_file(path, owner_uid, MAX_SOURCES_BYTES)
    except fault:
        if fault.kind == FileFault.OVER:
            raise FileFault.too_large()
        raise fault.copy()
    if not is_utf8(Span(bytes)):
        raise FileFault.not_utf8()
    return String(unsafe_from_utf8=Span(bytes))


def read_file(path: String, owner_uid: UInt32, max: Int) raises FileFault -> List[UInt8]:
    """The bytes of the regular file `path`, opened without following a link and judged on the open file by the rule of every
    file (owned by `owner_uid`, not writable by group or others); a file over `max` bytes is `FileFault.over`."""
    var fd: OwnedFd
    try:
        fd = open_nofollow(path)
    except e:
        if e.is_link_loop():
            raise FileFault.link()
        raise _unreadable(e)
    var meta: FileStat
    try:
        meta = fstat_fd(fd)
    except e:
        raise _unreadable(e)
    _judge(meta, owner_uid, False)
    var bytes: List[UInt8]
    try:
        bytes = read_up_to(fd, UInt64(max) + 1)
    except e:
        raise _unreadable(e)
    if len(bytes) > max:
        raise FileFault.over(max)
    return bytes^


struct _Field(Copyable, Movable):
    """One field of a stanza: its key, lower-cased, and its value."""

    var key: String
    var value: String

    def __init__(out self, key: String, value: String):
        self.key = key.copy()
        self.value = value.copy()


def _has_white_space(text: String) -> Bool:
    for c in text.codepoints():
        if is_white_space(Int(c.to_u32())):
            return True
    return False


def _stanzas(text: String) raises Rule -> List[List[_Field]]:
    """The fields of each stanza of `text`, keys lower-cased, a continuation line joined to its field's value with a
    newline."""
    var all = List[List[_Field]]()
    var open = False
    var rows = lines(text)
    for index in range(len(rows)):
        var line = rows[index].copy()
        if line.startswith("#"):
            continue
        if trim(line).byte_length() == 0:
            open = False
            continue
        if line.startswith(" ") or line.startswith("\t"):
            if not open or len(all) == 0 or len(all[len(all) - 1]) == 0:
                raise Rule.syntax(index + 1)
            var last = len(all) - 1
            var field = len(all[last]) - 1
            all[last][field].value += "\n" + trim(line)
            continue
        var cut = line.find(":").or_else(-1)
        if cut < 0:
            raise Rule.syntax(index + 1)
        var key = String(line[byte=:cut])
        if key.byte_length() == 0 or _has_white_space(key):
            raise Rule.syntax(index + 1)
        var field = _Field(ascii_lower(key), trim(String(line[byte = cut + 1 :])))
        if open and len(all) > 0:
            all[len(all) - 1].append(field^)
        else:
            var fresh = List[_Field]()
            fresh.append(field^)
            all.append(fresh^)
            open = True
    return all^


def _words(map_keys: List[String], map_values: List[String], key: String) raises Rule -> List[String]:
    """The words of the value of `key`; a key that is not there is `Rule.missing`."""
    for i in range(len(map_keys)):
        if map_keys[i] == key:
            var out = List[String]()
            for word in map_values[i].split():
                out.append(String(word))
            return out^
    raise Rule.missing(key)


def parse(name: String, text: String, dir: String) raises Rule -> Repository:
    """The entry `name` that `text` holds, its keyring in `dir`."""
    var all = _stanzas(text)
    if len(all) == 0:
        raise Rule.no_stanza()
    if len(all) != 1:
        raise Rule.stanzas(len(all))
    var keys = List[String]()
    var values = List[String]()
    for i in range(len(all[0])):
        var key = all[0][i].key.copy()
        if _has(WEAKENING(), key):
            raise Rule.weakening(key)
        if not _has(KEYS(), key):
            raise Rule.unknown_key(key)
        if _has(keys, key):
            raise Rule.duplicate(key)
        keys.append(key^)
        values.append(all[0][i].value.copy())
    for i in range(len(keys)):
        if keys[i] == "check-valid-until" and values[i] != "yes":
            raise Rule.valid_until(values[i])
    var types = String()
    var found_types = False
    for i in range(len(keys)):
        if keys[i] == "types":
            types = values[i].copy()
            found_types = True
    if not found_types:
        raise Rule.missing("types")
    if types != "deb":
        raise Rule.types(types)
    var uris = _words(keys, values, "uris")
    if len(uris) != 1:
        raise Rule.uris(len(uris))
    var uri = uris[0].copy()
    var https = uri.startswith("https://") and uri.byte_length() > "https://".byte_length()
    var file = uri.startswith("file:/") and uri.byte_length() > "file:/".byte_length()
    if not (https or file):
        raise Rule.scheme(uri)
    var suites = _words(keys, values, "suites")
    if len(suites) != 1:
        raise Rule.suites(len(suites))
    var components = _words(keys, values, "components")
    if len(components) == 0:
        raise Rule.no_component()
    var signed_by = String()
    var found_signed = False
    for i in range(len(keys)):
        if keys[i] == "signed-by":
            signed_by = values[i].copy()
            found_signed = True
    if not found_signed:
        raise Rule.missing("signed-by")
    if "\n" in signed_by or signed_by.startswith("-----"):
        raise Rule.inline_key()
    var named = file_name(signed_by)
    var in_dir = signed_by.startswith("/") and parent_is(signed_by, dir)
    if in_dir:
        in_dir = (
            Bool(named) and not named.value().endswith(SOURCES_SUFFIX) and not named.value().startswith(".")
        )
    if not in_dir:
        raise Rule.signed_by(signed_by)
    return Repository(name, uri, suites[0], components^, signed_by, text)
