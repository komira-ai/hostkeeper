# =============================================================================
# test_ui.mojo -- the static files of `--ui-dir` on the private surface: what is served, with which headers, what is never served (a path that leaves the
# directory, a name or size or kind not served), and that the private surface's routes, its tokens and its lack of cross-origin access are what they were.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/http_tests/ui.rs, in two halves. The file server itself (`ui_answer` over a `UiDir` and a `FileOpener`
# that counts what it is asked to open) answers:
#
#   the_csp_string_is_pinned_whole                                       -> same name
#   ui_files_are_served_with_security_headers                            -> same name (the query part is in the route half)
#   ui_names_sizes_and_kinds_that_are_not_served_are_not_found           -> same name
#   ui_path_traversal_is_refused                                         -> same name
#   a_ui_dir_is_a_directory_resolved_once_and_read_from_disk             -> same name (a coordinator over it is the route half)
#
# and the router (`route`, over an `ApiRig` whose `config.ui_dir` names the directory) answers:
#
#   ui_dir_unset_serves_nothing                                          -> same name
#   ui_is_not_served_on_the_heartbeat_listener                           -> same name (nothing opened is held in the file-server half)
#   no_route_sets_a_cors_header_and_an_options_request_is_refused        -> same name
#   the_static_handler_needs_no_token_and_reads_none                     -> same name
#
# Not here: `the_private_route_set_is_the_committed_one`, which test_route holds (it reads the committed list of routes through the test data of that file).
#
# Differences from the Rust, stated:
#
# - The Rust `UiDir::with_open` takes a closure; here the opener is the `FileOpener` trait and the counting double is `CountingOpener` over the OS opener.
#   The route half cannot count opens (the router builds its own opener), so what is held there is the answers and, for the heartbeat surface, that none
#   carries a file-server header.
# - The `Origin` and preflight cases use the routes of the private surface that exist in Mojo: `/console/v1/stream/` and `/v1/ssh/terminal` are steps
#   H13's, so those two paths are asked as `/nowhere` is, and answer the router's own 404.
# - The Rust site is made of one scratch directory with the sentinel files beside the directory; so is this one, below `test_tmpdir()`, one directory per test.
# =============================================================================

from std.memory import ArcPointer
from std.os import makedirs, remove
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, symlinkat
from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Surface
from hostkeeper_coordinator_api.ui import (
    CONTENT_SECURITY_POLICY,
    FileOpener,
    MAX_FILE_BYTES,
    OsOpener,
    UiDir,
    UiDirError,
    ui_answer,
)

comptime _INDEX = "<!doctype html><title>operator</title>"
comptime _SUB_INDEX = "<!doctype html><title>sub</title>"
comptime _SENTINEL = "the sentinel outside the directory"
comptime _NOT_FOUND = '{"error":"not_found"}'
comptime _NOT_ALLOWED = '{"error":"method_not_allowed"}'
comptime _HTML = "text/html; charset=utf-8"
comptime _OPERATOR = "operator-token-0123456789abcdef0123456789"
comptime _CSP = "default-src 'self'; connect-src 'self'; frame-ancestors 'none'; style-src 'self' 'unsafe-inline'; img-src 'self' data:"


def _typed_text(index: Int) -> String:
    """The text of the file `index` of the typed table."""
    if index == 0:
        return "<p>page</p>"
    if index == 1:
        return "body{margin:0}"
    if index == 2:
        return "export const x = 1;"
    if index == 3:
        return '{"a":1}'
    if index == 4:
        return "<svg/>"
    if index == 5:
        return "png"
    return "ico"


def _typed_kind(index: Int) -> String:
    """The content type of the file `index` of the typed table."""
    if index == 0:
        return _HTML
    if index == 1:
        return "text/css; charset=utf-8"
    if index == 2:
        return "text/javascript; charset=utf-8"
    if index == 3:
        return "application/json"
    if index == 4:
        return "image/svg+xml"
    if index == 5:
        return "image/png"
    return "image/x-icon"


def _typed_name(index: Int) -> String:
    var names = List[String]()
    names.append("page.html")
    names.append("app.css")
    names.append("app.js")
    names.append("data.json")
    names.append("logo.svg")
    names.append("logo.png")
    names.append("favicon.ico")
    return names[index]


def _put(path: String, text: String) raises:
    Path(path).write_text(text)


