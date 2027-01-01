# =============================================================================
# ui.mojo -- the static files of `--ui-dir`, served on the private surface.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ui.rs. The directory of the operator's web app is resolved once (`UiDir`: its real path), and `ui_answer`
# answers a `GET` or `HEAD` of a path under `/ui/` from it: the file named by the path after the prefix (the empty last part is `index.html`), when its
# name passes the rules, its extension is in the table, it is a regular file of at most 4 MiB, and its real path (every link followed) is inside the
# directory. Every answer, a refusal too, carries the headers of `security_headers`: no caching, no sniffing, no referrer, the content security policy
# the console design pinned, and no `Access-Control-*`. What is not served is `404 {"error":"not_found"}`; a method other than `GET` and `HEAD` is
# `405 {"error":"method_not_allowed"}`. A file outside the directory is never opened: the check is on the real path, before the opener is asked.
#
# Differences from the Rust, stated:
#   * The Rust `UiDir::with_open` takes a closure that opens a file; here the opener is the `FileOpener` trait, `OsOpener` the one a program uses.
#   * `ui_answer` takes the request's path whole (`/ui/...`, no query) and answers none for a path that is not under `/ui/`, so the router goes on; the Rust
#     router strips the prefix before it calls the file server.
#   * The file is read through the path of its real location, so a file that changes between the check and the read is read as it is then (the Rust opens
#     the same path).
# =============================================================================

from std.os import stat
from std.os.path import exists, isdir, isfile, realpath

from hostkeeper_coordinator_api.types import ApiResponse, Header
from hostkeeper_coordinator_api.utf8 import is_utf8, text_of

comptime CONTENT_SECURITY_POLICY: StaticString = "default-src 'self'; connect-src 'self'; frame-ancestors 'none'; style-src 'self' 'unsafe-inline'; img-src 'self' data:"
"""The policy of every answer of the file server, exactly (docs/design/console-broker.md, section 17.5)."""

comptime MAX_FILE_BYTES: Int = 4 * 1024 * 1024
"""The largest file served; a file of one byte more is not found."""

comptime PREFIX: StaticString = "/ui/"
"""The paths the file server answers."""

comptime _NOT_FOUND = '{"error":"not_found"}'
comptime _NOT_ALLOWED = '{"error":"method_not_allowed"}'


struct UiDirError(Copyable, Equatable, Movable, Writable):
    """Why `--ui-dir` names no directory; `text` is the refusal."""

    comptime UNREADABLE: UInt8 = 0
    """The path cannot be resolved; `text` is `<path>: <reason>`."""
    comptime NOT_A_DIRECTORY: UInt8 = 1
    """The path is something that is no directory; `text` is `<path> is not a directory`."""

    var kind: UInt8
    var text: String

    def __init__(out self, kind: UInt8, text: String):
        self.kind = kind
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct UiDir(Copyable, Movable):
    """The directory of the web app, resolved once to its real path."""

    var _root: String

    def __init__(out self, path: String) raises UiDirError:
        """The directory `path` names (links followed), or the refusal with `path` as given in its text."""
        var real = String()
        var failure = Optional[String]()
        try:
            real = realpath(path)
        except e:
            failure = Optional[String](String(e))
        if not failure and not exists(real):
            failure = Optional[String]("No such file or directory (os error 2)")
        if failure:
            raise UiDirError(UiDirError.UNREADABLE, path + ": " + failure.value())
        if not isdir(real):
            raise UiDirError(UiDirError.NOT_A_DIRECTORY, path + " is not a directory")
        self._root = real^

    def root(self) -> String:
        """The real path of the directory."""
        return self._root.copy()


trait FileOpener:
    """What reads a file for the file server: the OS in a program, a counting double in a test."""

    def open_read(mut self, path: String, cap: Int) raises -> List[UInt8]:
        """At most `cap` bytes of the file at `path`."""
        ...


struct OsOpener(Copyable, FileOpener, Movable):
    """Reads the file from the file system."""

    def __init__(out self):
        pass

    def open_read(mut self, path: String, cap: Int) raises -> List[UInt8]:
        with open(path, "r") as file:
            return file.read_bytes(cap)


def _hex_value(c: UInt8) -> Int:
    """The value of a hexadecimal digit of either case, or -1."""
    if c >= 48 and c <= 57:
        return Int(c) - 48
    if c >= 97 and c <= 102:
        return Int(c) - 87
    if c >= 65 and c <= 70:
        return Int(c) - 55
    return -1


def _name(raw: String) -> Optional[String]:
    """The name a path part spells once percent-decoded: not empty, UTF-8, not starting with `.`, with no `/`, `\\` or NUL; none otherwise."""
    var bytes = raw.as_bytes()
    var decoded = List[UInt8]()
    var i = 0
    while i < len(bytes):
        if bytes[i] == 37:
            if i + 2 >= len(bytes):
                return Optional[String]()
            var high = _hex_value(bytes[i + 1])
            var low = _hex_value(bytes[i + 2])
            if high < 0 or low < 0:
                return Optional[String]()
            decoded.append(UInt8(high * 16 + low))
            i += 3
        else:
            decoded.append(bytes[i])
            i += 1
    if len(decoded) == 0 or decoded[0] == 46:
        return Optional[String]()
    for k in range(len(decoded)):
        if decoded[k] == 47 or decoded[k] == 92 or decoded[k] == 0:
            return Optional[String]()
    if not is_utf8(Span(decoded)):
        return Optional[String]()
    return Optional[String](text_of(Span(decoded)))


