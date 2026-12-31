# =============================================================================
# testing_mirror_push.mojo -- the harness of the mirror's tests: a coordinator that answers from a script, and a mirror under a
# scratch root reading from it.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/src/mirror_tests.rs (`Reply`, `Origin`, `release`, `Bench`, `acme`, `mode`).
#
# Deviations from the Rust:
#   * `Origin` is a handle (`Fetch` is one): its copies share the script and the record of the requests, as the Rust `Arc<Origin>`
#     does. A body arrives in chunks of seven bytes, as in the Rust.
#   * A typed `MirrorError` is returned as an `Optional` (`Bench.index`, `Bench.pool`), so a test says which kind it expects.
#   * `Reply.fails(GetError.sink(..))` is the Rust `GetError::Sink(kind)`; the mirror takes any sink error as an I/O failure of
#     the disk, whatever the kind's text.
# =============================================================================

from std.memory import ArcPointer

from crypto import Sha256, hex_lower_array_32
from libc.path_calls import FileKind

from hostkeeper_install.repository_config import Repository
from hostkeeper_install.repository_mirror import MirrorError
from hostkeeper_steps._sys import join, list_names, lstat, mkdir_p, write_private

from hostkeeper_daemon.fetch_seam import Answer, Bound, ByteSink, Fetch, GetError
from hostkeeper_daemon.mirror import CoordinatorMirror
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime RELEASE = "/repositories/acme/dists/web/InRelease"
"""The path of the `InRelease` of the suite `web` of the repository `acme`."""
comptime POOL_PATH = "/repositories/acme/pool/web/a/hello_1_amd64.deb"
"""The path of the package file of the pool tests, on the coordinator."""
comptime FILENAME = "pool/web/a/hello_1_amd64.deb"
"""The `Filename` of the package file of the pool tests."""


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    return List[UInt8](text.as_bytes())


def text_of(bytes: List[UInt8]) -> String:
    """The text of `bytes`, which a test's files hold as UTF-8."""
    return String(unsafe_from_utf8=Span(bytes))


def repeat(text: String, count: Int) -> String:
    """`text` `count` times."""
    var out = String()
    for _ in range(count):
        out += text
    return out^


