# =============================================================================
# serve_dhcp.mojo -- the DHCP sockets of a run: each datagram is answered by `Server.on_dhcp` in a job of its own (a proxy
# answer reads the coordinator first), and its answer is sent from the socket it came in on: a proxy offer to
# `--dhcp-reply-to` (the limited broadcast address and the client port, 68, by default), a proxy ACK to the address and port
# the REQUEST came from. Router mode sends nothing.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/dhcp.rs, the part that answers one datagram. The loop that receives them is in
# `serve.mojo` (`_Listener`), with the other listeners.
# =============================================================================

from libc.udp_socket import UdpEndpoint, udp_send_to

from hostkeeper_pxe_packets.dhcp import Port, ReplyTo

from hostkeeper_pxe.serve_server import Server


def answer(server: Server, fd: Int32, port: Port, reply_to: UdpEndpoint, bytes: List[UInt8], from_: UdpEndpoint):
    """Answers the datagram `bytes` from `from_`, which came in on `port`, from the socket `fd`."""
    var reply = server.on_dhcp(port, bytes)
    if not reply:
        return
    var to = from_
    if reply.value().to == ReplyTo.BROADCAST:
        to = reply_to
    try:
        _ = udp_send_to(fd, Span(reply.value().bytes), to)
    except error:
        server.log().line(String("dhcp: the answer to ", to, " could not be sent: ", error))
