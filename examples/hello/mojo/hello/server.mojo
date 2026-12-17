# =============================================================================
# hello/server.mojo -- the HTTP server: `GET /readyz` and `GET /version` on
# 127.0.0.1.
# =============================================================================
#
# Port of examples/hello/src/server.rs over komira's `http_server`. The
# answers are the Rust program's, byte for byte in their bodies:
#
#   GET /readyz    200 "ready\n", or 503 "not ready\n" with `--fail-ready`
#   GET /version   200 "<version>\n" (`served_version`, or the version
#                  `serve_as` is given)
#   other GET      404 "not found\n"
#   other method   405 "method not allowed\n"
#
# each `text/plain`, with its `Content-Length` and `Connection: close`. A
# request `http_server`'s parser refuses (a malformed request, a head over
# 8 KiB) is answered by that parser, 400 or 431, before it reaches `answer`;
# the transport (one thread, its reactor) is `http_server`'s, not the Rust
# program's one connection at a time.
# =============================================================================

from std.io.file_descriptor import FileDescriptor

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import Reactor
from async_rt.runtime.blocking_runtime import BlockingRuntime
from async_rt.runtime.runtime_trait import Runtime
from http_core.codec.types import HttpMethod, HttpRequest, HttpResponse
from http_core.tls import tls_init
from http_server.dispatch import RequestDispatcher
from http_server.routing import Router
from http_server.server import HttpServer, HttpServerConfig

from hello.version import served_version

comptime MAX_HEAD = 8 * 1024
"""The most bytes of a request's head the server reads."""

comptime POLL_US = 50_000
"""How long one round of the serve loop waits for the listener: a bound on
each wait, never a measured quantity."""


def text_response(status: Int, body: String) -> HttpResponse:
    """A `text/plain` response with its `Content-Length` and
    `Connection: close`."""
    var response = HttpResponse(status=Int32(status))
    for b in body.as_bytes():
        response.body.append(b)
    response.headers["content-type"] = "text/plain"
    response.headers["content-length"] = String(len(response.body))
    response.headers["connection"] = "close"
    return response^


def answer(is_get: Bool, path: String, fail_ready: Bool) -> HttpResponse:
    """The answer to a request with this method (`GET` or not) and path (its
    query already cut off)."""
    return answer_as(is_get, path, served_version(fail_ready), fail_ready)


def answer_as(
    is_get: Bool, path: String, version: String, fail_ready: Bool
) -> HttpResponse:
    """`answer` with `version` as the body of `GET /version`, whatever the
    build: the test build `hello-e2e` (`hello/packaged.mojo`) answers the
    version of its package's file this way."""
    if not is_get:
        return text_response(405, "method not allowed\n")
    if path == "/readyz":
        if fail_ready:
            return text_response(503, "not ready\n")
        return text_response(200, "ready\n")
    if path == "/version":
        return text_response(200, version + "\n")
    return text_response(404, "not found\n")


struct Hello(RequestDispatcher):
    """The dispatcher `http_server` hands each parsed request to."""

    var version: String
    """The body of `GET /version`, without its line end."""
    var fail_ready: Bool

    def __init__(out self, version: String, fail_ready: Bool):
        self.version = version
        self.fail_ready = fail_ready

    def dispatch[
        RT: Runtime
    ](mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest) raises -> HttpResponse:
        return answer_as(
            req.method == HttpMethod.get(), req.path, self.version, self.fail_ready
        )


comptime _Rt = BlockingRuntime[NoopSink]


def listen(port: Int) raises -> HttpServer[]:
    """A server listening on `127.0.0.1:port` (port 0: one the system
    chooses). Raises when it cannot listen."""
    tls_init()
    var config = HttpServerConfig.with_port(UInt16(port))
    config.max_total_header_bytes = MAX_HEAD
    return HttpServer(config=config, router=Router())


def serve(port: Int, fail_ready: Bool) -> Int:
    """Serves on `127.0.0.1:port` until the loop stops, and returns the exit
    status: 1, since the server only ever stops on a failure. Says on standard
    error where it serves (the port the system chose for port 0), or why it
    cannot listen."""
    return serve_as(port, served_version(fail_ready), fail_ready)


def serve_as(port: Int, version: String, fail_ready: Bool) -> Int:
    """`serve`, answering `GET /version` with `version` (`answer_as`)."""
    var server: HttpServer[]
    try:
        server = listen(port)
    except e:
        print(
            "hello: cannot listen on 127.0.0.1:", port, ": ", e,
            sep="", file=FileDescriptor(2),
        )
        return 1
    var bound = port
    try:
        bound = Int(server.local_port())
    except:
        pass
    print(
        "hello ", version, ": serving on 127.0.0.1:", bound,
        sep="", file=FileDescriptor(2),
    )
    var dispatcher = Hello(version, fail_ready)
    try:
        while True:
            _ = server.serve_one_iteration_dispatch[Hello, _Rt](
                dispatcher, Int32(POLL_US)
            )
    except e:
        print("hello: the server stopped: ", e, sep="", file=FileDescriptor(2))
    return 1
