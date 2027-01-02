# =============================================================================
# test_device_run.mojo -- the device's end of a stream (`DeviceRun` of device.mojo) stepped by hand over the fake connection of a
# Mac: a write the device takes only in part, a device or a bridge that is gone.
# =============================================================================
#
# Ports: none. The Rust copies a Mac's bytes with two tokio tasks over the connection (`device.rs`), tested through the whole stream
# in test_stream.mojo; the Mojo `DeviceRun` is one step-driven object, and these cases are its own: what the tasks' `write_all` and
# `send().await` do when the connection takes few bytes, fails, or the bridge's queue is closed.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.channel import RECV_DISCONNECTED, RECV_OK, SEND_OK, Receiver, Sender, channel
from hostkeeper_coordinator_fleet.stream_port import DuplexConn

from hostkeeper_coordinator_console.device import DeviceRun
from hostkeeper_coordinator_console.dial import DialedConn
from hostkeeper_coordinator_console.testing_stream import bytes_of
from hostkeeper_coordinator_console.tool import AnyActivation


struct _Rig(Movable):
    """A device run over a connection of `capacity` bytes, the device's own end of it, and the bridge's two queue ends."""

    var run: DeviceRun
    var device: DuplexConn
    var to_run: Sender
    var from_run: Receiver

    def __init__(out self, capacity: Int):
        var ours = DuplexConn(capacity)
        self.device = ours.peer()
        var down = channel(1)
        var up = channel(1)
        self.to_run = down[0].copy()
        self.from_run = up[1].copy()
        self.run = DeviceRun(Optional[AnyActivation](), Optional[DialedConn](DialedConn(ours^)), up[0].copy(), down[1].copy())


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


# Proves: a message the connection takes only in part is written over the next steps, in order and whole: a connection that holds 4
# bytes is given "0123456789" and the device reads it as 4, 4 and 2 bytes.
# Catches: a write that drops what the connection did not take, and one that writes a message twice.
def test_a_message_the_connection_takes_in_part_is_written_in_the_next_steps() raises:
    var rig = _Rig(4)
    assert_equal(rig.to_run.try_send(bytes_of("0123456789")), SEND_OK)
    var heard = List[UInt8]()
    for _ in range(3):
        rig.run.step()
        var got = rig.device.try_read(heard, 16)
        assert_true(got > 0)
    assert_equal(_text(heard), "0123456789")
    rig.run.step()
    assert_false(rig.run.over)


# Proves: a connection that fails at a write ends the device's end (the bridge finds its queue closed), and a step after the end
# moves nothing.
# Catches: a failed write that leaves the stream running on a dead device.
def test_a_device_that_fails_at_a_write_ends_the_run() raises:
    var rig = _Rig(16)
    rig.device.close()
    assert_equal(rig.to_run.try_send(bytes_of("typed")), SEND_OK)
    rig.run.step()
    assert_true(rig.run.over)
    var message = List[UInt8]()
    assert_equal(rig.from_run.try_recv(message), RECV_DISCONNECTED)
    rig.run.step()
    assert_true(rig.run.over)


# Proves: a connection that fails at a read ends the device's end.
# Catches: a failed read taken for a quiet device.
def test_a_device_that_fails_at_a_read_ends_the_run() raises:
    var rig = _Rig(16)
    rig.run.conn.value().close()
    rig.run.step()
    assert_true(rig.run.over)
    var message = List[UInt8]()
    assert_equal(rig.from_run.try_recv(message), RECV_DISCONNECTED)


# Proves: bytes the device says while the bridge's queue is closed end the device's end, and nothing is queued for the bridge.
# Catches: a device read that is kept for ever for a bridge that is gone.
def test_a_bridge_that_is_gone_ends_the_run_at_the_next_read() raises:
    var rig = _Rig(16)
    var said = bytes_of("hello")
    assert_equal(rig.device.try_write(Span(said)), 5)
    rig.from_run.close()
    rig.run.step()
    assert_true(rig.run.over)
    var message = List[UInt8]()
    assert_equal(rig.from_run.try_recv(message), RECV_DISCONNECTED)


# Proves: what the device says reaches the bridge's queue as one message.
# Catches: a read that is lost before it is queued.
def test_what_the_device_says_reaches_the_bridge() raises:
    var rig = _Rig(16)
    var said = bytes_of("hello")
    assert_equal(rig.device.try_write(Span(said)), 5)
    rig.run.step()
    var message = List[UInt8]()
    assert_equal(rig.from_run.try_recv(message), RECV_OK)
    assert_equal(_text(message), "hello")
    assert_false(rig.run.over)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