def content_type(name: String) -> Optional[String]:
    """The content type of a file name by its extension (the text after the last `.`, in exact case); none for an extension not in the table."""
    var bytes = name.as_bytes()
    var dot = -1
    for i in range(len(bytes)):
        if bytes[i] == 46:
            dot = i
    if dot < 0:
        return Optional[String]()
    var extension = text_of(bytes[dot + 1 : len(bytes)])
    if extension == "html":
        return Optional[String]("text/html; charset=utf-8")
    if extension == "css":
        return Optional[String]("text/css; charset=utf-8")
    if extension == "js":
        return Optional[String]("text/javascript; charset=utf-8")
    if extension == "json":
        return Optional[String]("application/json")
    if extension == "svg":
        return Optional[String]("image/svg+xml")
    if extension == "png":
        return Optional[String]("image/png")
    if extension == "ico":
        return Optional[String]("image/x-icon")
    return Optional[String]()


struct _Target(Copyable, Movable):
    """The file a path names: its path below the directory, and its content type."""

    var relative: String
    var content_type: String

    def __init__(out self, var relative: String, var content_type: String):
        self.relative = relative^
        self.content_type = content_type^


def _resolve(rest: String) -> Optional[_Target]:
    """The file `rest` (the path after `/ui/`, still percent-encoded) names; none when a part is no name or the file's extension is not served."""
    var bytes = rest.as_bytes()
    var parts = List[String]()
    var from_ = 0
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == 47:
            parts.append(text_of(bytes[from_:i]))
            from_ = i + 1
    var relative = String()
    var last = String()
    for i in range(len(parts)):
        var name = String("index.html")
        if i + 1 < len(parts) or parts[i].byte_length() > 0:
            var decoded = _name(parts[i])
            if not decoded:
                return Optional[_Target]()
            name = decoded.take()
        if i > 0:
            relative += "/"
        relative += name
        last = name^
    var kind = content_type(last)
    if not kind:
        return Optional[_Target]()
    return Optional[_Target](_Target(relative^, kind.take()))


def _read_inside[F: FileOpener](root: String, relative: String, mut opener: F) -> Optional[List[UInt8]]:
    """The bytes of the file `relative` below `root` when its real path is inside `root` and it is a regular file of at most `MAX_FILE_BYTES`; none otherwise.
    Nothing outside `root` is opened."""
    var real = String()
    var found = True
    try:
        real = realpath(root + "/" + relative)
    except:
        found = False
    if not found or not exists(real):
        return Optional[List[UInt8]]()
    var inside = root
    if not inside.endswith("/"):
        inside += "/"
    if not real.startswith(inside):
        return Optional[List[UInt8]]()
    if not isfile(real):
        return Optional[List[UInt8]]()
    var bytes = List[UInt8]()
    try:
        if Int(stat(real).st_size) > MAX_FILE_BYTES:
            return Optional[List[UInt8]]()
        bytes = opener.open_read(real, MAX_FILE_BYTES + 1)
    except:
        return Optional[List[UInt8]]()
    if len(bytes) > MAX_FILE_BYTES:
        return Optional[List[UInt8]]()
    return Optional[List[UInt8]](bytes^)


def security_headers(content_type: String, length: Int) -> List[Header]:
    """The headers every answer of the file server carries: its content type and length, no caching, no sniffing, no referrer, the policy; no `Access-Control-*`."""
    var headers = List[Header]()
    headers.append(Header("content-type", content_type))
    headers.append(Header("content-length", String(length)))
    headers.append(Header("cache-control", "no-store"))
    headers.append(Header("x-content-type-options", "nosniff"))
    headers.append(Header("referrer-policy", "no-referrer"))
    headers.append(Header("content-security-policy", String(CONTENT_SECURITY_POLICY)))
    return headers^


def _answer(status: Int, content_type: String, var body: List[UInt8], head: Bool) -> ApiResponse:
    """The answer of `status` with `body` and its length; for `HEAD` the same headers and no body."""
    var length = len(body)
    if head:
        return ApiResponse(status, security_headers(content_type, length))
    return ApiResponse(status, security_headers(content_type, length), body^)


def ui_answer[F: FileOpener](ui: UiDir, mut opener: F, method: String, path: String) -> Optional[ApiResponse]:
    """The answer to `method` for `path` (the request's path, `/ui/` on, no query), or none when `path` is not under `/ui/`, so the router goes on."""
    if not path.startswith(String(PREFIX)):
        return Optional[ApiResponse]()
    var head = method == "HEAD"
    if method != "GET" and not head:
        var not_allowed = String(_NOT_ALLOWED)
        return Optional[ApiResponse](_answer(405, "application/json", List[UInt8](not_allowed.as_bytes()), False))
    var rest = text_of(path.as_bytes()[4 : path.byte_length()])
    var target = _resolve(rest)
    if target:
        var read = _read_inside(ui._root, target.value().relative, opener)
        if read:
            return Optional[ApiResponse](_answer(200, target.value().content_type, read.take(), head))
    var not_found = String(_NOT_FOUND)
    return Optional[ApiResponse](_answer(404, "application/json", List[UInt8](not_found.as_bytes()), head))
