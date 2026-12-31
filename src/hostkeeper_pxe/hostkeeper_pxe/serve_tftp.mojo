# =============================================================================
# serve_tftp.mojo -- the TFTP of a run (RFC 1350, the options of RFC 2347): each read request is taken by
# `hostkeeper_pxe_packets` (`on_request`) against the names served, what router mode learned for the reader's address and,
# for `hostkeeper/boot.efi`, the record platforms read now; and each transfer runs in a job of its own, from a new socket at
# `--address` and a port of its own (the server's transfer id), as RFC 1350 has it.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tftp.rs. A refused request is answered with the TFTP error of its refusal, from
# that new socket, and logged with the reader's address. A transfer sends each packet again when its ACK does not come within
# `--tftp-timeout-ms`, up to `MAX_RETRANSMITS` times; a packet from another address or port is answered "unknown transfer ID"
# and changes nothing.
#
# Where this differs from the Rust: a transfer is one job of the fixed worker lane (`serve_pool.mojo`), where Rust spawns a
# task for each; it waits for the client's packet with `poll` on its socket and the run's stop descriptor, so a stop ends the
# transfer; the first packet of a transfer that gave up reads `the run stopped` when the stop ended it.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.udp_socket import UdpEndpoint, udp_bind, udp_recv_from, udp_send_to
from async_rt.reactor.socket_setup import wait_readable

from hostkeeper_config import debug_str
from hostkeeper_pxe_packets.arch import BootSets
from hostkeeper_pxe_packets.dhcp_learn import Lease
from hostkeeper_pxe_packets.mac_map import RecordPlatforms
from hostkeeper_pxe_packets.tftp import BOOT_EFI, FileSet, Target, TftpRead, on_request
from hostkeeper_pxe_packets.tftp_packet import (
    MAX_BLKSIZE,
    MAX_REQUEST,
    ErrorCode,
    data_packet,
    parse_request,
)
from hostkeeper_pxe_packets.tftp_refused import Refused
from hostkeeper_pxe_packets.tftp_transfer import Aborted, Transfer, TransferStep, TftpSend, start_transfer
from hostkeeper_steps._sys import IoError

from hostkeeper_pxe.serve_pool import Stop
from hostkeeper_pxe.serve_server import Content, Protocol, Server
from hostkeeper_pxe.serve_sockets import address_of, ipv4_of
from hostkeeper_pxe.serve_text import Why, tail

comptime MAX_DATAGRAM: Int = MAX_REQUEST + MAX_BLKSIZE
"""The most bytes read of one packet: a request, or a client's packet in a transfer."""


struct _Prepared(Movable):
    var name: String
    var content: Content
    var transfer: Transfer
    var first: TftpSend

    def __init__(out self, name: String, var content: Content, var transfer: Transfer, var first: TftpSend):
        self.name = name.copy()
        self.content = content^
        self.transfer = transfer^
        self.first = first^


def request(server: Server, bytes: List[UInt8], from_: UdpEndpoint, stop: Stop):
    """Answers one read request from `from_`."""
    var log = server.log()
    var address = UdpEndpoint(address_of(server.address()), 0)
    var socket: OwnedFd
    try:
        socket = udp_bind(address)
    except error:
        log.line(String("tftp ", from_, ": no transfer socket at ", address, ": ", error))
        return
    var prepared: _Prepared
    try:
        prepared = _prepare(server, bytes, from_)
    except refused:
        log.line(String("tftp ", from_, ": refused: ", refused))
        try:
            var answer = refused.packet()
            _ = udp_send_to(socket.raw(), Span(answer), from_)
        except:
            pass
        # The socket is closed once it is dropped, after its last use: here, once the answer was sent.
        _ = socket.is_valid()
        return
    var said: String
    try:
        _send_file(server, socket, from_, prepared.transfer, prepared.first, prepared.content, stop)
        said = String("sent ", prepared.name, " (", prepared.content.size(), " bytes)")
    except why:
        said = String(prepared.name, " not sent: ", why)
    log.line(String("tftp ", from_, ": ", said))


