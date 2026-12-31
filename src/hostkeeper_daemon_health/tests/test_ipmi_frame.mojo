# =============================================================================
# test_ipmi_frame.mojo -- the bytes the Linux IPMI device takes and gives: the request block, the address, the receive block.
# =============================================================================
#
# New in the Mojo port (docs/design/mojo-hostkeeper.md, the IPMI row): the Rust leaves the framing to `ipmi_rs::File`, so it has
# no test of it. These assert every field of the `ipmi_req` of a request and of the `ipmi_recv` of an answer, both buffers, and
# the short and odd answers, as pure functions of bytes: no device is opened.
# Not ported: none (there is no Rust test of the framing).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_health.ipmi_frame import (
    ADDR_LEN,
    RECV_BLOCK_LEN,
    RECV_DATA_LEN,
    SEND_BLOCK_LEN,
    bmc_address,
    bytes_text,
    decode_recv,
    encode_send,
    new_recv_frame,
)
from hostkeeper_daemon_health.testing_ipmi import bytes_of


def _u16(bytes: List[UInt8], at: Int) -> Int:
    return Int(bytes[at]) | (Int(bytes[at + 1]) << 8)


def _u32(bytes: List[UInt8], at: Int) -> Int:
    return _u16(bytes, at) | (_u16(bytes, at + 2) << 16)


def _all_zero(bytes: List[UInt8], from_at: Int, to_at: Int) -> Bool:
    for i in range(from_at, to_at):
        if bytes[i] != 0:
            return False
    return True


def _put_u16(mut bytes: List[UInt8], at: Int, value: Int):
    bytes[at] = UInt8(value & 0xFF)
    bytes[at + 1] = UInt8(value >> 8)


def _decode_error(block: List[UInt8], data: List[UInt8]) -> Optional[IoError]:
    try:
        _ = decode_recv(block, data)
    except e:
        return Optional[IoError](e.copy())
    return Optional[IoError]()


# Proves the `ipmi_req` of a request holds the address length, the message id, the network function, the command and the data
# length at the offsets of linux/ipmi.h, leaves both address slots zero for the call to fill, and gives the destination and the
# data as buffers of their own. Catches a field written at another offset, a length that is not the buffer's, or an address left
# in the block.
def test_the_send_block_holds_every_field_of_an_ipmi_req() raises:
    var data = bytes_of(0, 0, 0xA4, 0x01, 0, 0xFF)
    var frame = encode_send(0x0A, 0x43, data.copy(), 5)
    assert_equal(len(frame.block), SEND_BLOCK_LEN)
    assert_equal(SEND_BLOCK_LEN, 40)
    assert_true(_all_zero(frame.block, 0, 8), "the address of the destination is the call's")
    assert_equal(_u32(frame.block, 8), ADDR_LEN)
    assert_equal(_u32(frame.block, 12), 0)
    assert_equal(_u32(frame.block, 16), 5)
    assert_equal(_u32(frame.block, 20), 0)
    assert_equal(Int(frame.block[24]), 0x0A)
    assert_equal(Int(frame.block[25]), 0x43)
    assert_equal(_u16(frame.block, 26), 6)
    assert_true(_all_zero(frame.block, 28, 40), "padding and the address of the data are the call's")
    assert_true(frame.data == data)
    assert_true(frame.addr == bmc_address(0))
    var empty = encode_send(0x06, 0x01, List[UInt8](), 0)
    assert_equal(_u16(empty.block, 26), 0)
    assert_equal(len(empty.data), 0)


# Proves the destination is the BMC's system interface at the logical unit asked: type 0x0c, channel 0xf, the unit, one byte of
# padding, 8 bytes. Catches a destination of another type or channel, or the unit in the wrong byte.
def test_the_destination_is_the_bmcs_system_interface() raises:
    assert_true(bmc_address(0) == bytes_of(0x0C, 0, 0, 0, 0x0F, 0, 0, 0))
    assert_true(bmc_address(2) == bytes_of(0x0C, 0, 0, 0, 0x0F, 0, 2, 0))
    assert_equal(len(bmc_address(0)), ADDR_LEN)


