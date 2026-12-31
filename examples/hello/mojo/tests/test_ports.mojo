# =============================================================================
# hello tests: the real ports, the server over a socket, and the probe.
# =============================================================================
#
# `ProcessRunner` runs this test binary again as a child that exits with the
# status it is told to; the server runs in a child of this binary on a port
# the system chooses (port 0), which it says on standard error, and
# `HttpProbe` asks it over 127.0.0.1. Nothing outside the test's own binary is
# run, and every address is loopback.
# =============================================================================

from std.sys import argv, exit
from std.testing import TestSuite, assert_equal, assert_true

from supervisor import ChildSpec, Supervisor

from hello.ports import HttpProbe, ProcessRunner, Runner, parse_answer
from hello.server import serve

comptime _CHILD = "--hello-ports-child"
"""The marker that makes this binary run as a child."""

comptime _SERVING = ": serving on 127.0.0.1:"
"""What the server says on standard error once it listens."""

comptime _MAX_READS = 10_000
"""The most reads of the server's standard error before it said where it
serves: a bound on the loop, never a time."""


def _child(args: List[String]) raises:
    if args[0] == "exit":
        print("to stdout")
        exit(Int(atol(args[1])))
    exit(serve(0, len(args) > 1))


struct _Server(Movable):
    """A child of this binary serving on the port it chose."""

    var sup: Supervisor
    var port: Int

    def __init__(out self, fail_ready: Bool) raises:
        var spec = ChildSpec(String(argv()[0]))
        spec.with_arg(String(_CHILD))
        spec.with_arg("serve")
        if fail_ready:
            spec.with_arg("fail-ready")
        self.sup = Supervisor()
        assert_true(self.sup.spawn(spec) > 0, "the server did not start")
        var said = String()
        self.port = 0
        for _ in range(_MAX_READS):
            var chunk = self.sup.read_blocking(self.sup.stderr_fd())
            said += chunk.text
            var at = said.find(_SERVING).or_else(-1)
            var end = said.find("\n", at + 1).or_else(-1) if at >= 0 else -1
            if at >= 0 and end >= 0:
                var start = at + String(_SERVING).byte_length()
                self.port = Int(atol(String(said[byte=start:end])))
                break
            if chunk.eof or chunk.error:
                break
        assert_true(self.port > 0, "the server did not say where it serves: " + said)

    def stop(mut self):
        _ = self.sup.terminate(5000)
        self.sup.close()


def test_the_runner_returns_the_exit_status() raises:
    var runner = ProcessRunner()
    var me = String(argv()[0])
    assert_equal(runner.run([me, String(_CHILD), "exit", "0"]), 0)
    assert_equal(runner.run([me, String(_CHILD), "exit", "5"]), 5)


def test_the_runner_refuses_nothing_to_run() raises:
    var runner = ProcessRunner()
    var refused = String()
    try:
        _ = runner.run(List[String]())
    except e:
        refused = String(e)
    assert_equal(refused, "no program to run")


def test_the_server_answers_the_probe() raises:
    var server = _Server(False)
    var probe = HttpProbe()
    var ready = probe.get(server.port, "/readyz")
    var version = probe.get(server.port, "/version")
    var missing = probe.get(server.port, "/elsewhere?x=1")
    var port = server.port
    server.stop()
    assert_equal(ready.status, 200)
    assert_equal(ready.body, "ready\n")
    assert_equal(version.status, 200)
    assert_equal(version.body, "0.1.0\n")
    assert_equal(missing.status, 404)
    assert_equal(missing.body, "not found\n")
    # Once it is gone, nothing answers, and the probe says so.
    var refused = String()
    try:
        _ = probe.get(port, "/readyz")
    except e:
        refused = String(e)
    assert_true(
        refused.startswith("cannot connect to 127.0.0.1:" + String(port) + ": "), refused
    )


def test_a_failing_build_is_not_ready_and_says_so() raises:
    var server = _Server(True)
    var probe = HttpProbe()
    var ready = probe.get(server.port, "/readyz")
    var version = probe.get(server.port, "/version")
    server.stop()
    assert_equal(ready.status, 503)
    assert_equal(ready.body, "not ready\n")
    assert_equal(version.body, "0.1.0-fail-ready\n")


def _refused(text: String) -> String:
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    try:
        _ = parse_answer(bytes)
    except e:
        return String(e)
    return "taken"


def test_an_answer_is_read_for_its_status_and_body() raises:
    var bytes = List[UInt8]()
    for b in "HTTP/1.1 503 Service Unavailable\r\nA: b\r\n\r\nnot ready\n".as_bytes():
        bytes.append(b)
    var answer = parse_answer(bytes)
    assert_equal(answer.status, 503)
    assert_equal(answer.body, "not ready\n")
    var bare = List[UInt8]()
    for b in "HTTP/1.0 200\r\n\r\n".as_bytes():
        bare.append(b)
    assert_equal(parse_answer(bare).status, 200)


def test_an_answer_that_is_not_http_is_refused() raises:
    assert_equal(_refused("HTTP/1.1 200 OK\r\n"), "the answer has no end of head")
    assert_equal(_refused("SSH-2.0\r\n\r\n"), 'the answer has no status: "SSH-2.0"')
    assert_equal(_refused("HTTP/1.1\r\n\r\n"), 'the answer has no status: "HTTP/1.1"')
    assert_equal(_refused("HTTP/1.1 2x0 OK\r\n\r\n"), 'the answer has no status: "HTTP/1.1 2x0 OK"')
    assert_equal(_refused("HTTP/1.1 99999 OK\r\n\r\n"), 'the answer has no status: "HTTP/1.1 99999 OK"')
    assert_equal(_refused("HTTP/1.1  OK\r\n\r\n"), 'the answer has no status: "HTTP/1.1  OK"')


def main() raises:
    var args = argv()
    if len(args) > 1 and String(args[1]) == _CHILD:
        var rest = List[String]()
        for i in range(2, len(args)):
            rest.append(String(args[i]))
        _child(rest)
        return
    TestSuite.discover_tests[__functions_in_module()]().run()
