# =============================================================================
# hello/ports.mojo -- what the hook runs through: running a command, and
# asking the server a question.
# =============================================================================
#
# Port of examples/hello/src/ports.rs. The hook is run over these two ports so
# that its tests never run a real program or open a real connection.
# `ProcessRunner` runs a program through komira's `supervisor`; `HttpProbe`
# sends one HTTP/1.1 request to 127.0.0.1 over `async_rt`'s TCP stream. No call
# here leaves komira's packages: the processes are `supervisor`'s and the
# sockets `async_rt`'s.
# =============================================================================

from std.sys import stderr

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.socket_setup import wait_readable
from async_rt.runtime.blocking_runtime import BlockingRuntime
from async_rt.runtime.tcp_stream import TcpStream
from supervisor import ChildSpec, Supervisor

comptime PROBE_TIMEOUT_MS = 5000
"""How long the real probe waits for each read of an answer: a bound for a
wedged server, never a measured quantity."""

comptime PROBE_MAX = 64 * 1024
"""The most bytes of an answer the probe keeps."""


trait Runner(Movable, Deinitable):
    """Runs a program."""

    def run(mut self, argv: List[String]) raises -> Int:
        """Runs `argv[0]` with `argv[1:]` and returns its exit status. Raises
        with why when it could not run or ended without an exit status."""
        ...


@fieldwise_init
struct Answer(Copyable, Movable):
    """The status and the body of an HTTP response."""

    var status: Int
    var body: String


trait Probe(Movable, Deinitable):
    """Asks the server a question."""

    def get(mut self, port: Int, path: String) raises -> Answer:
        """`GET path` from `127.0.0.1:port`. Raises with why when nothing
        answered."""
        ...


struct ProcessRunner(Movable, Runner):
    """The real `Runner`: the program as a child process with an empty
    environment and an empty standard input. What it prints goes to this
    process's standard error (the hook's standard output is the report line
    and nothing else)."""

    def __init__(out self):
        pass

    def run(mut self, argv: List[String]) raises -> Int:
        if len(argv) == 0:
            raise Error("no program to run")
        var spec = ChildSpec(argv[0])
        for i in range(1, len(argv)):
            spec.with_arg(argv[i])
        spec.set_env(List[String]())
        spec.set_stdin_pipe()
        var child = Supervisor()
        var pid = child.spawn(spec)
        if pid < 0:
            raise Error("cannot run " + argv[0] + ": errno " + String(-Int(pid)))
        child.close_stdin()
        var printed = child.drain_both(child.stdout_fd(), child.stderr_fd())
        var info = child.wait_exit()
        child.close()
        print(printed[0], printed[1], sep="", end="", file=stderr)
        if info.signal != -1:
            raise Error(
                argv[0] + " ended without an exit code: signal " + String(Int(info.signal))
            )
        return Int(info.exit_code)


def parse_answer(answer: List[UInt8]) raises -> Answer:
    """The status and the body of an HTTP response."""
    var text = String(from_utf8_lossy=Span(answer))
    var end = text.find("\r\n\r\n").or_else(-1)
    if end < 0:
        raise Error("the answer has no end of head")
    var head = String(text[byte=:end])
    var body = String(text[byte = end + 4 :])
    var line = head
    var cut = head.find("\n").or_else(-1)
    if cut >= 0:
        line = String(head[byte=:cut])
    if line.endswith("\r"):
        var trimmed = String(line[byte = : line.byte_length() - 1])
        line = trimmed^
    var refused = Error('the answer has no status: "' + line + '"')
    if not line.startswith("HTTP/1."):
        raise refused^
    var first = line.find(" ").or_else(-1)
    if first < 0:
        raise refused^
    var rest = String(line[byte = first + 1 :])
    var second = rest.find(" ").or_else(-1)
    var code = rest
    if second >= 0:
        code = String(rest[byte=:second])
    if code.byte_length() == 0 or code.byte_length() > 5:
        raise refused^
    for b in code.as_bytes():
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            raise refused^
    var status = Int(atol(code))
    if status > 65535:
        raise refused^
    return Answer(status, body^)


struct HttpProbe(Movable, Probe):
    """The real `Probe`: one HTTP/1.1 request over a socket to 127.0.0.1."""

    def __init__(out self):
        pass

    def get(mut self, port: Int, path: String) raises -> Answer:
        var address = "127.0.0.1:" + String(port)
        var rt = BlockingRuntime[NoopSink].new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var stream: TcpStream
        try:
            stream = TcpStream.connect_loopback[NoopSink](reactor, UInt16(port))
        except e:
            raise Error("cannot connect to " + address + ": " + String(e))
        var request = (
            "GET " + path + " HTTP/1.1\r\nHost: " + address + "\r\nConnection: close\r\n\r\n"
        )
        var answer = List[UInt8]()
        try:
            var bytes = request.as_bytes()
            var sent = 0
            while sent < len(bytes):
                var n = stream.write(reactor, bytes[sent:])
                if n <= 0:
                    raise Error("the server took no more of the request")
                sent += Int(n)
            var chunk = List[UInt8](length=4096, fill=UInt8(0))
            while len(answer) < PROBE_MAX:
                if not wait_readable(stream.fd(), Int32(-1), PROBE_TIMEOUT_MS):
                    raise Error("no answer within the probe's bound")
                var n = Int(stream.read(reactor, Span(chunk)))
                if n <= 0:
                    break
                var keep = min(n, PROBE_MAX - len(answer))
                for i in range(keep):
                    answer.append(chunk[i])
        except e:
            raise Error("cannot talk to " + address + ": " + String(e))
        _ = stream^
        _ = rt^
        return parse_answer(answer)