def _link(target: String, path: String) raises:
    """A symbolic link at `path` to `target`; one a former run left is replaced."""
    try:
        remove(path)
    except:
        pass
    symlinkat(target, at_cwd(), path)


struct _Log(Movable):
    var lock: SpinMutex
    var paths: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.paths = List[String]()


struct CountingOpener(FileOpener, Copyable, Movable):
    """The OS opener that notes the path it is asked to open, then opens it: what a test reads to know what was opened."""

    var _log: ArcPointer[_Log]

    def __init__(out self):
        self._log = ArcPointer[_Log](_Log())

    def open_read(mut self, path: String, cap: Int) raises -> List[UInt8]:
        self._log[].lock.lock()
        self._log[].paths.append(path.copy())
        self._log[].lock.unlock()
        var os = OsOpener()
        return os.open_read(path, cap)

    def paths(self) -> List[String]:
        self._log[].lock.lock()
        var out = self._log[].paths.copy()
        self._log[].lock.unlock()
        return out^


struct Site(Movable):
    """`<scratch>/ui`: `index.html`, the typed files and `sub/index.html`, with `secret.html` and `secret` beside the directory."""

    var base: String
    var ui: String
    var dir: UiDir
    var opener: CountingOpener

    def __init__(out self, name: String) raises:
        self.base = test_tmpdir() + "/ui_" + name
        self.ui = self.base + "/ui"
        makedirs(self.ui + "/sub", exist_ok=True)
        _put(self.ui + "/index.html", _INDEX)
        _put(self.ui + "/sub/index.html", _SUB_INDEX)
        for i in range(7):
            _put(self.ui + "/" + _typed_name(i), _typed_text(i))
        _put(self.base + "/secret.html", _SENTINEL)
        _put(self.base + "/secret", _SENTINEL)
        self.dir = UiDir(self.ui)
        self.opener = CountingOpener()

    def ask(mut self, method: String, path: String) raises -> ApiResponse:
        """The file server's answer to `method` for `path` (the request's path, from `/ui/` on, without its query)."""
        var answered = ui_answer(self.dir, self.opener, method, path)
        if not answered:
            raise Error("the file server did not answer " + method + " " + path)
        return answered.take()


def _guarded(response: ApiResponse, what: String) raises:
    """The four headers every answer of the file server carries, and none that grants a cross-origin access."""
    assert_equal(response.header("cache-control").value(), "no-store", what + ": cache-control")
    assert_equal(response.header("x-content-type-options").value(), "nosniff", what + ": x-content-type-options")
    assert_equal(response.header("referrer-policy").value(), "no-referrer", what + ": referrer-policy")
    assert_equal(response.header("content-security-policy").value(), _CSP, what + ": content-security-policy")
    _no_cors(response, what)


def _no_cors(response: ApiResponse, what: String) raises:
    for i in range(len(response.headers)):
        assert_false(response.headers[i].name.startswith("access-control-"), what + ": " + response.headers[i].name)


def _length(response: ApiResponse) -> String:
    return response.header("content-length").value()


# ---- the file server -----------------------------------------------------------------------------------------------


# Catches: a directive dropped or loosened (`'unsafe-inline'` or `'unsafe-eval'` for script, a `connect-src` that names another origin, `data:` beyond images),
# one added, and the header carrying something other than the constant.
def test_the_csp_string_is_pinned_whole() raises:
    """Proves: the policy every answer of the file server carries is exactly the string the console design measured in two browsers (docs/design/console-broker.md, section 17.5), whole, on a file and on a refusal."""
    assert_equal(String(CONTENT_SECURITY_POLICY), _CSP)
    var site = Site("csp")
    for path in ["/ui/", "/ui/missing.js"]:
        var response = site.ask("GET", String(path))
        assert_equal(response.header("content-security-policy").value(), _CSP, String(path))


