# =============================================================================
# test_testing_start_doubles.mojo -- the doubles of testing_start where the tests of the start-up, the watchdog and the notices
# do not reach every path of them: the serve loops' judgement, the datagram socket that is bound twice, that holds datagrams it
# has read, that reads past a marker, or whose sender is gone.
# =============================================================================
#
# The port of the `FakeLoops` and `DatagramReceiver` doubles of crates/hostkeeper-daemon/tests/serve_health.rs, boot_steps.rs and
# watchdog.rs, tested by what they give back. The Rust doubles (a counter and a `UnixDatagram`) have no tests of their own.
#
# Deviations from the Rust: the error text of a socket that cannot be bound is the operating system's, which the tests do not
# spell; they assert that the bind fails, and that the socket bound first is unharmed.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, lstat, unlink

from hostkeeper_daemon._sys import send_datagram
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_steps.fakes import linux_only_here
from hostkeeper_daemon.testing_start import DatagramReceiver, FakeLoops, bind_refused_here


def _send(socket: DatagramReceiver, text: String) raises:
    send_datagram(socket.target(), text.as_bytes())


# Proves the loops count a judgement and a stop and list them in the order they were made, copies sharing the count. Catches a
# double that drops the judgement a serve test asserts is made before the stop.
def test_the_fake_loops_count_the_judgement_and_the_stop_in_order() raises:
    var loops = FakeLoops()
    var copy = loops.copy()
    assert_equal(loops.judged_count(), 0)
    loops.judge_shutdown()
    loops.stop()
    assert_equal(copy.judged_count(), 1)
    assert_equal(copy.stopped_count(), 1)
    var expected = List[String]()
    expected.append("judge")
    expected.append("stop")
    assert_equal(loops.calls(), expected)


# Proves a path that has a file is not bound again, and the socket bound first still reads. Catches a bind that takes over a path
# another socket holds.
def test_a_socket_path_that_is_taken_cannot_be_bound_again() raises:
    var scratch = Scratch.new("start-doubles-path")
    if bind_refused_here("a socket path that is taken cannot be bound again", scratch.join("n.sock")):
        return
    var first = DatagramReceiver.bind_path(scratch.join("n.sock"))
    var failed = False
    var message = String()
    try:
        _ = DatagramReceiver.bind_path(scratch.join("n.sock"))
    except e:
        failed = True
        message = String(e)
    assert_true(failed, "the second bind fails")
    assert_true(message.byte_length() > 0)
    _send(first, "still here")
    assert_equal(first.recv(), "still here")
    _ = scratch.path  # the directory goes with its last use: keep it until here


# Proves an abstract name that is taken is not bound again, and the socket bound first still reads. Catches a bind that shares an
# abstract name.
def test_an_abstract_name_that_is_taken_cannot_be_bound_again() raises:
    if linux_only_here("an abstract name that is taken cannot be bound again", "an abstract notify socket exists on Linux only"):
        return
    var scratch = Scratch.new("start-doubles-abstract")
    var name = "hostkeeper-test-" + String(scratch.path).replace("/", "-")
    var first = DatagramReceiver.bind_abstract(name)
    var failed = False
    var message = String()
    try:
        _ = DatagramReceiver.bind_abstract(name)
    except e:
        failed = True
        message = String(e)
    assert_true(failed, "the second bind fails")
    assert_true(message.byte_length() > 0)
    _send(first, "still here")
    assert_equal(first.recv(), "still here")
    assert_true(Bool(lstat(scratch.path)))


# Proves datagrams that were queued together come out one at a time and in the order they were sent, whichever of `try_recv` and
# `recv` takes them, and that `try_recv` answers `None` once all are read. Catches a receiver that loses the datagrams it read
# behind the first, or gives them out of order.
def test_datagrams_read_together_are_given_out_one_by_one_in_order() raises:
    var scratch = Scratch.new("start-doubles-queue")
    if bind_refused_here("datagrams read together are given out one by one in order", scratch.join("q.sock")):
        return
    var socket = DatagramReceiver.bind_path(scratch.join("q.sock"))
    _send(socket, "one")
    _send(socket, "two")
    _send(socket, "three")
    _send(socket, "four")
    var first = socket.try_recv()
    assert_true(Bool(first))
    assert_equal(first.value(), "one")
    assert_equal(socket.recv(), "two")
    var third = socket.try_recv()
    assert_true(Bool(third))
    assert_equal(third.value(), "three")
    assert_equal(socket.recv(), "four")
    assert_false(Bool(socket.try_recv()))
    _ = scratch.path  # the directory goes with its last use: keep it until here


# Proves a datagram the size of the marker that is not the marker is given out as sent, and one that is the marker is never given
# out: `recv` skips it. Catches a receiver that takes any datagram of the marker's length for its marker, or hands the marker to a
# test.
def test_only_the_marker_itself_is_kept_from_the_tests() raises:
    var scratch = Scratch.new("start-doubles-marker")
    if bind_refused_here("only the marker itself is kept from the tests", scratch.join("m.sock")):
        return
    var socket = DatagramReceiver.bind_path(scratch.join("m.sock"))
    var near = chr(0) + "hostkeeper-test-markeX"
    _send(socket, near)
    var got = socket.try_recv()
    assert_true(Bool(got))
    assert_equal(got.value(), near)
    _send(socket, chr(0) + "hostkeeper-test-marker")
    _send(socket, "after")
    assert_equal(socket.recv(), "after")
    _ = scratch.path  # the directory goes with its last use: keep it until here


# Proves `try_recv` on a socket whose file is gone fails with the error of the send, and does not wait for a datagram. Catches a
# receiver that hangs when it cannot reach itself.
def test_try_recv_fails_when_the_socket_file_is_gone() raises:
    var scratch = Scratch.new("start-doubles-gone")
    var path = scratch.join("g.sock")
    if bind_refused_here("try recv fails when the socket file is gone", path):
        return
    var socket = DatagramReceiver.bind_path(path)
    unlink(path)
    var failed = False
    var message = String()
    try:
        _ = socket.try_recv()
    except e:
        failed = True
        message = String(e)
    assert_true(failed, "try_recv fails")
    assert_equal(message, String(IoError.os(2)))
    _ = scratch.path  # the directory goes with its last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
