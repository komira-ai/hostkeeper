# =============================================================================
# test_tftp_transfer.mojo -- the transfer of one file: block numbering and the final short block (RFC 1350), option
# negotiation (RFC 2347), duplicate ACKs, timeouts and the client's errors.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/tests/packets/tftp_transfer.rs (blocks_are_numbered_from_one_and_the_last_is_short,
# a_whole_number_of_blocks_ends_with_an_empty_block, options_are_answered_with_an_oack_before_block_one,
# a_duplicate_or_stray_ack_sends_nothing, a_timeout_sends_the_last_packet_again_until_it_gives_up,
# the_client_error_or_an_illegal_packet_ends_the_transfer, nothing_is_sent_after_the_last_ack,
# a_file_needing_more_than_65535_blocks_is_refused, a_data_packet_is_opcode_block_and_payload). The OACK and ERROR packets are
# written out byte for byte, as the Rust tests write them. No file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_pxe_packets.tftp_packet import DEFAULT_BLKSIZE, TftpOptions, data_packet
from hostkeeper_pxe_packets.tftp_refused import MAX_BLOCKS, Refused
from hostkeeper_pxe_packets.tftp_transfer import (
    MAX_RETRANSMITS,
    Aborted,
    Started,
    TftpSend,
    TransferStep,
    start_transfer,
)
from hostkeeper_pxe_packets.testkit import assert_bytes, bs, cat, slice_of, text