# Catches: a security header missing, the wrong content type, or a body on `HEAD`.
def test_ui_files_are_served_with_security_headers() raises:
    """Proves: `GET /ui/` and `/ui/index.html` are `index.html` as HTML with the four headers and its length; `HEAD /ui/` has the same headers and length and no body; each extension of the table is served with its type; `/ui/sub/` is that directory's `index.html`; an unknown extension, no extension, an upper-case one and a missing file are not found, with the four headers, and by `HEAD` with no body; another method is not allowed, with the four headers."""
    var site = Site("served")
    for path in ["/ui/", "/ui/index.html"]:
        var response = site.ask("GET", String(path))
        assert_equal(response.status, 200, String(path))
        assert_equal(response.text(), _INDEX, String(path))
        assert_equal(response.header("content-type").value(), _HTML, String(path))
        assert_equal(_length(response), String(_INDEX.byte_length()))
        _guarded(response, String(path))
    var head = site.ask("HEAD", "/ui/")
    assert_equal(head.status, 200)
    assert_equal(len(head.body), 0)
    assert_equal(head.header("content-type").value(), _HTML)
    assert_equal(_length(head), String(_INDEX.byte_length()))
    _guarded(head, "HEAD /ui/")
    for i in range(7):
        var path = "/ui/" + _typed_name(i)
        var response = site.ask("GET", path)
        assert_equal(response.status, 200, path)
        assert_equal(response.text(), _typed_text(i), path)
        assert_equal(response.header("content-type").value(), _typed_kind(i), path)
        _guarded(response, path)
    for path in ["/ui/sub/", "/ui/sub/index.html"]:
        var response = site.ask("GET", String(path))
        assert_equal(response.status, 200, String(path))
        assert_equal(response.text(), _SUB_INDEX, String(path))
    var not_served = ["notes.txt", "README", "archive.tar.gz", "PAGE2.HTML", "other.JS"]
    for name in not_served:
        _put(site.ui + "/" + String(name), "not served")
    var missing = [
        "/ui/notes.txt", "/ui/README", "/ui/archive.tar.gz", "/ui/PAGE2.HTML", "/ui/other.JS", "/ui/missing.html", "/ui/sub/missing.js",
    ]
    for path in missing:
        for method in ["GET", "HEAD"]:
            var response = site.ask(String(method), String(path))
            assert_equal(response.status, 404, String(method) + " " + String(path))
            assert_equal(response.header("content-type").value(), "application/json")
            _guarded(response, String(path))
            var want = _NOT_FOUND if String(method) == "GET" else String()
            assert_equal(response.text(), want, String(method) + " " + String(path))
    for method in ["POST", "PUT", "DELETE", "PATCH"]:
        var response = site.ask(String(method), "/ui/")
        assert_equal(response.status, 405, String(method))
        assert_equal(response.text(), _NOT_ALLOWED)
        _guarded(response, String(method))


# Catches: a file server that answers `/ui` or `/uix/...` or an API path, and so shadows a route.
def test_a_path_outside_the_prefix_is_not_the_file_servers() raises:
    """Proves: a path that is not under `/ui/` is not the file server's: it answers none, so the router goes on to its own routes."""
    var site = Site("prefix")
    for path in ["/", "/ui", "/uix/index.html", "/v1/status", "/ui.html"]:
        assert_false(Bool(ui_answer(site.dir, site.opener, "GET", String(path))), String(path))
    assert_equal(len(site.opener.paths()), 0)


# Catches: a name or a size that should be refused being served, or the boundary of the cap moving.
def test_ui_names_sizes_and_kinds_that_are_not_served_are_not_found() raises:
    """Proves: a name the table, the decoding or the size cap should refuse is not served: a hidden file, a directory with a served extension, `%` not followed by two hex digits, a name that decodes to bytes that are not UTF-8, to a NUL or to a `/`, and a file one byte over 4 MiB are all not found; a file of exactly 4 MiB and a name spelled with `%61` are served."""
    var site = Site("boundaries")
    _put(site.ui + "/.hidden.js", "hidden")
    makedirs(site.ui + "/dir.html", exist_ok=True)
    var exact = List[UInt8](length=MAX_FILE_BYTES, fill=UInt8(7))
    var over = List[UInt8](length=MAX_FILE_BYTES + 1, fill=UInt8(7))
    Path(site.ui + "/exact.png").write_bytes(exact)
    Path(site.ui + "/over.png").write_bytes(over)
    var refused = [
        "/ui/.hidden.js", "/ui/%2ehidden.js", "/ui/dir.html", "/ui/dir.html/", "/ui/%zzapp.js", "/ui/app%2.js", "/ui/app.js%", "/ui/%ff.js",
        "/ui/app%00.js", "/ui/sub%2findex.html", "/ui/over.png",
    ]
    for path in refused:
        var response = site.ask("GET", String(path))
        assert_equal(response.status, 404, String(path))
        assert_equal(response.text(), _NOT_FOUND, String(path))
        _guarded(response, String(path))
    var big = site.ask("GET", "/ui/exact.png")
    assert_equal(big.status, 200)
    assert_equal(len(big.body), MAX_FILE_BYTES)
    var spelled = site.ask("GET", "/ui/%61pp.js")
    assert_equal(spelled.status, 200)
    assert_equal(spelled.text(), "export const x = 1;")