def strs(*items: String) -> List[String]:
    """The strings, as a list."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def sha256_hex(bytes: List[UInt8]) -> String:
    """The SHA-256 of `bytes`, in lower-case hex."""
    var hasher = Sha256()
    hasher.update(Span(bytes))
    var digest = Array[UInt8, 32](fill=0)
    hasher.finalize_into(digest)
    return hex_lower_array_32(digest)


def assert_strs(found: List[String], expected: List[String], what: String = "") raises:
    """The two lists are the same, element by element; what differs is said."""
    if len(found) != len(expected):
        raise Error(what + ": " + String(len(found)) + " items, expected " + String(len(expected)) + ": " + _joined(found))
    for i in range(len(found)):
        if found[i] != expected[i]:
            raise Error(what + ": item " + String(i) + " is " + found[i] + ", expected " + expected[i] + ": " + _joined(found))


def _joined(items: List[String]) -> String:
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += items[i]
    return out + "]"


def mode_of(path: String) raises -> Int:
    """The permission bits of the file or directory at `path`."""
    var found = lstat(path)
    if not found:
        raise Error(path + " is not there")
    return found.value().mode


def exists(path: String) raises -> Bool:
    """Whether anything is at `path`."""
    return Bool(lstat(path))


def put_file(path: String, text: String) raises:
    """The file `path` holding `text`, its directories made."""
    var cut = path.rfind("/").or_else(-1)
    if cut > 0:
        mkdir_p(String(path[byte=0:cut]))
    var bytes = bytes_of(text)
    write_private(path, Span(bytes))


struct Reply(Copyable, Movable):
    """What the fake coordinator answers to one request."""

    comptime BODY: Int = 0
    comptime MISSING: Int = 1
    comptime FAILS: Int = 2

    var kind: Int
    var bytes: List[UInt8]
    var error: GetError

    def __init__(out self, kind: Int, var bytes: List[UInt8], var error: GetError):
        self.kind = kind
        self.bytes = bytes^
        self.error = error^

    @staticmethod
    def body(bytes: List[UInt8]) -> Self:
        """A 200 with `bytes`."""
        return Self(Self.BODY, bytes.copy(), GetError.truncated())

    @staticmethod
    def text(text: String) -> Self:
        """A 200 with `text`."""
        return Self(Self.BODY, bytes_of(text), GetError.truncated())

    @staticmethod
    def missing() -> Self:
        """A 404."""
        return Self(Self.MISSING, List[UInt8](), GetError.truncated())

    @staticmethod
    def fails(error: GetError) -> Self:
        """A call that fails with `error`."""
        return Self(Self.FAILS, List[UInt8](), error.copy())


struct _OriginCell(Movable):
    var script: Dict[String, List[Reply]]
    var paths: List[String]
    var bounds: List[Bound]

    def __init__(out self):
        self.script = Dict[String, List[Reply]]()
        self.paths = List[String]()
        self.bounds = List[Bound]()


struct Origin(Fetch, Copyable, Movable):
    """A coordinator whose answers are a script per path: the n-th request of a path gets the n-th reply, the last one again
    after that, a 404 for a path with no script. A body arrives in chunks of seven bytes."""

    var _cell: ArcPointer[_OriginCell]

    def __init__(out self):
        self._cell = ArcPointer[_OriginCell](_OriginCell())

    def say(self, path: String, var replies: List[Reply]):
        """The replies to the requests of `path`, in order."""
        self._cell[].script[path] = replies^

    def body(self, path: String, bytes: List[UInt8]):
        """`path` answers a 200 with `bytes`, every time."""
        var replies = List[Reply]()
        replies.append(Reply.body(bytes))
        self.say(path, replies^)

    def paths(self) -> List[String]:
        """The paths asked for, in order."""
        return self._cell[].paths.copy()

    def bounds(self) -> List[Bound]:
        """The bounds the requests were made with, in order."""
        return self._cell[].bounds.copy()

    def count_of(self, path: String) -> Int:
        """How many times `path` was asked for."""
        var n = 0
        for p in self._cell[].paths:
            if p == path:
                n += 1
        return n

    def get[S: ByteSink](self, path: String, bound: Bound, mut sink: S) raises GetError -> Answer:
        self._cell[].paths.append(path.copy())
        self._cell[].bounds.append(bound.copy())
        var asked = self.count_of(path)
        var replies = List[Reply]()
        var scripted = self._cell[].script.get(path)
        if scripted:
            replies = scripted.value().copy()
        else:
            replies.append(Reply.missing())
        var at = asked - 1
        if at > len(replies) - 1:
            at = len(replies) - 1
        var reply = replies[at].copy()
        if reply.kind == Reply.MISSING:
            return Answer.not_found()
        if reply.kind == Reply.FAILS:
            raise reply.error.copy()
        var size = len(reply.bytes)
        if UInt64(size) > bound.max_bytes:
            raise GetError.too_long(UInt64(size), bound.max_bytes)
        var from_ = 0
        while from_ < size:
            var to = from_ + 7
            if to > size:
                to = size
            try:
                sink.chunk(Span(reply.bytes)[from_:to])
            except e:
                raise GetError.sink_of(e)
            from_ = to
        return Answer.body(UInt64(size))


struct File(Copyable, Movable):
    """A file the origin lists: its path below the suite and its bytes."""

    var path: String
    var bytes: List[UInt8]

    def __init__(out self, path: String, text: String):
        self.path = path.copy()
        self.bytes = bytes_of(text)


def release(files: List[File]) -> List[UInt8]:
    """An `InRelease` as a clear-signed message lists `files`."""
    var text = String(
        "-----BEGIN PGP SIGNED MESSAGE-----\nHash: SHA512\n\nOrigin: acme\nSuite: web\nComponents: main\nSHA256:\n"
    )
    for file in files:
        text += " " + sha256_hex(file.bytes) + " " + String(len(file.bytes)) + " " + file.path + "\n"
    text += "-----BEGIN PGP SIGNATURE-----\n\nabc\n-----END PGP SIGNATURE-----\n"
    return bytes_of(text)


def packages() -> File:
    """The index file of the host's architecture."""
    return File("main/binary-amd64/Packages", "Package: hello\n")