def _prepare(server: Server, bytes: List[UInt8], from_: UdpEndpoint) raises Refused -> _Prepared:
    """What the request `bytes` from `from_` reads, and its transfer started; or why it is refused."""
    var lease = server.lease(ipv4_of(from_.address))
    var boot_efi = False
    try:
        var parsed = parse_request(bytes)
        var wanted = parsed.name.copy()
        if wanted.byte_length() > 0 and wanted.as_bytes()[0] == 0x2F:
            wanted = tail(wanted, 1)
        boot_efi = wanted == BOOT_EFI
    except:
        pass
    var records = RecordPlatforms()
    if boot_efi:
        records = server.answers().record_platforms.copy()
    var read = on_request(bytes, server.tftp_files(), lease, records, server.boot())
    var name = String()
    var content = Optional[Content]()
    if read.target.kind == Target.FILE:
        name = read.target.name.copy()
        content = server.content(name, Protocol.TFTP)
    elif read.target.kind == Target.GENERATED:
        name = String(read.target.dir, "/", read.target.name)
        content = server.content(name, Protocol.TFTP)
    else:
        server.log().line(
            String(
                "tftp ",
                from_,
                ": ",
                BOOT_EFI,
                " is ",
                read.target.shim,
                " for ",
                read.target.mac,
                " (",
                read.target.platform,
                ")",
            )
        )
        name = read.target.shim.copy()
        content = server.shim(read.target.shim)
    # Every name the TFTP set takes reads a content; a name that did not would be refused as not served.
    if not content:
        raise Refused.unknown(name)
    var started = start_transfer(read.options, Int(content.value().size()))
    return _Prepared(name, content.take(), started.transfer.copy(), started.first.copy())


def _send_file(
    server: Server,
    socket: OwnedFd,
    client: UdpEndpoint,
    mut transfer: Transfer,
    first: TftpSend,
    content: Content,
    stop: Stop,
) raises Why:
    """Runs `transfer` of `content` to `client`, whose first packet is `first`, to its end. Raises why it did not end well."""
    var timeout_ms = server.tftp_timeout_ms()
    var buffer = List[UInt8](length=MAX_DATAGRAM, fill=UInt8(0))
    var step = TransferStep.of_send(first.copy())
    while True:
        if step.kind == TransferStep.SEND:
            var packet: List[UInt8]
            if step.send.kind == TftpSend.PACKET:
                packet = step.send.bytes.copy()
            else:
                var payload: List[UInt8]
                try:
                    payload = content.read(UInt64(step.send.start), step.send.end - step.send.start)
                except e:
                    raise Why(String("the file could not be read: ", e))
                packet = data_packet(step.send.block, payload)
            try:
                _ = udp_send_to(socket.raw(), Span(packet), client)
            except e:
                raise Why(String("a packet could not be sent: ", e))
        elif step.kind == TransferStep.DONE:
            return
        elif step.kind == TransferStep.ABORTED:
            if step.aborted.kind == Aborted.CLIENT_ERROR:
                raise Why(String("the client sent error ", step.aborted.code, ": ", debug_str(step.aborted.message)))
            if step.aborted.kind == Aborted.ILLEGAL:
                try:
                    _ = udp_send_to(socket.raw(), Span(step.aborted.bytes), client)
                except:
                    pass
                raise Why(String("the client sent a packet that is neither an ACK nor an ERROR"))
            raise Why(String("the client stopped acknowledging"))
        step = _next(socket, client, transfer, buffer, timeout_ms, stop)


def _next(
    socket: OwnedFd,
    client: UdpEndpoint,
    mut transfer: Transfer,
    mut buffer: List[UInt8],
    timeout_ms: Int,
    stop: Stop,
) raises Why -> TransferStep:
    """The step after the next packet of the client, or after `timeout_ms` of silence. A packet from another address is
    answered "unknown transfer ID" and does not end the wait; a receive that fails counts as a timeout, so a socket that
    keeps failing ends the transfer after its retransmits."""
    while True:
        if stop.requested():
            raise Why(String("the run stopped"))
        var ready = False
        try:
            ready = wait_readable(socket.raw(), stop.fd(), timeout_ms)
        except:
            return transfer.on_timeout()
        if not ready:
            return transfer.on_timeout()
        if stop.requested():
            raise Why(String("the run stopped"))
        try:
            var got = udp_recv_from(socket.raw(), Span(buffer))
            if got.sender == client:
                var packet = List[UInt8]()
                for i in range(got.byte_count):
                    packet.append(buffer[i])
                return transfer.on_packet(packet)
            try:
                var unknown = ErrorCode.UNKNOWN_TID.packet()
                _ = udp_send_to(socket.raw(), Span(unknown), got.sender)
            except:
                pass
        except:
            return transfer.on_timeout()