# Catches: a path joined to the directory unchecked.
def test_ui_path_traversal_is_refused() raises:
    """Proves: `..` plain, percent-encoded in either case and with a backslash, an absolute path after `//`, `..` after a real directory, and a symbolic link (to a file or to a directory) that leads out are all not found, by `GET` and `HEAD`; the file outside is never opened (the opener's log has no entry) and none of its bytes are answered; a symbolic link that stays inside is served, and then the log has that one open."""
    var site = Site("traversal")
    var outside = site.base + "/outside"
    makedirs(outside, exist_ok=True)
    _put(outside + "/secret.html", _SENTINEL)
    _link(site.base + "/secret.html", site.ui + "/leak.html")
    _link("../outside", site.ui + "/out")
    _link("app.js", site.ui + "/alias.js")
    var absolute = "/ui/" + site.base + "/secret.html"
    var paths = [
        "/ui/../secret", "/ui/%2e%2e/secret", "/ui/..%5csecret", "/ui//etc/x", "/ui/../secret.html", "/ui/%2e%2e/secret.html",
        "/ui/%2E%2E/secret.html", "/ui/..%5csecret.html", "/ui/..%5c..%5csecret.html", "/ui/%2e%2e%2fsecret.html", "/ui/./../secret.html",
        "/ui/sub/../../secret.html", "/ui/sub/%2e%2e/%2e%2e/secret.html", "/ui/leak.html", "/ui/out/secret.html",
    ]
    var all = List[String]()
    for path in paths:
        all.append(String(path))
    all.append(absolute)
    for path in all:
        for method in ["GET", "HEAD"]:
            var response = site.ask(String(method), path)
            assert_equal(response.status, 404, String(method) + " " + path)
            _guarded(response, path)
            var want = _NOT_FOUND if String(method) == "GET" else String()
            assert_equal(response.text(), want, String(method) + " " + path)
    assert_equal(len(site.opener.paths()), 0, "a file outside was opened")
    var alias = site.ask("GET", "/ui/alias.js")
    assert_equal(alias.status, 200)
    assert_equal(alias.text(), "export const x = 1;")
    var opened = site.opener.paths()
    assert_equal(len(opened), 1)
    assert_equal(opened[0], site.dir.root() + "/app.js")


# Catches: a `--ui-dir` that is not a directory accepted, or a directory served by another opener than the file system.
def test_a_ui_dir_is_a_directory_resolved_once_and_read_from_disk() raises:
    """Proves: a `--ui-dir` that is not a directory is refused: a missing path and a file are refused with the path in the text (the path as given), a directory's root is its real path, a directory reached through a link serves its files from disk."""
    var base = test_tmpdir() + "/ui_dir"
    makedirs(base, exist_ok=True)
    var missing = base + "/missing"
    try:
        remove(missing)
    except:
        pass
    var unreadable = Optional[UiDirError]()
    try:
        _ = UiDir(missing)
    except e:
        unreadable = Optional[UiDirError](e.copy())
    assert_true(Bool(unreadable))
    assert_equal(unreadable.value().kind, UiDirError.UNREADABLE)
    assert_true(unreadable.value().text.startswith(missing + ": "), unreadable.value().text)

    var file = base + "/index.html"
    _put(file, _INDEX)
    var not_a_dir = Optional[UiDirError]()
    try:
        _ = UiDir(file)
    except e:
        not_a_dir = Optional[UiDirError](e.copy())
    assert_true(Bool(not_a_dir))
    assert_equal(not_a_dir.value().kind, UiDirError.NOT_A_DIRECTORY)
    assert_equal(not_a_dir.value().text, file + " is not a directory")

    var ui = base + "/ui"
    makedirs(ui, exist_ok=True)
    _put(ui + "/index.html", _INDEX)
    _link(ui, base + "/linked")
    var dir = UiDir(base + "/linked")
    assert_equal(dir.root(), UiDir(ui).root())
    var opener = OsOpener()
    var answered = ui_answer(dir, opener, "GET", "/ui/")
    assert_true(Bool(answered))
    assert_equal(answered.value().status, 200)
    assert_equal(answered.value().text(), _INDEX)