def _ack(block: Int) -> List[UInt8]:
    return bs(0, 4, block // 256, block % 256)


def _data(block: Int, start: Int, end: Int) -> TftpSend:
    return TftpSend.data(block, start, end)


def _oack(*pairs: String) -> TftpSend:
    """The OACK of the name and value pairs given: opcode 6, then each as NUL-terminated strings."""
    var out = bs(0, 6)
    for i in range(len(pairs)):
        out.extend(text(pairs[i]))
        out.append(0)
    return TftpSend.packet(out^)


def _options(blksize: Int, tsize: Bool) -> TftpOptions:
    """Options asking for block size `blksize` (none when negative) and, when `tsize`, the transfer size."""
    var size = Optional[Int]()
    if blksize >= 0:
        size = Optional[Int](blksize)
    return TftpOptions(size^, tsize)


def _start(options: TftpOptions, size: Int) raises -> Started:
    return start_transfer(options, size)


struct _Received(Copyable, Movable):
    var sent: List[TftpSend]
    var got: List[UInt8]

    def __init__(out self, var sent: List[TftpSend], var got: List[UInt8]):
        self.sent = sent^
        self.got = got^


def _receive(options: TftpOptions, file: List[UInt8]) raises -> _Received:
    """Every DATA a client acknowledging each block in turn receives, and the bytes they carry out of `file`; the transfer
    ends with `Done` on the last ACK."""
    var started = _start(options, len(file))
    var sent = List[TftpSend]()
    sent.append(started.first.copy())
    var got = List[UInt8]()
    var next = started.first.copy()
    while True:
        var reply = _ack(0)
        if next.kind == TftpSend.DATA:
            var payload = List[UInt8]()
            for i in range(next.start, next.end):
                payload.append(file[i])
            var packet = data_packet(next.block, payload)
            assert_bytes(
                slice_of(packet, 0, 4),
                bs(0, 3, next.block // 256, next.block % 256),
                "the DATA header",
            )
            for i in range(4, len(packet)):
                got.append(packet[i])
            reply = _ack(next.block)
        var step = started.transfer.on_packet(reply)
        if step.kind == TransferStep.SEND:
            sent.append(step.send.copy())
            next = step.send.copy()
        elif step.kind == TransferStep.DONE:
            break
        else:
            raise Error("unexpected " + String(step))
    return _Received(sent^, got^)


def _file(size: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for n in range(size):
        out.append(UInt8(n % 251))
    return out^


def test_blocks_are_numbered_from_one_and_the_last_is_short() raises:
    """Proves with no options a file goes in blocks of 512 numbered from 1, the last one short, and the blocks carry the
    file's bytes in order. Catches a block numbered from 0, and a transfer that ends without a short block, which the
    client waits on until it times out."""
    var file = _file(1300)
    var received = _receive(TftpOptions.none(), file)
    assert_equal(len(received.sent), 3)
    assert_equal(received.sent[0], _data(1, 0, 512))
    assert_equal(received.sent[1], _data(2, 512, 1024))
    assert_equal(received.sent[2], _data(3, 1024, 1300))
    assert_bytes(received.got, file, "the bytes received")


def test_a_whole_number_of_blocks_ends_with_an_empty_block() raises:
    """Proves a file whose size is a multiple of the block size ends with an empty block, and an empty file is one empty
    block. Catches a transfer of 1024 bytes that ends at block 2, which leaves the client waiting for a short block."""
    var file = List[UInt8](length=1024, fill=7)
    var received = _receive(TftpOptions.none(), file)
    assert_equal(len(received.sent), 3)
    assert_equal(received.sent[0], _data(1, 0, 512))
    assert_equal(received.sent[1], _data(2, 512, 1024))
    assert_equal(received.sent[2], _data(3, 1024, 1024))
    assert_bytes(received.got, file, "the bytes received")
    received = _receive(TftpOptions.none(), List[UInt8]())
    assert_equal(len(received.sent), 1)
    assert_equal(received.sent[0], _data(1, 0, 0))
    assert_equal(len(received.got), 0)


def test_options_are_answered_with_an_oack_before_block_one() raises:
    """Proves options asked for are answered with an OACK of the values taken, block 1 follows its ACK 0, and blocks are
    of the negotiated size. Catches an OACK that names the size the client asked for rather than the size taken, and
    blocks of 512 after a negotiated size."""
    var file = List[UInt8](length=3000, fill=1)
    var received = _receive(_options(1468, True), file)
    assert_equal(len(received.sent), 4)
    assert_equal(received.sent[0], _oack("blksize", "1468", "tsize", "3000"))
    assert_equal(received.sent[1], _data(1, 0, 1468))
    assert_equal(received.sent[2], _data(2, 1468, 2936))
    assert_equal(received.sent[3], _data(3, 2936, 3000))
    assert_bytes(received.got, file, "the bytes received")
    var only_tsize = _receive(_options(-1, True), file)
    assert_equal(only_tsize.sent[0], _oack("tsize", "3000"))
    assert_equal(only_tsize.sent[1], _data(1, 0, DEFAULT_BLKSIZE))
    var started = _start(_options(1024, False), 3000)
    assert_equal(started.first, _oack("blksize", "1024"))
    assert_equal(started.transfer.blksize(), 1024)


def test_a_duplicate_or_stray_ack_sends_nothing() raises:
    """Proves a duplicate ACK, an ACK of a block not yet sent and an ACK 0 after the OACK was answered send nothing, and
    the awaited ACK moves the transfer on. Catches the Sorcerer's Apprentice syndrome of RFC 1123, every block sent
    twice."""
    var started = _start(_options(512, False), 2000)
    assert_equal(started.transfer.on_packet(_ack(1)), TransferStep.wait(), "an ACK of a block not sent")
    assert_equal(started.transfer.on_packet(_ack(0)), TransferStep.of_send(_data(1, 0, 512)))
    assert_equal(started.transfer.on_packet(_ack(0)), TransferStep.wait(), "ACK 0 again")
    assert_equal(started.transfer.on_packet(_ack(1)), TransferStep.of_send(_data(2, 512, 1024)))
    assert_equal(started.transfer.on_packet(_ack(1)), TransferStep.wait(), "ACK 1 again")
    assert_equal(started.transfer.on_packet(_ack(3)), TransferStep.wait(), "an ACK ahead")
    assert_equal(started.transfer.on_packet(_ack(2)), TransferStep.of_send(_data(3, 1024, 1536)))


def test_a_timeout_sends_the_last_packet_again_until_it_gives_up() raises:
    """Proves a timeout sends the last packet again, up to `MAX_RETRANSMITS` times, then gives up, an acknowledged block
    starts the count again, and a transfer that is over answers nothing. Catches a transfer that never gives up, and one
    that gives up before the count."""
    var started = _start(_options(-1, True), 600)
    for _ in range(MAX_RETRANSMITS):
        assert_equal(started.transfer.on_timeout(), TransferStep.of_send(started.first.copy()))
    assert_equal(started.transfer.on_packet(_ack(0)), TransferStep.of_send(_data(1, 0, 512)))
    for _ in range(MAX_RETRANSMITS):
        assert_equal(started.transfer.on_timeout(), TransferStep.of_send(_data(1, 0, 512)))
    assert_equal(started.transfer.on_timeout(), TransferStep.of_aborted(Aborted.gave_up()))
    assert_equal(started.transfer.on_timeout(), TransferStep.wait(), "over")
    assert_equal(started.transfer.on_packet(_ack(1)), TransferStep.wait(), "over")


def test_the_client_error_or_an_illegal_packet_ends_the_transfer() raises:
    """Proves the client's ERROR ends the transfer with its code and message (what is not printable ASCII replaced), and a
    packet that is neither ACK nor ERROR ends it with the illegal-operation ERROR packet. Catches a control character
    passed to the log, an ERROR with no message refused, and a short or doubled ACK taken for a real one."""
    var started = _start(TftpOptions.none(), 100)
    var error = bs(0, 5, 0, 8)
    error.extend(text("no"))
    error.append(7)
    error.extend(text("thanks"))
    error.append(0)
    error.extend(text("trailing"))
    assert_equal(started.transfer.on_packet(error), TransferStep.of_aborted(Aborted.client_error(8, "no?thanks")))
    assert_equal(started.transfer.on_packet(_ack(1)), TransferStep.wait(), "over")
    var silent = _start(TftpOptions.none(), 100)
    assert_equal(
        silent.transfer.on_packet(bs(0, 5, 0, 0)),
        TransferStep.of_aborted(Aborted.client_error(0, String())),
        "an ERROR with no message",
    )
    var illegal = bs(0, 5, 0, 4)
    illegal.extend(text("illegal TFTP operation"))
    illegal.append(0)
    var packets = List[List[UInt8]]()
    packets.append(bs(0, 3, 0, 1, 9))
    packets.append(bs(0, 4, 0))
    packets.append(cat(_ack(1), _ack(1)))
    packets.append(List[UInt8]())
    packets.append(bs(0, 1))
    for i in range(len(packets)):
        var each = _start(TftpOptions.none(), 100)
        assert_equal(
            each.transfer.on_packet(packets[i]),
            TransferStep.of_aborted(Aborted.illegal(illegal.copy())),
            "packet " + String(i),
        )


def test_nothing_is_sent_after_the_last_ack() raises:
    """Proves the last ACK ends the transfer, and nothing is sent after it, for a packet or a timeout. Catches a block
    sent past the end."""
    var started = _start(TftpOptions.none(), 10)
    assert_equal(started.transfer.on_packet(_ack(1)), TransferStep.done())
    assert_equal(started.transfer.on_packet(_ack(1)), TransferStep.wait())
    assert_equal(started.transfer.on_timeout(), TransferStep.wait())


def test_a_file_needing_more_than_65535_blocks_is_refused() raises:
    """Proves a file of `MAX_BLOCKS` blocks (the last short) is served, and one byte more, which would need block 65536,
    is refused as too large rather than numbered past 65535. Catches a block number that wraps to 0."""
    var blksize = DEFAULT_BLKSIZE
    var fits = MAX_BLOCKS * blksize - 1
    var started = _start(TftpOptions.none(), fits)
    var last = TransferStep.wait()
    for block in range(1, MAX_BLOCKS + 1):
        last = started.transfer.on_packet(_ack(block))
        if block < MAX_BLOCKS:
            var start = block * blksize
            assert_true(
                last == TransferStep.of_send(_data(block + 1, start, min(start + blksize, fits))),
                String(last),
            )
    assert_equal(last, TransferStep.done())
    var too_large = fits + 1
    var refused = Optional[Refused]()
    try:
        _ = start_transfer(TftpOptions.none(), too_large)
    except e:
        refused = Optional[Refused](e.copy())
    assert_true(Bool(refused))
    assert_equal(refused.value(), Refused.too_large(too_large, DEFAULT_BLKSIZE))


def test_a_data_packet_is_opcode_block_and_payload() raises:
    """Proves a DATA packet is the opcode 3, the block number and the payload. Catches a block number written low byte
    first, and a block 65535 that is not two 0xff bytes."""
    assert_bytes(data_packet(0x0102, text("abc")), bs(0, 3, 1, 2, 97, 98, 99), "block 258")
    assert_bytes(data_packet(65535, List[UInt8]()), bs(0, 3, 0xFF, 0xFF), "block 65535")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
