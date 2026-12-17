# =============================================================================
# registry.mojo -- the rules of the package repositories the coordinator keeps.
# =============================================================================
#
# The port of the rules half of crates/hostkeeper-release/src/registry.rs
# (packages-repositories.md sections 3.1 and 3.2): what makes a `Repository`
# valid (`check_repository`, `check_repository_set`, `conflict`), the entry a
# host is sent (`for_host`) and the names the host's files take. The keyring half
# is keyring.mojo and the files a host holds and their digest are
# registry_files.mojo.
#
# A private repository (`access` "hosts") is read by the coordinator alone, from
# its `uri` with the credential of its `credential_file`. Each of its suites is a
# host group's. A host is sent it with its own group as the one suite and no
# `credential_file`, and holds it as an entry whose `URIs` is its local mirror,
# `file:<mirror>/<name>` (`mirror_uri`).
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_proto.release import Repository

from hostkeeper_release.descriptor import (
    Descriptor,
    DescriptorError,
    _REGISTRY_MAX_COMPONENTS,
    _REGISTRY_MAX_FINGERPRINTS,
    _REGISTRY_MAX_SUITES,
    check_descriptor,
)
from hostkeeper_release.grammar import is_repository_name
from hostkeeper_release.keyring import Key, KeyringError, keyring_keys

comptime KIND_APT = "apt"
"""The one kind of repository: an apt repository."""
comptime REPOSITORIES_DIR = "/etc/hostkeeper/repositories"
"""Where a host keeps its repository entries."""
comptime MIRROR_DIR = "/var/lib/hostkeeper/mirror"
"""Where a host keeps the local mirror of each private repository, one directory per name."""
comptime ACCESS_PUBLIC = "public"
"""The `access` of a repository hosts read from its `uri` themselves (the empty `access` too)."""
comptime ACCESS_HOSTS = "hosts"
"""The `access` of a private repository: read by the coordinator, and by hosts through it."""
comptime MAX_CREDENTIAL_PATH: Int = 4096
"""The most bytes of a private repository's `credential_file`."""
comptime MAX_REPOSITORIES: Int = 16
"""The most repositories of the coordinator's registry."""
comptime MAX_SET: Int = 8
"""The most repositories of the set one host is sent."""
comptime MAX_SUITES: Int = _REGISTRY_MAX_SUITES
"""The most suites of a repository."""
comptime MAX_COMPONENTS: Int = _REGISTRY_MAX_COMPONENTS
"""The most components of a repository."""
comptime MAX_FINGERPRINTS: Int = _REGISTRY_MAX_FINGERPRINTS
"""The most fingerprints of a repository."""
comptime MAX_KEYRING: Int = 64 * 1024
"""The most bytes of a repository's keyring."""
comptime MAX_URI: Int = 512
"""The most bytes of a repository's URI."""
comptime KEYRING_SUFFIX = ".gpg"
"""The suffix of a keyring's file; the stem is the repository's name."""
comptime SOURCES_SUFFIX = ".sources"
"""The suffix of an entry's file; the stem is the channel's name."""

comptime _MAX_SUITE: Int = 31
comptime _MAX_COMPONENT: Int = 64
comptime _MAX_PORT: Int = 5

# The character sets `_word` judges by.
comptime _SUITE_CHARS: Int = 0
comptime _COMPONENT_CHARS: Int = 1
comptime _HOST_CHARS: Int = 2
comptime _DIGIT_CHARS: Int = 3
comptime _PRINT_CHARS: Int = 4


def channel(name: String, suite: String) -> String:
    """The name of the host entry for `name`'s `suite`: `<name>-<suite>`."""
    return name + "-" + suite


def channels(entry: Repository) -> List[String]:
    """The channels of `entry`, one per suite, in the suites' order."""
    var out = List[String]()
    for i in range(len(entry.suites)):
        out.append(channel(entry.name, entry.suites[i]))
    return out^


def is_private(entry: Repository) -> Bool:
    """Whether `entry` is a private repository: its `access` is `ACCESS_HOSTS`."""
    return entry.access == ACCESS_HOSTS