# ---- the router ----------------------------------------------------------------------------------------------------


def _request(rig: ApiRig, method: String, path: String, surface: Int, bearer: Optional[String] = Optional[String](), query: String = "") -> ApiRequest:
    return rig.request(method, path, Surface(UInt8(surface)), "", bearer, query)


def _with_site(mut rig: ApiRig, site: Site):
    rig.api.config.ui_dir = Optional[String](site.ui)


def _ask(mut rig: ApiRig, var request: ApiRequest) -> ApiResponse:
    return route(rig.api, request^)


# Catches: the file server always on.
def test_ui_dir_unset_serves_nothing() raises:
    """Proves: with no `--ui-dir`, `GET` and `HEAD` of `/ui/` and of a file below it are not found, by the router (no header of the file server), even though a directory of files sits in the coordinator's directory."""
    var site = Site("unset")
    var rig = ApiRig()
    assert_false(Bool(rig.api.config.ui_dir))
    for method in ["GET", "HEAD"]:
        for path in ["/ui/", "/ui/index.html"]:
            var response = _ask(rig, _request(rig, String(method), String(path), Int(Surface.CONTROL)))
            assert_equal(response.status, 404, String(method) + " " + String(path))
            assert_equal(response.text(), _NOT_FOUND, String(method) + " " + String(path))
            assert_false(Bool(response.header("x-content-type-options")))


# Catches: a router that does not hand `/ui/` to the file server, or hands it the query as a part of the path.
def test_the_router_serves_the_directory_on_the_private_surface() raises:
    """Proves: the router serves the files of the directory on the private surface: `/ui/` with a query is `index.html` with the four headers, and a file is served with no token at all."""
    var site = Site("router")
    var rig = ApiRig()
    _with_site(rig, site)
    var plain = _ask(rig, _request(rig, "GET", "/ui/", Int(Surface.CONTROL)))
    assert_equal(plain.status, 200)
    assert_equal(plain.text(), _INDEX)
    _guarded(plain, "/ui/")
    var queried = _ask(rig, _request(rig, "GET", "/ui/", Int(Surface.CONTROL), query="from=link"))
    assert_equal(queried.status, 200)
    assert_equal(queried.text(), _INDEX)
    _guarded(queried, "/ui/?from=link")
    var head = _ask(rig, _request(rig, "HEAD", "/ui/", Int(Surface.CONTROL)))
    assert_equal(head.status, 200)
    assert_equal(len(head.body), 0)
    assert_equal(_length(head), String(_INDEX.byte_length()))


# Catches: the file server registered on both listeners.
def test_ui_is_not_served_on_the_heartbeat_listener() raises:
    """Proves: on the heartbeat surface `/ui/` and a file below it are not found by the router, by `GET` and `HEAD`, with or without a client certificate, and none of their answers carries a file-server header; the same requests on the private surface are served."""
    var site = Site("heartbeat")
    var rig = ApiRig()
    _with_site(rig, site)
    var certificate = List[UInt8]()
    certificate.append(0x30)
    for with_certificate in [False, True]:
        for method in ["GET", "HEAD"]:
            for path in ["/ui/", "/ui/app.js"]:
                var request = _request(rig, String(method), String(path), Int(Surface.HEARTBEAT))
                if with_certificate:
                    request.peer.der = Optional[List[UInt8]](certificate.copy())
                var response = _ask(rig, request^)
                assert_equal(response.status, 404, String(method) + " " + String(path))
                assert_false(Bool(response.header("x-content-type-options")))
    for path in ["/ui/", "/ui/app.js"]:
        assert_equal(_ask(rig, _request(rig, "GET", String(path), Int(Surface.CONTROL))).status, 200, String(path))


