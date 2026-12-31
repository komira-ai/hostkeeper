# =============================================================================
# test_serve_sys.mojo -- the socket calls of `serve` that komira's `libc` and `async_rt` have no spelling for, and the
# close of the test kit's HTTP client (`serve_kit.http`) when it raises.
# =============================================================================
#
# Mojo-only: the Rust crate calls `socket2` and `std::net`. Every socket here is on 127.0.0.1, port 0.
# =============================================================================

from std.ffi import ErrNo
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_io import try_io_accept
from async_rt.reactor.socket_setup import (
    bind_inet,
    close_fd,
    getsockname_port,
    inet_loopback_be,
    listen_socket,
    socket_tcp_nonblocking,
    wait_readable,
)
from libc.udp_socket import Ipv4Address, UdpEndpoint

from hostkeeper_pxe.serve_kit import GUARD_MS, a_closed_tcp_port, http
from hostkeeper_pxe.serve_sys import (
    bind_to_device,
    current_pid,
    peer_of,
    recv_some,
    send_some,
    tcp_connect,
    wait_writable,
)
from hostkeeper_pxe.testing import bytes_of

comptime LOOPBACK = 0x7F000001


def listener() raises -> Tuple[Int32, Int]:
    """A TCP listener on 127.0.0.1, port 0: its descriptor and its port."""
    var fd = socket_tcp_nonblocking()
    bind_inet(fd, inet_loopback_be(), 0)
    listen_socket(fd, 4)
    return (fd, Int(getsockname_port(fd)))


def test_a_connection_is_seen_from_both_ends_and_bytes_pass_between_them() raises:
    """Proves that `tcp_connect` reaches a listener on 127.0.0.1, that `peer_of` gives the address and the port of the other
    end, that `send_some` and `recv_some` pass the bytes without waiting, that `recv_some` of nothing is the would-block
    errno and of a closed stream is no bytes with errno 0, and that a socket is writable. Catches a client address read in
    the wrong byte order, and a read that waits where the server must not."""
    var bound = listener()
    var client = tcp_connect(LOOPBACK, bound[1])
    assert_true(client >= 0)
    assert_true(wait_readable(bound[0], -1, 5000))
    var accepted = try_io_accept(bound[0])
    assert_true(accepted.is_ready())
    var server = accepted.value()
    var peer = peer_of(Int32(server))
    assert_true(Bool(peer))
    assert_equal(peer.value()[0], LOOPBACK)
    assert_true(peer.value()[1] > 0)
    assert_true(wait_writable(client, 1000))
    var empty = recv_some(Int32(server), 16)
    assert_equal(len(empty[0]), 0)
    assert_equal(empty[1], 11)
    var hello = List[UInt8]()
    hello.append(104)
    hello.append(105)
    assert_equal(send_some(client, Span(hello)), 2)
    assert_true(wait_readable(Int32(server), -1, 5000))
    var got = recv_some(Int32(server), 16)
    assert_equal(got[1], 0)
    assert_equal(len(got[0]), 2)
    assert_equal(Int(got[0][0]), 104)
    close_fd(client)
    assert_true(wait_readable(Int32(server), -1, 5000))
    var ended = recv_some(Int32(server), 16)
    assert_equal(len(ended[0]), 0)
    assert_equal(ended[1], 0)
    assert_true(send_some(Int32(server), Span(hello)) != 0)
    close_fd(Int32(server))
    close_fd(bound[0])


def test_a_closed_port_and_a_bad_descriptor_fail_with_their_errno() raises:
    """Proves that a connect to a port nothing listens on is the negated errno, that `peer_of` of a descriptor that is no
    connection is nothing, and that `send_some` and `wait_writable` of a bad descriptor are an error and False. Catches a
    failure taken for a connection."""
    var port = a_closed_tcp_port()
    assert_true(tcp_connect(LOOPBACK, port) < 0)
    assert_false(Bool(peer_of(Int32(-1))))
    var one = List[UInt8]()
    one.append(1)
    assert_true(send_some(Int32(-1), Span(one)) < 0)
    assert_false(wait_writable(Int32(-1), 0))
    assert_true(bind_to_device(Int32(-1), "lo") != 0)


def test_a_socket_binds_to_an_interface_and_the_process_has_an_id() raises:
    """Proves that a TCP socket binds to the loopback interface by name (0), that a name no interface has is the kernel's
    ENODEV, which only a call of `SO_BINDTODEVICE` with the name and its length reaching the kernel gives, and that
    `current_pid` is the process's own, a positive number. Catches a bind to a device that is not applied (a wrong option, a
    wrong level, or a length that cuts the name), and a process id that is not one."""
    var fd = socket_tcp_nonblocking()
    # Linux has let a process without CAP_NET_RAW bind a socket that is not yet bound to an interface since 5.7, as
    # test_serve_sockets.mojo's bind of every socket to `lo` relies on too.
    assert_equal(bind_to_device(fd, "lo"), 0)
    close_fd(fd)
    var other = socket_tcp_nonblocking()
    assert_equal(bind_to_device(other, "hk-no-such-if0"), Int(ErrNo.ENODEV.value))
    close_fd(other)
    assert_true(current_pid() > 0)


def test_the_kits_http_client_closes_its_connection_when_it_raises() raises:
    """Proves that `serve_kit.http` closes its connection when it raises after connecting. Against a listener that takes the
    request and never answers, the call raises its guard's error. The server's end of that connection then reads the whole
    request and then the end of the stream, which the kernel gives only once the client's descriptor is closed. Catches a
    descriptor left open when the call raises: then the server's end never sees the end of the stream and the read stops at
    its guard. The test waits out the client's guard (`GUARD_MS`) once; no assertion depends on how long anything takes."""
    var bound = listener()
    var raised = String()
    try:
        _ = http(UdpEndpoint(Ipv4Address.LOOPBACK, UInt16(bound[1])), "GET", "/never")
    except e:
        raised = String(e)
    assert_equal(raised, "the server sent no more and did not close")
    # The connection waits in the listener's queue: `http` connected, wrote its request and waited for an answer.
    assert_true(wait_readable(bound[0], -1, GUARD_MS))
    var accepted = try_io_accept(bound[0])
    assert_true(accepted.is_ready())
    var server = Int32(accepted.value())
    var request = List[UInt8]()
    var ended = False
    while wait_readable(server, -1, GUARD_MS):
        var got = recv_some(server, 4096)
        if got[1] == 11 or got[1] == 4:
            continue
        assert_equal(got[1], 0)
        if len(got[0]) == 0:
            ended = True
            break
        request.extend(got[0].copy())
    close_fd(server)
    close_fd(bound[0])
    assert_true(ended, "the client's end of the connection is still open")
    var line = bytes_of("GET /never HTTP/1.1\r\n")
    assert_true(len(request) > len(line))
    assert_true(List[UInt8](Span(request)[0 : len(line)]) == line)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