def mirror_uri(mirror: String, name: String) -> String:
    """The `URIs` of a private repository `name`'s host entry: its local mirror under `mirror`."""
    return "file:" + mirror + "/" + name


def keyring_file(name: String) -> String:
    """The name of `name`'s keyring file: `<name>.gpg`."""
    return name + KEYRING_SUFFIX


struct RepositoryError(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why a repository is not valid: the first rule it breaks."""

    var kind: Int
    """One of the kind constants."""
    var text: String
    """The text the refusal names: a name, a suite, a fingerprint, a URI, an access, a path or a field."""
    var count: Int
    """The number the refusal names: a size or a count."""
    var keyring: Optional[KeyringError]
    """Why the keyring does not parse (`KEYRING`)."""
    var descriptor: Optional[DescriptorError]
    """Why the descriptor is not valid (`DESCRIPTOR`)."""

    comptime NAME: Int = 0
    """The name is not 1 to 32 bytes of `[a-z0-9-]`."""
    comptime KIND: Int = 1
    """The kind is not `apt`."""
    comptime URI_LENGTH: Int = 2
    """The URI is longer than `MAX_URI` bytes."""
    comptime URI: Int = 3
    """The URI is not `https://`, a host, an optional port and an optional path."""
    comptime SUITE_COUNT: Int = 4
    """The number of suites is not 1 to `MAX_SUITES`."""
    comptime SUITE: Int = 5
    """A suite is not 1 to 31 bytes of `[a-z0-9-]`."""
    comptime SUITE_TWICE: Int = 6
    """A suite is listed twice."""
    comptime CHANNEL: Int = 7
    """`<name>-<suite>` is not a valid name: more than 32 bytes."""
    comptime COMPONENT_COUNT: Int = 8
    """The number of components is not 1 to `MAX_COMPONENTS`."""
    comptime COMPONENT: Int = 9
    """A component is not 1 to 64 bytes of `[A-Za-z0-9._-]`."""
    comptime COMPONENT_TWICE: Int = 10
    """A component is listed twice."""
    comptime FINGERPRINT_COUNT: Int = 11
    """The number of fingerprints is not 1 to `MAX_FINGERPRINTS`."""
    comptime FINGERPRINT: Int = 12
    """A fingerprint is not 40 or 64 upper-case hex characters."""
    comptime FINGERPRINT_TWICE: Int = 13
    """A fingerprint is listed twice."""
    comptime KEYRING_SIZE: Int = 14
    """The keyring is empty or longer than `MAX_KEYRING` bytes."""
    comptime KEYRING: Int = 15
    """The keyring is not a keyring of public keys."""
    comptime FINGERPRINT_ABSENT: Int = 16
    """A listed fingerprint is the fingerprint of no key of the keyring."""
    comptime KEY_UNLISTED: Int = 17
    """A key of the keyring has neither its own fingerprint nor a subkey's listed."""
    comptime ACCESS: Int = 18
    """The access is not `public`, `hosts` or empty."""
    comptime CREDENTIAL_ABSENT: Int = 19
    """A private repository names no credential file."""
    comptime CREDENTIAL_PUBLIC: Int = 20
    """A public repository names a credential file."""
    comptime CREDENTIAL_PATH: Int = 21
    """The credential file is not an absolute path of the allowed form."""
    comptime DESCRIPTOR: Int = 22
    """The entry's descriptor is not a valid descriptor."""
    comptime BASE_URI: Int = 23
    """The base URI is longer than `MAX_URI` bytes, not `https://`, or ends in `/`."""
    comptime BASE_WITHOUT_DESCRIPTOR: Int = 24
    """A base URI without a descriptor."""
    comptime DESCRIPTOR_WITHOUT_BASE: Int = 25
    """A descriptor without a base URI."""
    comptime DESCRIPTOR_DISAGREES: Int = 26
    """The entry disagrees with its descriptor: the field it names."""
    comptime CREDENTIAL_SENT: Int = 27
    """An entry a host was sent names a credential file."""
    comptime PRIVATE_SUITES: Int = 28
    """A private entry a host was sent has other than one suite."""

    def __init__(out self, kind: Int, text: String = String(), count: Int = 0):
        self.kind = kind
        self.text = text.copy()
        self.count = count
        self.keyring = Optional[KeyringError]()
        self.descriptor = Optional[DescriptorError]()

    @staticmethod
    def name_(text: String) -> Self:
        """The name `text` is not 1 to 32 bytes of `[a-z0-9-]`."""
        return Self(Self.NAME, text)

    @staticmethod
    def kind_(text: String) -> Self:
        """The kind `text` is not `apt`."""
        return Self(Self.KIND, text)

    @staticmethod
    def uri_length(count: Int) -> Self:
        """The URI is `count` bytes."""
        return Self(Self.URI_LENGTH, count=count)

    @staticmethod
    def uri(text: String) -> Self:
        """The URI `text` is not of the allowed form."""
        return Self(Self.URI, text)

    @staticmethod
    def suite_count(count: Int) -> Self:
        """There are `count` suites."""
        return Self(Self.SUITE_COUNT, count=count)

    @staticmethod
    def suite(text: String) -> Self:
        """The suite `text` is not 1 to 31 bytes of `[a-z0-9-]`."""
        return Self(Self.SUITE, text)

    @staticmethod
    def suite_twice(text: String) -> Self:
        """The suite `text` is listed twice."""
        return Self(Self.SUITE_TWICE, text)

    @staticmethod
    def channel(text: String) -> Self:
        """The channel `text` is not a valid name."""
        return Self(Self.CHANNEL, text)

    @staticmethod
    def component_count(count: Int) -> Self:
        """There are `count` components."""
        return Self(Self.COMPONENT_COUNT, count=count)

    @staticmethod
    def component(text: String) -> Self:
        """The component `text` is not 1 to 64 bytes of `[A-Za-z0-9._-]`."""
        return Self(Self.COMPONENT, text)

    @staticmethod
    def component_twice(text: String) -> Self:
        """The component `text` is listed twice."""
        return Self(Self.COMPONENT_TWICE, text)

    @staticmethod
    def fingerprint_count(count: Int) -> Self:
        """There are `count` fingerprints."""
        return Self(Self.FINGERPRINT_COUNT, count=count)

    @staticmethod
    def fingerprint(text: String) -> Self:
        """The fingerprint `text` is not 40 or 64 upper-case hex characters."""
        return Self(Self.FINGERPRINT, text)

    @staticmethod
    def fingerprint_twice(text: String) -> Self:
        """The fingerprint `text` is listed twice."""
        return Self(Self.FINGERPRINT_TWICE, text)

    @staticmethod
    def keyring_size(count: Int) -> Self:
        """The keyring is `count` bytes."""
        return Self(Self.KEYRING_SIZE, count=count)

    @staticmethod
    def keyring_(why: KeyringError) -> Self:
        """The keyring is not valid, for `why`."""
        var e = Self(Self.KEYRING)
        e.keyring = Optional[KeyringError](why.copy())
        return e^

    @staticmethod
    def fingerprint_absent(text: String) -> Self:
        """The fingerprint `text` is no key of the keyring."""
        return Self(Self.FINGERPRINT_ABSENT, text)

    @staticmethod
    def key_unlisted(text: String) -> Self:
        """The key `text` of the keyring has neither its own fingerprint nor a subkey's listed."""
        return Self(Self.KEY_UNLISTED, text)

    @staticmethod
    def access(text: String) -> Self:
        """The access `text` is not `public` or `hosts`."""
        return Self(Self.ACCESS, text)

    @staticmethod
    def credential_absent() -> Self:
        """A private repository names no credential file."""
        return Self(Self.CREDENTIAL_ABSENT)

    @staticmethod
    def credential_public() -> Self:
        """A public repository names a credential file."""
        return Self(Self.CREDENTIAL_PUBLIC)

    @staticmethod
    def credential_path(text: String) -> Self:
        """The credential file `text` is not an allowed path."""
        return Self(Self.CREDENTIAL_PATH, text)

    @staticmethod
    def descriptor_(why: DescriptorError) -> Self:
        """The entry's descriptor is not valid, for `why`."""
        var e = Self(Self.DESCRIPTOR)
        e.descriptor = Optional[DescriptorError](why.copy())
        return e^

    @staticmethod
    def base_uri(text: String) -> Self:
        """The base URI `text` is not of the allowed form."""
        return Self(Self.BASE_URI, text)

    @staticmethod
    def base_without_descriptor() -> Self:
        """The entry names a base URI and no descriptor."""
        return Self(Self.BASE_WITHOUT_DESCRIPTOR)

    @staticmethod
    def descriptor_without_base() -> Self:
        """The entry holds a descriptor and names no base URI."""
        return Self(Self.DESCRIPTOR_WITHOUT_BASE)

    @staticmethod
    def descriptor_disagrees(field: String) -> Self:
        """The `field` of the entry is not the descriptor's."""
        return Self(Self.DESCRIPTOR_DISAGREES, field)

    @staticmethod
    def credential_sent() -> Self:
        """An entry a host is sent names a credential file."""
        return Self(Self.CREDENTIAL_SENT)

    @staticmethod
    def private_suites(count: Int) -> Self:
        """A private entry a host is sent has `count` suites."""
        return Self(Self.PRIVATE_SUITES, count=count)

    def is_keyring(self) -> Bool:
        """Whether the keyring is at fault: it does not parse, or it and the fingerprints disagree. The
        coordinator answers these `keyring_invalid` and every other `invalid_request`."""
        return (
            self.kind == Self.KEYRING
            or self.kind == Self.FINGERPRINT_ABSENT
            or self.kind == Self.KEY_UNLISTED
        )

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.NAME:
            writer.write("the name ", debug_str(self.text), " is not 1 to 32 bytes of [a-z0-9-]")
        elif k == Self.KIND:
            writer.write("the kind ", debug_str(self.text), ' is not "apt"')
        elif k == Self.URI_LENGTH:
            writer.write("the uri is ", self.count, " bytes, at most ", MAX_URI)
        elif k == Self.URI:
            writer.write(
                "the uri ",
                debug_str(self.text),
                " is not https://, a host, an optional :port and an optional path",
            )
        elif k == Self.SUITE_COUNT:
            writer.write(self.count, " suites, not 1 to ", MAX_SUITES)
        elif k == Self.SUITE:
            writer.write("the suite ", debug_str(self.text), " is not 1 to 31 bytes of [a-z0-9-]")
        elif k == Self.SUITE_TWICE:
            writer.write("the suite ", debug_str(self.text), " is listed twice")
        elif k == Self.CHANNEL:
            writer.write("the channel ", debug_str(self.text), " is not 1 to 32 bytes of [a-z0-9-]")
        elif k == Self.COMPONENT_COUNT:
            writer.write(self.count, " components, not 1 to ", MAX_COMPONENTS)
        elif k == Self.COMPONENT:
            writer.write(
                "the component ", debug_str(self.text), " is not 1 to 64 bytes of [A-Za-z0-9._-]"
            )
        elif k == Self.COMPONENT_TWICE:
            writer.write("the component ", debug_str(self.text), " is listed twice")
        elif k == Self.FINGERPRINT_COUNT:
            writer.write(self.count, " fingerprints, not 1 to ", MAX_FINGERPRINTS)
        elif k == Self.FINGERPRINT:
            writer.write(
                "the fingerprint ",
                debug_str(self.text),
                " is not 40 or 64 upper-case hex characters",
            )
        elif k == Self.FINGERPRINT_TWICE:
            writer.write("the fingerprint ", self.text, " is listed twice")
        elif k == Self.KEYRING_SIZE:
            writer.write("the keyring is ", self.count, " bytes, not 1 to ", MAX_KEYRING)
        elif k == Self.KEYRING:
            writer.write("the keyring is not valid: ")
            if self.keyring:
                writer.write(self.keyring.value())
        elif k == Self.FINGERPRINT_ABSENT:
            writer.write("the fingerprint ", self.text, " is no key of the keyring")
        elif k == Self.KEY_UNLISTED:
            writer.write(
                "the key ",
                self.text,
                " of the keyring has neither its own fingerprint nor a subkey's listed",
            )
        elif k == Self.ACCESS:
            writer.write("the access ", debug_str(self.text), ' is not "public" or "hosts"')
        elif k == Self.CREDENTIAL_ABSENT:
            writer.write('a private repository (access "hosts") names no credential_file')
        elif k == Self.CREDENTIAL_PUBLIC:
            writer.write(
                'a public repository names a credential_file: only access "hosts" takes one'
            )
        elif k == Self.CREDENTIAL_PATH:
            writer.write(
                "the credential_file ",
                debug_str(self.text),
                " is not an absolute path of at most ",
                MAX_CREDENTIAL_PATH,
                " bytes with no control character and no empty, . or .. component",
            )
        elif k == Self.DESCRIPTOR:
            writer.write("the descriptor is not valid: ")
            if self.descriptor:
                writer.write(self.descriptor.value())
        elif k == Self.BASE_URI:
            writer.write(
                "the base_uri ",
                debug_str(self.text),
                " is not https://, a host, an optional :port and an optional path, with no trailing /",
            )
        elif k == Self.BASE_WITHOUT_DESCRIPTOR:
            writer.write("the entry names a base_uri and no descriptor")
        elif k == Self.DESCRIPTOR_WITHOUT_BASE:
            writer.write("the entry holds a descriptor and names no base_uri")
        elif k == Self.DESCRIPTOR_DISAGREES:
            writer.write("the ", self.text, " of the entry is not the descriptor's")
        elif k == Self.CREDENTIAL_SENT:
            writer.write("an entry a host is sent names a credential_file")
        else:
            writer.write("a private entry a host is sent has ", self.count, " suites, not 1")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RepositorySetError(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why a set of repositories is not valid: the first rule it breaks."""

    var kind: Int
    """One of the kind constants."""
    var count: Int
    """How many repositories (`TOO_MANY`)."""
    var name: String
    """The repository's name (`ENTRY`, `NAME_TWICE`)."""
    var entry: Optional[RepositoryError]
    """The rule the repository breaks (`ENTRY`)."""
    var channel: String
    """The channel two repositories have (`CHANNEL_TWICE`)."""

    comptime TOO_MANY: Int = 0
    """More than `MAX_SET` repositories."""
    comptime ENTRY: Int = 1
    """A repository is not valid."""
    comptime NAME_TWICE: Int = 2
    """Two repositories have the same name."""
    comptime CHANNEL_TWICE: Int = 3
    """Two repositories have a channel of the same name."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.count = 0
        self.name = String()
        self.entry = Optional[RepositoryError]()
        self.channel = String()

    @staticmethod
    def too_many(count: Int) -> Self:
        """There are `count` repositories."""
        var e = Self(Self.TOO_MANY)
        e.count = count
        return e^

    @staticmethod
    def entry_(name: String, why: RepositoryError) -> Self:
        """The repository `name` breaks the rule `why`."""
        var e = Self(Self.ENTRY)
        e.name = name.copy()
        e.entry = Optional[RepositoryError](why.copy())
        return e^

    @staticmethod
    def name_twice(name: String) -> Self:
        """The name `name` is used by two repositories."""
        var e = Self(Self.NAME_TWICE)
        e.name = name.copy()
        return e^

    @staticmethod
    def channel_twice(channel: String) -> Self:
        """The channel `channel` is used by two repositories."""
        var e = Self(Self.CHANNEL_TWICE)
        e.channel = channel.copy()
        return e^

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_MANY:
            writer.write(self.count, " repositories, at most ", MAX_SET)
        elif self.kind == Self.ENTRY:
            writer.write("repository ", debug_str(self.name), ": ")
            if self.entry:
                writer.write(self.entry.value())
        elif self.kind == Self.NAME_TWICE:
            writer.write("the name ", debug_str(self.name), " is used by two repositories")
        else:
            writer.write("the channel ", debug_str(self.channel), " is used by two repositories")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _allowed(b: UInt8, chars: Int) -> Bool:
    """Whether the byte `b` belongs to the character set `chars`."""
    var lower = b >= 0x61 and b <= 0x7A
    var upper = b >= 0x41 and b <= 0x5A
    var digit = b >= 0x30 and b <= 0x39
    if chars == _SUITE_CHARS:
        return lower or digit or b == 0x2D
    if chars == _COMPONENT_CHARS:
        return lower or upper or digit or b == 0x2E or b == 0x5F or b == 0x2D
    if chars == _HOST_CHARS:
        return lower or upper or digit or b == 0x2E or b == 0x2D
    if chars == _DIGIT_CHARS:
        return digit
    return digit or (b >= 0x41 and b <= 0x46)


def _word(text: String, most: Int, chars: Int) -> Bool:
    """Whether `text` is 1 to `most` bytes, every one of which is in the character set `chars`."""
    var b = text.as_bytes()
    if len(b) < 1 or len(b) > most:
        return False
    for i in range(len(b)):
        if not _allowed(b[i], chars):
            return False
    return True


def _is_uri(uri: String) -> Bool:
    """Whether `uri` is `https://`, a host of `[A-Za-z0-9.-]` (not starting with `.` or `-`), an optional `:` and 1
    to 5 digits, and an optional path of `[A-Za-z0-9._~/-]` after a `/`."""
    if not uri.startswith("https://"):
        return False
    var b = uri.as_bytes()
    var n = len(b)
    var rest = 8
    var slash = n
    for i in range(rest, n):
        if b[i] == 0x2F:
            slash = i
            break
    var colon = -1
    for i in range(rest, slash):
        if b[i] == 0x3A:
            colon = i
            break
    var host_end = slash if colon < 0 else colon
    var host = String(uri[byte=rest:host_end])
    var host_ok = (
        host_end > rest
        and b[rest] != 0x2E
        and b[rest] != 0x2D
        and _word(host, n, _HOST_CHARS)
    )
    var port_ok = colon < 0 or _word(String(uri[byte = colon + 1 : slash]), _MAX_PORT, _DIGIT_CHARS)
    var path_ok = True
    for i in range(slash, n):
        var c = b[i]
        var alnum = (c >= 0x30 and c <= 0x39) or (c >= 0x41 and c <= 0x5A) or (c >= 0x61 and c <= 0x7A)
        if not (alnum or c == 0x2E or c == 0x5F or c == 0x7E or c == 0x2F or c == 0x2D):
            path_ok = False
            break
    return host_ok and port_ok and path_ok


def is_base_uri(uri: String) -> Bool:
    """Whether `uri` is a repository's base URL: a valid `uri` (`MAX_URI` bytes at most) with no trailing `/`."""
    return len(uri.as_bytes()) <= MAX_URI and _is_uri(uri) and not uri.endswith("/")


def _is_credential_path(path: String) -> Bool:
    """Whether `path` is an absolute path of at most `MAX_CREDENTIAL_PATH` bytes, with no control character and no
    empty, `.` or `..` component."""
    var b = path.as_bytes()
    var n = len(b)
    if n == 0 or b[0] != 0x2F or n > MAX_CREDENTIAL_PATH:
        return False
    for c in path.codepoints():
        var cp = Int(c.to_u32())
        if cp < 0x20 or (cp >= 0x7F and cp <= 0x9F):
            return False
    var begin = 1
    for i in range(1, n + 1):
        if i == n or b[i] == 0x2F:
            var size = i - begin
            if size == 0:
                return False
            if b[begin] == 0x2E and (size == 1 or (size == 2 and b[begin + 1] == 0x2E)):
                return False
            begin = i + 1
    return True


def _check_access(entry: Repository, host_form: Bool) raises RepositoryError:
    """Whether `entry`'s access and credential file keep the rules of its form: the registry's, or a host's."""
    var private: Bool
    if entry.access == "" or entry.access == ACCESS_PUBLIC:
        private = False
    elif entry.access == ACCESS_HOSTS:
        private = True
    else:
        raise RepositoryError.access(entry.access)
    var named = len(entry.credential_file.as_bytes()) > 0
    if host_form:
        if named:
            raise RepositoryError.credential_sent()
        if private and len(entry.suites) != 1:
            raise RepositoryError.private_suites(len(entry.suites))
    elif private and not named:
        raise RepositoryError.credential_absent()
    elif not private and named:
        raise RepositoryError.credential_public()
    elif private and not _is_credential_path(entry.credential_file):
        raise RepositoryError.credential_path(entry.credential_file)


def check_repository(entry: Repository) raises RepositoryError:
    """Whether `entry` is valid as an entry of the coordinator's registry: the first rule it breaks, in the order
    of the fields. A private repository names its credential file."""
    _check_form(entry, False)


def _check_form(entry: Repository, host_form: Bool) raises RepositoryError:
    if not is_repository_name(entry.name):
        raise RepositoryError.name_(entry.name)
    if entry.kind != KIND_APT:
        raise RepositoryError.kind_(entry.kind)
    var uri_length = len(entry.uri.as_bytes())
    if uri_length > MAX_URI:
        raise RepositoryError.uri_length(uri_length)
    if not _is_uri(entry.uri):
        raise RepositoryError.uri(entry.uri)
    _check_suites(entry)
    _check_components(entry.components)
    _check_fingerprints(entry.fingerprints)
    _check_keyring(entry)
    _check_descriptor_agrees(entry)
    _check_access(entry, host_form)


def _check_descriptor_agrees(entry: Repository) raises RepositoryError:
    """Whether `entry`'s descriptor and base URI, set together or not at all, agree with its other fields: the apt
    root is the base and the descriptor's apt path, the suites are its channels, the components are its components,
    and each fingerprint it claims is one of the entry's."""
    var has_descriptor = len(entry.descriptor) > 0
    var has_base = len(entry.base_uri.as_bytes()) > 0
    if not has_descriptor and not has_base:
        return
    if not has_descriptor:
        raise RepositoryError.base_without_descriptor()
    if not has_base:
        raise RepositoryError.descriptor_without_base()
    var base = entry.base_uri.copy()
    if not is_base_uri(base):
        raise RepositoryError.base_uri(base)
    var parsed: Descriptor
    try:
        parsed = check_descriptor(entry.descriptor)
    except e:
        raise RepositoryError.descriptor_(e)
    if parsed.apt_uri(base) != entry.uri:
        raise RepositoryError.descriptor_disagrees("uri")
    if parsed.channels != entry.suites and not is_private(entry):
        raise RepositoryError.descriptor_disagrees("suites")
    if parsed.apt.components != entry.components:
        raise RepositoryError.descriptor_disagrees("components")
    for i in range(len(parsed.fingerprints)):
        if parsed.fingerprints[i] not in entry.fingerprints:
            raise RepositoryError.descriptor_disagrees("fingerprints")


def _check_suites(entry: Repository) raises RepositoryError:
    var count = len(entry.suites)
    if count < 1 or count > MAX_SUITES:
        raise RepositoryError.suite_count(count)
    var seen = List[String]()
    for i in range(count):
        var suite = entry.suites[i].copy()
        if not _word(suite, _MAX_SUITE, _SUITE_CHARS):
            raise RepositoryError.suite(suite)
        if suite in seen:
            raise RepositoryError.suite_twice(suite)
        seen.append(suite.copy())
        var full = channel(entry.name, suite)
        if not is_repository_name(full):
            raise RepositoryError.channel(full)


def _check_components(components: List[String]) raises RepositoryError:
    var count = len(components)
    if count < 1 or count > MAX_COMPONENTS:
        raise RepositoryError.component_count(count)
    var seen = List[String]()
    for i in range(count):
        var component = components[i].copy()
        if not _word(component, _MAX_COMPONENT, _COMPONENT_CHARS):
            raise RepositoryError.component(component)
        if component in seen:
            raise RepositoryError.component_twice(component)
        seen.append(component^)


def _check_fingerprints(fingerprints: List[String]) raises RepositoryError:
    var count = len(fingerprints)
    if count < 1 or count > MAX_FINGERPRINTS:
        raise RepositoryError.fingerprint_count(count)
    var seen = List[String]()
    for i in range(count):
        var print = fingerprints[i].copy()
        var size = len(print.as_bytes())
        if (size != 40 and size != 64) or not _word(print, size, _PRINT_CHARS):
            raise RepositoryError.fingerprint(print)
        if print in seen:
            raise RepositoryError.fingerprint_twice(print)
        seen.append(print^)


def _check_keyring(entry: Repository) raises RepositoryError:
    var size = len(entry.keyring)
    if size < 1 or size > MAX_KEYRING:
        raise RepositoryError.keyring_size(size)
    var found: List[Key]
    try:
        found = keyring_keys(entry.keyring)
    except e:
        raise RepositoryError.keyring_(e)
    var held = List[String]()
    for i in range(len(found)):
        held.append(found[i].fingerprint.copy())
        for j in range(len(found[i].subkeys)):
            held.append(found[i].subkeys[j].copy())
    for i in range(len(entry.fingerprints)):
        if entry.fingerprints[i] not in held:
            raise RepositoryError.fingerprint_absent(entry.fingerprints[i])
    for i in range(len(found)):
        var listed = found[i].fingerprint in entry.fingerprints
        for j in range(len(found[i].subkeys)):
            if found[i].subkeys[j] in entry.fingerprints:
                listed = True
        if not listed:
            raise RepositoryError.key_unlisted(found[i].fingerprint)


def check_repository_set(entries: List[Repository]) raises RepositorySetError:
    """Whether `entries` are valid as one host's set: at most `MAX_SET`, each valid by `check_repository` but that
    none names a credential file and a private one has one suite (as `for_host` makes it), no name twice and no
    channel twice."""
    if len(entries) > MAX_SET:
        raise RepositorySetError.too_many(len(entries))
    var names = List[String]()
    var taken = List[String]()
    for i in range(len(entries)):
        try:
            _check_form(entries[i], True)
        except e:
            raise RepositorySetError.entry_(entries[i].name, e)
        if entries[i].name in names:
            raise RepositorySetError.name_twice(entries[i].name)
        names.append(entries[i].name.copy())
        var own = channels(entries[i])
        for j in range(len(own)):
            if own[j] in taken:
                raise RepositorySetError.channel_twice(own[j])
            taken.append(own[j].copy())


def conflict(entry: Repository, others: List[Repository]) -> Optional[String]:
    """The first channel of `entry` that is a channel of another entry of `others` (one of another name), if any."""
    var taken = List[String]()
    for i in range(len(others)):
        if others[i].name != entry.name:
            var theirs = channels(others[i])
            for j in range(len(theirs)):
                taken.append(theirs[j].copy())
    var own = channels(entry)
    for i in range(len(own)):
        if own[i] in taken:
            return Optional[String](own[i].copy())
    return Optional[String]()


def for_host(entry: Repository, group: String) -> Optional[Repository]:
    """The entry `entry` of the registry as a host of the host group `group` is sent it: a public one as it is; a
    private one with `group` as its one suite, and only when its suites list `group` (else nothing: the host is
    sent nothing of it). Neither names a credential file."""
    var sent = entry.copy()
    sent.credential_file = String()
    sent.descriptor = List[UInt8]()
    sent.base_uri = String()
    if is_private(entry):
        if group not in entry.suites:
            return Optional[Repository]()
        var only = List[String]()
        only.append(group.copy())
        sent.suites = only^
    return Optional[Repository](sent^)
