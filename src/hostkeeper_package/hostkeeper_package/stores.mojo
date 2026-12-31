# =============================================================================
# stores.mojo -- the stores of a host: `/etc/hostkeeper/stores.toml` (docs/design/packages.md, sections 7.2 and 7.3), read
# and checked by `load` (and by `parse`, for the text of a Mac's managed preferences).
# =============================================================================
#
# The port of crates/hostkeeper-package/src/stores.rs. A host with no file has no store. A file that is there defines every
# store of the host, and any defect refuses it (`StoresError` names the store and the rule).
#
# Every host also has the implicit store `COORDINATOR_STORE`, of kind `COORDINATOR`: it is never read from the file, is found
# by `Stores.get` with or without one, and is not among `Stores.all` (which lists what the file defines). A file that gives a
# store the kind `coordinator` is refused (`Rule.unknown_kind`); a store the file itself names `coordinator`, which a file of
# the release before could hold, is kept as it was and is the one `Stores.get` finds under that name, so such a host fetches
# from it as before. Its blob URL is `/` and the locator: a path of the coordinator, which only a fetcher that talks to the
# coordinator over the host's own connection can ask (`entry.PinnedEnv.coordinator`).
#
# | what the file holds | refused as |
# |---|---|
# | the file is a link or not a regular file, is not owned by the expected user, is writable by group or others, is over 64 KiB, or cannot be read | `StoresError.file` |
# | text that is not TOML, an unknown key, a wrong type | `StoresError.syntax` |
# | a name outside 1 to 32 bytes of `[a-z0-9-]`, or a name used twice | `Rule.name()`, `Rule.duplicate_name` |
# | a kind other than `https` and `oci` | `Rule.unknown_kind` |
# | a base that is not `https://`, has a user name, a query or a fragment, or does not end in `/` | `Rule.base` |
# | `redirects` on an `oci` store (it follows a fixed 3), or over 5 | `Rule.redirects_on_oci`, `Rule.redirects_over` |
# | `mirror` or `repository` on an `https` store (only an `oci` store addresses a blob by digest alone) | `Rule.mirror_on_https`, `Rule.repository_on_https` |
# | an `oci` mirror with no repository, or a repository that is not a locator | `Rule.mirror_without_repository`, `Rule.repository` |
# | both credential keys | `Rule.two_credentials` |
# | a credential file that is not an absolute path, is missing, is a link or not a regular file, is not owned by the expected user, is not mode 0600, is empty or is not one line | `Rule.credential` |
#
# A credential is sent to its store's base origin only (`Store.origin`); the fetcher drops it on a redirect to another
# origin. It is held in a value whose written form shows nothing of it, and no error here holds it.
#
# The URL of a blob: an `https` store gives `<base><locator>`; an `oci` store gives `<base>v2/<locator>/blobs/sha256:<hex>`,
# the locator being a repository name; an `oci` mirror gives `<base>v2/<repository>/blobs/sha256:<hex>`; the `coordinator`
# store gives `/<locator>`.
#
# Deviations from the Rust: an enum with data is a struct with a `kind` (`FileFault`, `Rule`, `StoresError`) and `thiserror`'s
# message is its `write_to`; a store's `Debug` is its `write_to`, which shows a credential as `Secret(<redacted>)`; the text
# of a `StoresError.syntax` is komira `toml`'s message for text that is not TOML, and what serde would say (in its words, but
# for the position) for a key or a type; `Stores.all`, `Stores.mirrors` and `Stores.get` answer copies.
# =============================================================================

from encoding import base64_encode
from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_config import debug_str
from hostkeeper_package._sys import IoError, open_nofollow, fstat_fd, read_up_to
from hostkeeper_package._text import has_control, is_utf8
from hostkeeper_package.ports import Url, url_origin
from hostkeeper_release.grammar import check_locator, is_store_name
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat

comptime COORDINATOR_STORE = "coordinator"
"""The name of the implicit store of the coordinator, which no file defines."""
comptime MAX_STORES_BYTES: UInt64 = 64 * 1024
"""The most bytes of `stores.toml`."""
comptime MAX_CREDENTIAL_BYTES: UInt64 = 4 * 1024
"""The most bytes of a credential file."""
comptime MAX_REDIRECTS: UInt32 = 5
"""The most redirects an `https` store may be configured to follow."""
comptime OCI_REDIRECTS: UInt32 = 3
"""The redirects an `oci` store follows: a registry answers a blob GET with a redirect to its blob storage."""

comptime _PRIVATE: Int = 0
"""The mode of a credential: exactly 0600."""
comptime _GUARDED: Int = 1
"""The mode of the stores file: not writable by group or others."""


struct Kind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How a store addresses a blob."""

    var _value: Int

    comptime HTTPS = Kind(0)
    """`<base><locator>`."""
    comptime OCI = Kind(1)
    """`<base>v2/<repository>/blobs/sha256:<hex>`."""
    comptime COORDINATOR = Kind(2)
    """`/<locator>`: a path of the coordinator."""

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("Https")
        elif self._value == 1:
            writer.write("Oci")
        else:
            writer.write("Coordinator")


def _octal4(value: UInt32) -> String:
    """`value` in octal, at least four digits: `{:04o}`."""
    var digits = String()
    var rest = value
    if rest == 0:
        digits = "0"
    while rest > 0:
        var prefixed = String(Int(rest & 7)) + digits
        digits = prefixed^
        rest = rest >> 3
    while digits.byte_length() < 4:
        var prefixed = "0" + digits
        digits = prefixed^
    return digits^


struct FileFault(Copyable, Equatable, Movable, Writable):
    """Why a file is not accepted."""

    comptime NOT_ABSOLUTE: Int = 0
    comptime MISSING: Int = 1
    comptime LINK: Int = 2
    comptime NOT_REGULAR: Int = 3
    comptime WRONG_OWNER: Int = 4
    comptime NOT_PRIVATE: Int = 5
    comptime WRITABLE_BY_OTHERS: Int = 6
    comptime TOO_LARGE: Int = 7
    comptime EMPTY: Int = 8
    comptime NOT_ONE_LINE: Int = 9
    comptime UNREADABLE: Int = 10
    var kind: Int
    """Which fault this is."""
    var found: UInt32
    """For `WRONG_OWNER`: the owner found; for `NOT_PRIVATE` and `WRITABLE_BY_OTHERS`: the mode found."""
    var expected: UInt32
    """For `WRONG_OWNER`: the owner expected."""
    var cap: UInt64
    """For `TOO_LARGE`: the cap."""
    var text: String
    """For `UNREADABLE`: why."""

    def __init__(out self, kind: Int, found: UInt32, expected: UInt32, cap: UInt64, text: String):
        self.kind = kind
        self.found = found
        self.expected = expected
        self.cap = cap
        self.text = text.copy()

    @staticmethod
    def not_absolute() -> Self:
        return Self(Self.NOT_ABSOLUTE, 0, 0, 0, String())

    @staticmethod
    def missing() -> Self:
        return Self(Self.MISSING, 0, 0, 0, String())

    @staticmethod
    def link() -> Self:
        return Self(Self.LINK, 0, 0, 0, String())

    @staticmethod
    def not_regular() -> Self:
        return Self(Self.NOT_REGULAR, 0, 0, 0, String())

    @staticmethod
    def wrong_owner(found: UInt32, expected: UInt32) -> Self:
        return Self(Self.WRONG_OWNER, found, expected, 0, String())

    @staticmethod
    def not_private(found: UInt32) -> Self:
        return Self(Self.NOT_PRIVATE, found, 0, 0, String())

    @staticmethod
    def writable_by_others(found: UInt32) -> Self:
        return Self(Self.WRITABLE_BY_OTHERS, found, 0, 0, String())

    @staticmethod
    def too_large(cap: UInt64) -> Self:
        return Self(Self.TOO_LARGE, 0, 0, cap, String())

    @staticmethod
    def empty() -> Self:
        return Self(Self.EMPTY, 0, 0, 0, String())

    @staticmethod
    def not_one_line() -> Self:
        return Self(Self.NOT_ONE_LINE, 0, 0, 0, String())

    @staticmethod
    def unreadable(text: String) -> Self:
        return Self(Self.UNREADABLE, 0, 0, 0, text)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.found == other.found
            and self.expected == other.expected
            and self.cap == other.cap
            and self.text == other.text
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_ABSOLUTE:
            writer.write("is not an absolute path")
        elif self.kind == Self.MISSING:
            writer.write("does not exist")
        elif self.kind == Self.LINK:
            writer.write("is a link")
        elif self.kind == Self.NOT_REGULAR:
            writer.write("is not a regular file")
        elif self.kind == Self.WRONG_OWNER:
            writer.write("is owned by user ", self.found, ", not ", self.expected)
        elif self.kind == Self.NOT_PRIVATE:
            writer.write("has mode ", _octal4(self.found), ", not 0600")
        elif self.kind == Self.WRITABLE_BY_OTHERS:
            writer.write("has mode ", _octal4(self.found), ", which group or others can write")
        elif self.kind == Self.TOO_LARGE:
            writer.write("is over ", self.cap, " bytes")
        elif self.kind == Self.EMPTY:
            writer.write("is empty")
        elif self.kind == Self.NOT_ONE_LINE:
            writer.write("is not one line of text")
        else:
            writer.write("cannot be read: ", self.text)


struct Rule(Copyable, Equatable, Movable, Writable):
    """The rule a store breaks."""

    comptime NAME: Int = 0
    comptime DUPLICATE_NAME: Int = 1
    comptime KIND: Int = 2
    comptime BASE: Int = 3
    comptime REDIRECTS_ON_OCI: Int = 4
    comptime REDIRECTS_OVER: Int = 5
    comptime MIRROR_ON_HTTPS: Int = 6
    comptime REPOSITORY_ON_HTTPS: Int = 7
    comptime MIRROR_WITHOUT_REPOSITORY: Int = 8
    comptime REPOSITORY: Int = 9
    comptime TWO_CREDENTIALS: Int = 10
    comptime CREDENTIAL: Int = 11
    var kind: Int
    """Which rule this is."""
    var text: String
    """For `KIND`: the kind the file gave."""
    var count: UInt32
    """For `REDIRECTS_OVER`: the count the file gave."""
    var path: String
    """For `CREDENTIAL`: the credential file."""
    var fault: FileFault
    """For `CREDENTIAL`: what is wrong with it."""

    def __init__(out self, kind: Int, text: String, count: UInt32, path: String, var fault: FileFault):
        self.kind = kind
        self.text = text.copy()
        self.count = count
        self.path = path.copy()
        self.fault = fault^

    @staticmethod
    def _plain(kind: Int) -> Self:
        return Self(kind, String(), 0, String(), FileFault.missing())

    @staticmethod
    def name() -> Self:
        return Self._plain(Self.NAME)

    @staticmethod
    def duplicate_name() -> Self:
        return Self._plain(Self.DUPLICATE_NAME)

    @staticmethod
    def unknown_kind(kind: String) -> Self:
        return Self(Self.KIND, kind, 0, String(), FileFault.missing())

    @staticmethod
    def base() -> Self:
        return Self._plain(Self.BASE)

    @staticmethod
    def redirects_on_oci() -> Self:
        return Self._plain(Self.REDIRECTS_ON_OCI)

    @staticmethod
    def redirects_over(count: UInt32) -> Self:
        return Self(Self.REDIRECTS_OVER, String(), count, String(), FileFault.missing())

    @staticmethod
    def mirror_on_https() -> Self:
        return Self._plain(Self.MIRROR_ON_HTTPS)

    @staticmethod
    def repository_on_https() -> Self:
        return Self._plain(Self.REPOSITORY_ON_HTTPS)

    @staticmethod
    def mirror_without_repository() -> Self:
        return Self._plain(Self.MIRROR_WITHOUT_REPOSITORY)

    @staticmethod
    def repository() -> Self:
        return Self._plain(Self.REPOSITORY)

    @staticmethod
    def two_credentials() -> Self:
        return Self._plain(Self.TWO_CREDENTIALS)

    @staticmethod
    def credential(path: String, fault: FileFault) -> Self:
        return Self(Self.CREDENTIAL, String(), 0, path, fault.copy())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.count == other.count
            and self.path == other.path
            and self.fault == other.fault
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NAME:
            writer.write("its name is not 1 to 32 bytes of a-z, 0-9 and -")
        elif self.kind == Self.DUPLICATE_NAME:
            writer.write("another store has this name")
        elif self.kind == Self.KIND:
            writer.write("its kind ", debug_str(self.text), " is not https or oci")
        elif self.kind == Self.BASE:
            writer.write("its base is not an https:// URL without a user name, a query or a fragment, ending in /")
        elif self.kind == Self.REDIRECTS_ON_OCI:
            writer.write("`redirects` is for an https store; an oci store follows ", OCI_REDIRECTS)
        elif self.kind == Self.REDIRECTS_OVER:
            writer.write("`redirects` ", self.count, " is over ", MAX_REDIRECTS)
        elif self.kind == Self.MIRROR_ON_HTTPS:
            writer.write("`mirror` is for an oci store: an https store has no blob address of its own")
        elif self.kind == Self.REPOSITORY_ON_HTTPS:
            writer.write("`repository` is for an oci mirror")
        elif self.kind == Self.MIRROR_WITHOUT_REPOSITORY:
            writer.write("an oci mirror needs a `repository`")
        elif self.kind == Self.REPOSITORY:
            writer.write("its `repository` is not a locator")
        elif self.kind == Self.TWO_CREDENTIALS:
            writer.write("it has both `basic_auth_file` and `bearer_file`")
        else:
            writer.write("its credential file ", self.path, ": ", self.fault)


struct StoresError(Copyable, Equatable, Movable, Writable):
    """Why `stores.toml` is refused."""

    comptime FILE: Int = 0
    """The file itself is not accepted."""
    comptime SYNTAX: Int = 1
    """The text is not a valid stores file."""
    comptime STORE: Int = 2
    """A store breaks a rule."""
    var kind: Int
    """Which refusal this is."""
    var path: String
    """For `FILE`: the file."""
    var fault: FileFault
    """For `FILE`: what is wrong with it."""
    var message: String
    """For `SYNTAX`: what is wrong with the text."""
    var store_name: String
    """For `STORE`: the store that breaks the rule."""
    var rule: Rule
    """For `STORE`: the rule."""

    def __init__(
        out self,
        kind: Int,
        path: String,
        var fault: FileFault,
        message: String,
        store_name: String,
        var rule: Rule,
    ):
        self.kind = kind
        self.path = path.copy()
        self.fault = fault^
        self.message = message.copy()
        self.store_name = store_name.copy()
        self.rule = rule^

    @staticmethod
    def file(path: String, fault: FileFault) -> Self:
        return Self(Self.FILE, path, fault.copy(), String(), String(), Rule.name())

    @staticmethod
    def syntax(message: String) -> Self:
        return Self(Self.SYNTAX, String(), FileFault.missing(), message, String(), Rule.name())

    @staticmethod
    def store(store: String, rule: Rule) -> Self:
        return Self(Self.STORE, String(), FileFault.missing(), String(), store, rule.copy())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path == other.path
            and self.fault == other.fault
            and self.message == other.message
            and self.store_name == other.store_name
            and self.rule == other.rule
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FILE:
            writer.write(self.path, ": the file ", self.fault)
        elif self.kind == Self.SYNTAX:
            writer.write("stores.toml is not a valid stores file: ", self.message)
        else:
            writer.write("store ", debug_str(self.store_name), ": ", self.rule)


struct Store(Copyable, Movable, Writable):
    """One store of the host."""

    var _name: String
    var _kind: Kind
    var _base: String
    var _origin: String
    var _redirects: UInt32
    var _mirror: Bool
    var _repository: Optional[String]
    var _authorization: Optional[String]

    def __init__(
        out self,
        name: String,
        kind: Kind,
        base: String,
        origin: String,
        redirects: UInt32,
        mirror: Bool,
        var repository: Optional[String],
        var authorization: Optional[String],
    ):
        self._name = name.copy()
        self._kind = kind
        self._base = base.copy()
        self._origin = origin.copy()
        self._redirects = redirects
        self._mirror = mirror
        self._repository = repository^
        self._authorization = authorization^

    def name(self) -> String:
        """The name a location uses."""
        return self._name.copy()

    def kind(self) -> Kind:
        """How the store addresses a blob."""
        return self._kind

    def base(self) -> String:
        """The base URL, which ends in `/`."""
        return self._base.copy()

    def origin(self) -> String:
        """The base's origin (`https://<host>:<port>`, see `url_origin`): the only one the credential is sent to and a token
        challenge is answered for."""
        return self._origin.copy()

    def redirects(self) -> UInt32:
        """How many redirects a GET follows: the configured count of an `https` store, a fixed `OCI_REDIRECTS` for an `oci`
        store."""
        return self._redirects

    def is_mirror(self) -> Bool:
        """Whether the store is tried first for every digest, listed in an order or not."""
        return self._mirror

    def repository(self) -> Optional[String]:
        """An `oci` mirror's repository."""
        return self._repository.copy()

    def authorization(self) -> Optional[String]:
        """The value of the `Authorization` header this store's requests carry, if it has a credential: `Basic <base64>` or
        `Bearer <token>`. It is the secret itself: give it to the fetcher and to nothing that logs."""
        return self._authorization.copy()

    def blob_url(self, locator: String, hex: String) -> Url:
        """The URL of the blob whose SHA-256 is `hex` at `locator` in this store. The locator has passed `check_locator`; for
        an `oci` store it is a repository name."""
        if self._kind == Kind.HTTPS:
            return Url.new(self._base + locator)
        if self._kind == Kind.OCI:
            return Url.new(self._base + "v2/" + locator + "/blobs/sha256:" + hex)
        return Url.new("/" + locator)

    def mirror_url(self, hex: String) -> Optional[Url]:
        """The URL of the blob whose SHA-256 is `hex` when this store is asked for every digest: none unless it is a mirror
        (which is `oci` and has a repository)."""
        if not self._mirror or not self._repository:
            return None
        return Optional[Url](self.blob_url(self._repository.value(), hex))

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it, a credential as `Secret(<redacted>)`."""
        writer.write(
            "Store { name: ", debug_str(self._name), ", kind: ", self._kind, ", base: ", debug_str(self._base)
        )
        writer.write(", origin: ", debug_str(self._origin), ", redirects: ", self._redirects, ", mirror: ", self._mirror)
        if self._repository:
            writer.write(", repository: Some(", debug_str(self._repository.value()), ")")
        else:
            writer.write(", repository: None")
        if self._authorization:
            writer.write(", authorization: Some(Secret(<redacted>)) }")
        else:
            writer.write(", authorization: None }")


def _coordinator_store() -> Store:
    """The implicit store `COORDINATOR_STORE`: no base, no credential, no redirect."""
    return Store(String(COORDINATOR_STORE), Kind.COORDINATOR, String(), String(), 0, False, None, None)


struct Stores(Copyable, Movable, Writable):
    """The stores of a host, in file order; a host with no `stores.toml` has none."""

    var _stores: List[Store]
    var _coordinator: Store

    def __init__(out self):
        self._stores = List[Store]()
        self._coordinator = _coordinator_store()

    def __init__(out self, var stores: List[Store]):
        self._stores = stores^
        self._coordinator = _coordinator_store()

    def all(self) -> List[Store]:
        """Every store the file defines, in file order; the implicit `COORDINATOR_STORE` is not among them."""
        return self._stores.copy()

    def get(self, name: String) -> Optional[Store]:
        """The store called `name`: one the file defines, else the implicit `COORDINATOR_STORE` for its name."""
        for i in range(len(self._stores)):
            if self._stores[i]._name == name:
                return Optional[Store](self._stores[i].copy())
        if name == COORDINATOR_STORE:
            return Optional[Store](self._coordinator.copy())
        return None

    def mirrors(self) -> List[Store]:
        """The mirrors, in file order."""
        var out = List[Store]()
        for i in range(len(self._stores)):
            if self._stores[i]._mirror:
                out.append(self._stores[i].copy())
        return out^

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Stores { stores: [")
        for i in range(len(self._stores)):
            if i > 0:
                writer.write(", ")
            writer.write(self._stores[i])
        writer.write("], coordinator: ", self._coordinator, " }")


def _read_checked(path: String, owner: UInt32, mode: Int, cap: UInt64) raises FileFault -> List[UInt8]:
    """The bytes of the regular file at `path`, which is not a link, is owned by `owner`, has the `mode`, and is at most `cap`
    bytes. It is opened without following a link or waiting on a pipe, and checked on the descriptor it was opened as."""
    var fd: OwnedFd
    try:
        fd = open_nofollow(path)
    except e:
        if e.kind == IoError.NOT_FOUND:
            raise FileFault.missing()
        if e.is_link_loop():
            raise FileFault.link()
        raise FileFault.unreadable(String(e))
    var meta: FileStat
    try:
        meta = fstat_fd(fd)
    except e:
        raise FileFault.unreadable(String(e))
    var found = UInt32(meta.mode & 0o7777)
    if meta.kind != FileKind.REGULAR:
        raise FileFault.not_regular()
    if meta.uid != owner:
        raise FileFault.wrong_owner(meta.uid, owner)
    if mode == _PRIVATE and found != 0o600:
        raise FileFault.not_private(found)
    if mode == _GUARDED and found & 0o022 != 0:
        raise FileFault.writable_by_others(found)
    var bytes: List[UInt8]
    try:
        bytes = read_up_to(fd, cap + 1)
    except e:
        raise FileFault.unreadable(String(e))
    if UInt64(len(bytes)) > cap:
        raise FileFault.too_large(cap)
    return bytes^


def credential_line(path: String, owner: UInt32) raises FileFault -> String:
    """The one line of a credential file, without its final newline."""
    if not path.startswith("/"):
        raise FileFault.not_absolute()
    var bytes = _read_checked(path, owner, _PRIVATE, MAX_CREDENTIAL_BYTES)
    if not is_utf8(Span(bytes)):
        raise FileFault.not_one_line()
    var text = String(unsafe_from_utf8=Span(bytes))
    var line = text.copy()
    if text.endswith("\n"):
        line = String(text[byte = 0 : text.byte_length() - 1])
    if line.byte_length() == 0:
        raise FileFault.empty()
    if has_control(line):
        raise FileFault.not_one_line()
    return line^


def _base_is_valid(base: String) -> Bool:
    """Whether `base` is an `https://` URL with no user name, query or fragment, ending in `/`."""
    if "?" in base or "#" in base or "@" in base:
        return False
    if not base.endswith("/"):
        return False
    return Bool(url_origin(base))


struct _StoreText(Copyable, Movable):
    """What a store of the file says."""

    var name: String
    var kind: String
    var base: String
    var redirects: Optional[UInt32]
    var mirror: Optional[Bool]
    var repository: Optional[String]
    var basic_auth_file: Optional[String]
    var bearer_file: Optional[String]

    def __init__(out self):
        self.name = String()
        self.kind = String()
        self.base = String()
        self.redirects = None
        self.mirror = None
        self.repository = None
        self.basic_auth_file = None
        self.bearer_file = None


def _credential(text: _StoreText, owner: UInt32) raises Rule -> Optional[String]:
    """The credential of `text`, as the `Authorization` header value."""
    if text.basic_auth_file and text.bearer_file:
        raise Rule.two_credentials()
    if text.basic_auth_file:
        var path = text.basic_auth_file.value()
        try:
            var line = credential_line(path, owner)
            return Optional[String]("Basic " + base64_encode(Span(line.as_bytes())))
        except fault:
            raise Rule.credential(path, fault)
    if text.bearer_file:
        var path = text.bearer_file.value()
        try:
            return Optional[String]("Bearer " + credential_line(path, owner))
        except fault:
            raise Rule.credential(path, fault)
    return None


def _store_of(text: _StoreText, owner: UInt32) raises Rule -> Store:
    """The store `text` says, or the rule it breaks. Rules are checked in the order of the table of the module."""
    var https: Bool
    if text.kind == "https":
        https = True
    elif text.kind == "oci":
        https = False
    else:
        raise Rule.unknown_kind(text.kind)
    if not _base_is_valid(text.base):
        raise Rule.base()
    var mirror = False
    if text.mirror:
        mirror = text.mirror.value()
    var redirects = OCI_REDIRECTS
    if not https:
        if text.redirects:
            raise Rule.redirects_on_oci()
    else:
        redirects = 0
        if text.redirects:
            if text.redirects.value() > MAX_REDIRECTS:
                raise Rule.redirects_over(text.redirects.value())
            redirects = text.redirects.value()
    if https:
        if mirror:
            raise Rule.mirror_on_https()
        if text.repository:
            raise Rule.repository_on_https()
    else:
        if mirror and not text.repository:
            raise Rule.mirror_without_repository()
        if text.repository:
            try:
                check_locator(text.repository.value())
            except:
                raise Rule.repository()
    var authorization = _credential(text, owner)
    var origin = String()
    var found = url_origin(text.base)
    if found:
        origin = found.value()
    var kind = Kind.OCI
    if https:
        kind = Kind.HTTPS
    return Store(text.name, kind, text.base, origin, redirects, mirror, text.repository.copy(), authorization^)


def _unexpected(value: TomlValue) -> String:
    """What serde says a value is, in `invalid type: <this>, expected ...`."""
    var kind = value.kind()
    try:
        if kind == TomlKind.STRING:
            return "string " + debug_str(value.as_string())
        if kind == TomlKind.INTEGER:
            return "integer `" + String(value.as_int()) + "`"
        if kind == TomlKind.FLOAT:
            return "floating point `" + String(value.as_float()) + "`"
        if kind == TomlKind.BOOLEAN:
            if value.as_bool():
                return "boolean `true`"
            return "boolean `false`"
    except:
        pass
    if kind == TomlKind.ARRAY:
        return "sequence"
    if kind == TomlKind.TABLE:
        return "map"
    return "datetime"


def _wrong_type(value: TomlValue, expected: String) -> StoresError:
    return StoresError.syntax("invalid type: " + _unexpected(value) + ", expected " + expected)


def _string_of(value: TomlValue, expected: String) raises StoresError -> String:
    if value.kind() != TomlKind.STRING:
        raise _wrong_type(value, expected)
    try:
        return value.as_string()
    except e:
        raise StoresError.syntax(String(e))


comptime _STORE_KEYS = "`name`, `kind`, `base`, `redirects`, `mirror`, `repository`, `basic_auth_file`, `bearer_file`"


def _keys_of(table: TomlValue) raises StoresError -> List[String]:
    """The keys of `table`, in the order they were first defined."""
    try:
        return table.keys()
    except e:
        raise StoresError.syntax(String(e))


def _member(table: TomlValue, key: String) raises StoresError -> TomlValue:
    """The value of `key` in `table`."""
    try:
        return table.get(key).copy()
    except e:
        raise StoresError.syntax(String(e))


def _element(array: TomlValue, index: Int) raises StoresError -> TomlValue:
    """Element `index` of `array`."""
    try:
        return array.at(index).copy()
    except e:
        raise StoresError.syntax(String(e))


def _text_of(table: TomlValue) raises StoresError -> _StoreText:
    """What the table of one store says, or what serde would refuse in it: the keys in their order, then a missing one."""
    if table.kind() != TomlKind.TABLE:
        raise _wrong_type(table, "struct StoreText")
    var out = _StoreText()
    var seen = List[String]()
    var keys = _keys_of(table)
    for i in range(len(keys)):
        var key = keys[i].copy()
        var value = _member(table, key)
        seen.append(key.copy())
        if key == "name":
            out.name = _string_of(value, "a string")
        elif key == "kind":
            out.kind = _string_of(value, "a string")
        elif key == "base":
            out.base = _string_of(value, "a string")
        elif key == "redirects":
            if value.kind() != TomlKind.INTEGER:
                raise _wrong_type(value, "u32")
            var count: Int
            try:
                count = Int(value.as_int())
            except e:
                raise StoresError.syntax(String(e))
            if count < 0 or count > 0xFFFFFFFF:
                raise StoresError.syntax("invalid value: " + _unexpected(value) + ", expected u32")
            out.redirects = Optional[UInt32](UInt32(count))
        elif key == "mirror":
            if value.kind() != TomlKind.BOOLEAN:
                raise _wrong_type(value, "a boolean")
            try:
                out.mirror = Optional[Bool](value.as_bool())
            except e:
                raise StoresError.syntax(String(e))
        elif key == "repository":
            out.repository = Optional[String](_string_of(value, "a string"))
        elif key == "basic_auth_file":
            out.basic_auth_file = Optional[String](_string_of(value, "path string"))
        elif key == "bearer_file":
            out.bearer_file = Optional[String](_string_of(value, "path string"))
        else:
            raise StoresError.syntax("unknown field `" + key + "`, expected one of " + String(_STORE_KEYS))
    var required = List[String]()
    required.append("name")
    required.append("kind")
    required.append("base")
    for i in range(len(required)):
        var found = False
        for j in range(len(seen)):
            if seen[j] == required[i]:
                found = True
        if not found:
            raise StoresError.syntax("missing field `" + required[i] + "`")
    return out^


def parse(text: List[UInt8], owner: UInt32) raises StoresError -> Stores:
    """The stores the bytes of a stores file define, or the first defect in them: the check `load` makes of the file it has
    read, without the checks of the file itself (owner, mode, size). A store's credential file is read as `load` reads it,
    and must be a regular file (not a link) owned by `owner` with mode 0600."""
    if not is_utf8(Span(text)):
        raise StoresError.syntax("not UTF-8 text")
    var document: TomlValue
    try:
        document = parse_toml(Span(text))
    except e:
        raise StoresError.syntax(e.message)
    var tables = List[TomlValue]()
    var keys = _keys_of(document)
    for i in range(len(keys)):
        if keys[i] != "store":
            raise StoresError.syntax("unknown field `" + keys[i] + "`, expected `store`")
        var value = _member(document, "store")
        if value.kind() != TomlKind.ARRAY:
            raise _wrong_type(value, "a sequence")
        for j in range(len(value)):
            tables.append(_element(value, j))
    var stores = List[Store]()
    for i in range(len(tables)):
        var one = _text_of(tables[i])
        var name = one.name.copy()
        if not is_store_name(name):
            raise StoresError.store(name, Rule.name())
        for j in range(len(stores)):
            if stores[j]._name == name:
                raise StoresError.store(name, Rule.duplicate_name())
        try:
            stores.append(_store_of(one, owner))
        except rule:
            raise StoresError.store(name, rule)
    return Stores(stores^)


def load(path: String, owner_uid: UInt32) raises StoresError -> Stores:
    """The stores of the host from the file at `path`: none when there is no file, and otherwise the stores the file defines,
    or the first defect in it. The file must be a regular file (not a link) owned by `owner_uid`, not writable by group or
    others, and at most `MAX_STORES_BYTES`; each credential file must be a regular file (not a link) owned by `owner_uid` with
    mode 0600. The daemon passes `0`."""
    var bytes: List[UInt8]
    try:
        bytes = _read_checked(path, owner_uid, _GUARDED, MAX_STORES_BYTES)
    except fault:
        if fault.kind == FileFault.MISSING:
            return Stores()
        raise StoresError.file(path, fault)
    return parse(bytes, owner_uid)