# Proves a message id is held as the 64 bits of a C `long`, a negative one too, and read back as the same number. Catches a
# message id that is truncated, or a negative one that reads back as a large positive.
def test_a_message_id_is_a_64_bit_long_negative_or_not() raises:
    var minus_one = encode_send(0x06, 0x01, List[UInt8](), -1)
    for i in range(16, 24):
        assert_equal(Int(minus_one.block[i]), 0xFF)
    var big = encode_send(0x06, 0x01, List[UInt8](), 0x0102030405)
    assert_true(
        bytes_of(0x05, 0x04, 0x03, 0x02, 0x01, 0, 0, 0)
        == bytes_of(
            Int(big.block[16]),
            Int(big.block[17]),
            Int(big.block[18]),
            Int(big.block[19]),
            Int(big.block[20]),
            Int(big.block[21]),
            Int(big.block[22]),
            Int(big.block[23]),
        )
    )
    var frame = new_recv_frame()
    for i in range(24, 32):
        frame.block[i] = 0xFF
    frame.block[32] = 0x0B
    frame.block[33] = 0x43
    _put_u16(frame.block, 34, 1)
    frame.data[0] = 0x00
    var response = decode_recv(frame.block, frame.data)
    assert_equal(Int(response.seq), -1)
    # The largest and the smallest 64-bit ids.
    for i in range(24, 31):
        frame.block[i] = 0xFF
    frame.block[31] = 0x7F
    assert_equal(decode_recv(frame.block, frame.data).seq, Int64.MAX)
    for i in range(24, 31):
        frame.block[i] = 0
    frame.block[31] = 0x80
    assert_equal(decode_recv(frame.block, frame.data).seq, Int64.MIN)


# Proves the receive frame is an `ipmi_recv` with the address length and the data length set and room for both, and the rest zero.
# Catches a receive that offers the driver no room, or a length that is not the buffer's.
def test_the_receive_block_offers_room_for_the_answer() raises:
    var frame = new_recv_frame()
    assert_equal(len(frame.block), RECV_BLOCK_LEN)
    assert_equal(RECV_BLOCK_LEN, 48)
    assert_equal(_u32(frame.block, 16), ADDR_LEN)
    assert_equal(_u16(frame.block, 34), RECV_DATA_LEN)
    assert_equal(RECV_DATA_LEN, 1024)
    assert_equal(len(frame.addr), ADDR_LEN)
    assert_equal(len(frame.data), RECV_DATA_LEN)
    assert_true(_all_zero(frame.block, 0, 16))
    assert_true(_all_zero(frame.block, 20, 34))
    assert_true(_all_zero(frame.block, 36, 48))


# Proves an answer is read from every field the driver sets: the message id, the network function and the command, and the first
# data-length bytes of the data buffer, the completion code first. Catches a field read from the wrong offset, or data past the
# length the driver reports kept.
def test_a_received_message_is_decoded_field_by_field() raises:
    var frame = new_recv_frame()
    frame.block[24] = 3
    frame.block[32] = 0x0B
    frame.block[33] = 0x43
    _put_u16(frame.block, 34, 3)
    frame.data[0] = 0x00
    frame.data[1] = 0xAA
    frame.data[2] = 0xBB
    frame.data[3] = 0xCC
    var response = decode_recv(frame.block, frame.data)
    assert_equal(Int(response.seq), 3)
    assert_equal(Int(response.netfn), 0x0B)
    assert_equal(Int(response.cmd), 0x43)
    assert_true(response.data == bytes_of(0x00, 0xAA, 0xBB))
    assert_equal(Int(response.cc()), 0)


# Proves a message whose network function is a request's (even) is refused as not a response, and one with no data (so no
# completion code) as not enough data, each with ipmi-rs's text. Catches a request read as an answer, or an empty answer read as a
# success.
def test_a_message_that_is_no_response_or_holds_no_completion_code_is_refused() raises:
    var frame = new_recv_frame()
    frame.block[32] = 0x0A
    _put_u16(frame.block, 34, 1)
    var not_a_response = _decode_error(frame.block, frame.data)
    assert_true(Bool(not_a_response))
    assert_equal(String(not_a_response.value()), "Error while creating response. NotAResponse")
    assert_equal(not_a_response.value().kind, IoError.OTHER)
    frame.block[32] = 0x0B
    _put_u16(frame.block, 34, 0)
    var empty = _decode_error(frame.block, frame.data)
    assert_true(Bool(empty))
    assert_equal(String(empty.value()), "Error while creating response. NotEnoughData")


# Proves a data length past the buffer the driver wrote into is cut to the buffer. Catches a read past the end of the data buffer.
def test_a_data_length_past_the_buffer_is_cut_to_the_buffer() raises:
    var frame = new_recv_frame()
    frame.block[32] = 0x0B
    _put_u16(frame.block, 34, 5000)
    var response = decode_recv(frame.block, frame.data)
    assert_equal(len(response.data), RECV_DATA_LEN)
    var short = bytes_of(0x00, 0x01)
    var response2 = decode_recv(frame.block, short)
    assert_true(response2.data == short)


# Proves the bytes of a message are written as Rust's `Debug` writes a `Vec<u8>`. Catches a message that names the wrong bytes.
def test_bytes_are_written_as_rust_writes_a_vec() raises:
    assert_equal(bytes_text(List[UInt8]()), "[]")
    assert_equal(bytes_text(bytes_of(1, 255)), "[1, 255]")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