def all_packages() -> File:
    """The index file of the architecture `all`."""
    return File("main/binary-all/Packages.xz", "all packages")


def translation() -> File:
    """The translation file."""
    return File("main/i18n/Translation-en", "a greeting")


def other() -> List[File]:
    """Four files the origin lists and the host does not read: another architecture, another component, contents, sources."""
    var out = List[File]()
    out.append(File("main/binary-arm64/Packages", "other architecture"))
    out.append(File("contrib/binary-amd64/Packages", "other component"))
    out.append(File("main/Contents-amd64", "contents"))
    out.append(File("main/source/Sources", "sources"))
    return out^


def listed() -> List[File]:
    """The files the origin lists, of which the host reads the first three."""
    var out = List[File]()
    out.append(packages())
    out.append(all_packages())
    out.append(translation())
    for file in other():
        out.append(file.copy())
    return out^


def acme(root: String) -> Repository:
    """The entry the host was sent for the mirror under `root`: the channel `acme-web` of the repository `acme`, its one suite
    the host's group `web`."""
    var components = List[String]()
    components.append("main")
    return Repository(
        "acme-web", "file:" + root + "/acme", "web", components^, "/etc/hostkeeper/repositories/acme.gpg", String()
    )


def kind_of(error: Optional[MirrorError]) raises -> Int:
    """The kind of the error a call ended with; a call that ended well stops the test."""
    if not error:
        raise Error("the call succeeded")
    return error.value().kind


def must(error: Optional[MirrorError]) raises:
    """The call ended well, or the test stops with what failed."""
    if error:
        raise Error(String(error.value()))


struct Bench(Movable):
    """A mirror under a scratch root, reading from the fake coordinator."""

    var scratch: Scratch
    var root: String
    var origin: Origin
    var mirror: CoordinatorMirror[Origin]

    def __init__(out self, var scratch: Scratch, root: String, origin: Origin):
        self.root = root.copy()
        self.origin = origin.copy()
        self.mirror = CoordinatorMirror[Origin](root, origin.copy())
        self.scratch = scratch^

    @staticmethod
    def new(name: String) raises -> Self:
        """A bench in a new scratch directory called `name`, its mirror root `mirror` below it."""
        var scratch = Scratch.new(name)
        var root = scratch.join("mirror")
        return Self(scratch^, root, Origin())

    def reroot(mut self, root: String):
        """The mirror at another root, reading from the same origin."""
        self.root = root.copy()
        self.mirror = CoordinatorMirror[Origin](root, self.origin.copy())

    def publish(self, files: List[File]):
        """The origin publishes `files` under the suite `web`, and an `InRelease` listing `files`."""
        self.origin.body(RELEASE, release(files))
        for file in files:
            self.origin.body("/repositories/acme/dists/web/" + file.path, file.bytes)

    def index(self, architecture: String = "amd64") -> Optional[MirrorError]:
        """`index` of the mirror for the entry `acme`: what it ended with."""
        try:
            self.mirror.index(acme(self.root), architecture)
        except e:
            return Optional[MirrorError](e.copy())
        return None

    def pool(self, filename: String, sha256: String, size: UInt64) -> Optional[MirrorError]:
        """`pool` of the mirror for the entry `acme`: what it ended with."""
        try:
            self.mirror.pool(acme(self.root), filename, sha256, size)
        except e:
            return Optional[MirrorError](e.copy())
        return None

    def mirrored(self) -> String:
        """The mirror of the repository `acme`."""
        return join(self.root, "acme")

    def staging(self) -> String:
        """The directory an index is filled in."""
        return join(self.root, ".acme.next")

    def tree(self) raises -> List[String]:
        """Every path below the repository's mirror, relative, a `/` after a directory."""
        var out = List[String]()
        _walk(self.mirrored(), String(), out)
        return out^


def _walk(base: String, rel: String, mut out: List[String]) raises:
    var here = join(base, rel) if rel.byte_length() > 0 else base.copy()
    for name in list_names(here):
        var path = join(rel, name) if rel.byte_length() > 0 else name.copy()
        var dir = lstat(join(base, path)).value().kind == FileKind.DIRECTORY
        out.append(path + ("/" if dir else ""))
        if dir:
            _walk(base, path, out)