# Catches: cross-origin access added for convenience.
def test_no_route_sets_a_cors_header_and_an_options_request_is_refused() raises:
    """Proves: a file, a file server error, a router error and every route of the private surface (with no token and with the operator's, with an `Origin` and without), and the heartbeat route, answer with no `Access-Control-*` header; an `OPTIONS` preflight with an `Origin` to any of those paths on either surface is not found or not allowed, again with no such header."""
    var site = Site("cors")
    var rig = ApiRig()
    _with_site(rig, site)
    rig.api.tokens = OperatorTokens.single(_OPERATOR)
    var routes = [
        ("GET", "/ui/"), ("HEAD", "/ui/"), ("GET", "/v1/convergence"), ("GET", "/v1/session"), ("GET", "/v1/status"), ("GET", "/v1/version"),
        ("POST", "/v1/desired"), ("POST", "/v1/login"), ("POST", "/v1/logout"), ("POST", "/v1/operator"), ("POST", "/v1/password"),
        ("GET", "/ui/app.js"), ("GET", "/ui/missing.html"), ("POST", "/ui/"), ("GET", "/nowhere"), ("DELETE", "/v1/status"),
    ]
    for entry in routes:
        var method = String(entry[0])
        var path = String(entry[1])
        for with_token in [False, True]:
            for with_origin in [False, True]:
                var bearer = Optional[String](_OPERATOR) if with_token else Optional[String]()
                var request = _request(rig, method, path, Int(Surface.CONTROL), bearer)
                if with_origin:
                    request.headers.append(Header("origin", "https://elsewhere.example"))
                var response = _ask(rig, request^)
                _no_cors(response, method + " " + path)
    var beat = rig.request("POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), "{}")
    var beaten = _ask(rig, beat^)
    assert_equal(beaten.status, 403)
    _no_cors(beaten, "the heartbeat")
    var paths = List[String]()
    for entry in routes:
        paths.append(String(entry[1]))
    paths.append("/")
    paths.append("/ui/index.html")
    paths.append("/v1/heartbeat")
    for surface in [Int(Surface.CONTROL), Int(Surface.HEARTBEAT)]:
        for path in paths:
            var request = _request(rig, "OPTIONS", path, surface)
            request.headers.append(Header("origin", "https://elsewhere.example"))
            request.headers.append(Header("access-control-request-method", "POST"))
            request.headers.append(Header("access-control-request-headers", "authorization"))
            var response = _ask(rig, request^)
            assert_true(response.status == 404 or response.status == 405, "OPTIONS " + path + ": " + String(response.status))
            _no_cors(response, "OPTIONS " + path)


# Catches: the file server authenticating, or the API reachable through `/ui/`.
def test_the_static_handler_needs_no_token_and_reads_none() raises:
    """Proves: a file is the same with no `Authorization`, a wrong token, another scheme and the operator's token; the status route is still refused without a token and with a wrong one (`{"error":"unauthorized"}`); and `/ui/` followed by an API path, plainly or after `..`, is the file server's not-found, never the API's answer."""
    var site = Site("tokens")
    var rig = ApiRig()
    _with_site(rig, site)
    rig.api.tokens = OperatorTokens.single(_OPERATOR)
    var given = List[Optional[String]]()
    given.append(Optional[String]())
    given.append(Optional[String]("not-the-operator-token"))
    given.append(Optional[String](_OPERATOR))
    for bearer in given:
        var response = _ask(rig, _request(rig, "GET", "/ui/app.js", Int(Surface.CONTROL), bearer))
        assert_equal(response.status, 200)
        assert_equal(response.text(), "export const x = 1;")
        _guarded(response, "a file")
    var basic = _request(rig, "GET", "/ui/app.js", Int(Surface.CONTROL))
    basic.headers.append(Header("authorization", "Basic b3BlcmF0b3I6eA=="))
    var basic_answer = _ask(rig, basic^)
    assert_equal(basic_answer.status, 200)
    assert_equal(basic_answer.text(), "export const x = 1;")
    for bearer in [Optional[String](), Optional[String]("not-the-operator-token")]:
        var status = _ask(rig, _request(rig, "GET", "/v1/status", Int(Surface.CONTROL), bearer))
        assert_equal(status.status, 401)
        assert_equal(status.text(), '{"error":"unauthorized"}')
    var asked = [
        ("GET", "/ui/v1/status"), ("GET", "/ui/../v1/status"), ("GET", "/ui/%2e%2e/v1/status"), ("POST", "/ui/v1/operator"), ("POST", "/ui/../v1/operator"),
    ]
    for entry in asked:
        var response = _ask(rig, _request(rig, String(entry[0]), String(entry[1]), Int(Surface.CONTROL), Optional[String](_OPERATOR)))
        assert_true(response.status == 404 or response.status == 405, String(entry[0]) + " " + String(entry[1]))
        _guarded(response, String(entry[1]))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
