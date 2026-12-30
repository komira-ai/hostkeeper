# =============================================================================
# test_ipmi.mojo -- the claims' request and the health look's table of requests, each sent to a scripted connection, never to a
# device.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/ipmi_tests.rs, whole but the last (6 of 7 tests): a_bmc_that_answers_gives_its_answer_byte_for_byte,
# a_refusal_is_its_code_and_no_answer_is_an_error, the_request_is_get_lan_configuration_parameters_to_the_bmc,
# the_answer_is_the_completion_code_then_the_data, the_health_look_sends_only_reads and
# a_request_of_the_table_is_sent_as_encoded_and_answered_byte_for_byte. The seventh, no_device_is_not_found, is in
# `test_ipmi_device.mojo` with the tests of the device.
# Not ported: none.
#
# New in the Mojo port: the Debug text of each request of the table, which the Rust derives.
#
# Where the Mojo differs from the Rust: the scripted connection is `testing_ipmi.ScriptedConnection`, which keeps the requests it
# is sent as `IpmiRequest`s (the Rust also keeps whether each went to the BMC on logical unit 0: every request of this port does,
# and the frame's address, in `test_ipmi_frame.mojo`, says so); an error is told by the text of its `IoError` (Rust's
# `ErrorKind::TimedOut` writes `timed out`, `InvalidData` `invalid data`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_health.ipmi import (
    NETFN_APP,
    NETFN_STORAGE,
    BmcRequest,
    answer,
    ask_lan,
    exchange,
    lan_request,
)
from hostkeeper_daemon_health.ipmi_frame import IpmiRequest, IpmiResponse
from hostkeeper_daemon_health.ipmi_lan import parse_lan_mac
from hostkeeper_daemon_health.testing_ipmi import ScriptedConnection, bytes_of


def _lan_error(mut connection: ScriptedConnection, channel: UInt8, parameter: UInt8) -> Optional[IoError]:
    """The error asking `Get LAN Configuration Parameters` of `connection` gives, none when it answers."""
    try:
        _ = ask_lan(connection, channel, parameter)
    except e:
        return Optional[IoError](e.copy())
    return Optional[IoError]()


def _exchange_error(mut connection: ScriptedConnection, request: BmcRequest) -> Optional[IoError]:
    try:
        _ = exchange(connection, request)
    except e:
        return Optional[IoError](e.copy())
    return Optional[IoError]()


# Proves a connection that answers gives its answer byte for byte, completion code first, to one request, Transport (0x0C)
# command 0x02 with `[channel, parameter, 0, 0]`. Catches a reader whose exchange with the BMC never returns the BMC's answer, sends
# another request than `Get LAN Configuration Parameters` for the channel and parameter asked, or returns the answer without its
# completion code.
def test_a_bmc_that_answers_gives_its_answer_byte_for_byte() raises:
    var raw = bytes_of(0x00, 0x11, 0x0C, 0xC4, 0x7A, 0x00, 0x00, 0x01)
    var bmc = ScriptedConnection.answering(raw)
    assert_true(ask_lan(bmc, 2, 5) == raw)
    assert_equal(len(bmc.asked), 1)
    assert_true(bmc.asked[0] == IpmiRequest(0x0C, 0x02, bytes_of(2, 5, 0, 0)))
    var mac = parse_lan_mac(ask_lan(bmc, 2, 5))
    assert_true(Bool(mac))
    assert_equal(mac.value(), "0c:c4:7a:00:00:01")
    assert_equal(len(bmc.asked), 2, "each question is one request")


# Proves a refusal is its completion code alone, which claims no MAC, and no answer is an error after the request was sent, and an
# empty answer is an error. Catches a refusal turned into an error, or a BMC that answers nothing turned into an empty answer.
def test_a_refusal_is_its_code_and_no_answer_is_an_error() raises:
    var refusing = ScriptedConnection.answering(bytes_of(0xC1))
    var refused = ask_lan(refusing, 1, 5)
    assert_true(refused == bytes_of(0xC1))
    assert_false(Bool(parse_lan_mac(refused)))

    var silent = ScriptedConnection.silent()
    var no_answer = _lan_error(silent, 1, 5)
    assert_true(Bool(no_answer))
    assert_equal(String(no_answer.value()), "timed out")
    assert_equal(len(silent.asked), 1)
    assert_true(silent.asked[0] == IpmiRequest(0x0C, 0x02, bytes_of(1, 5, 0, 0)))

    var empty = ScriptedConnection.answering(List[UInt8]())
    var invalid = _lan_error(empty, 1, 5)
    assert_true(Bool(invalid))
    assert_equal(invalid.value().kind, IoError.INVALID_DATA)
    assert_equal(String(invalid.value()), "invalid data")


# Proves the request is network function 0x0C, command 0x02, with the channel and the parameter in that order and selectors 0.
# Catches the request sent to another network function or command than Transport's `Get LAN Configuration Parameters`, or with
# the channel and the parameter swapped or a selector other than 0.
def test_the_request_is_get_lan_configuration_parameters_to_the_bmc() raises:
    var request = lan_request(3, 5)
    assert_equal(Int(request.netfn), 0x0C)
    assert_equal(Int(request.cmd), 0x02)
    assert_true(request.data == bytes_of(3, 5, 0, 0))
    assert_equal(
        String(request), "IpmiRequest { netfn: 12, cmd: 2, data: [3, 5, 0, 0] }"
    )


# Proves the port's answer is the completion code first, then every byte of the data. Catches the completion code dropped from the
# answer, or the data cut or reordered.
def test_the_answer_is_the_completion_code_then_the_data() raises:
    var raw = bytes_of(0x00, 0x11, 0x0C, 0xC4, 0x7A, 0x00, 0x00, 0x01)
    var made = IpmiResponse.of(0x0D, 0x02, raw.copy(), 0)
    assert_true(Bool(made))
    assert_true(answer(made.value()) == raw)
    assert_equal(Int(made.value().cc()), 0)
    assert_true(made.value().body() == bytes_of(0x11, 0x0C, 0xC4, 0x7A, 0x00, 0x00, 0x01))
    var refused = IpmiResponse.of(0x0D, 0x02, bytes_of(0xC1), 0)
    assert_true(answer(refused.value()) == bytes_of(0xC1))
    assert_equal(Int(refused.value().cc()), 0xC1)
    assert_equal(len(refused.value().body()), 0)
    assert_false(Bool(IpmiResponse.of(0x0D, 0x02, List[UInt8](), 0)), "no completion code is no response")


def _every_request() -> List[BmcRequest]:
    var out = List[BmcRequest]()
    out.append(BmcRequest.device_id())
    out.append(BmcRequest.sel_info())
    out.append(BmcRequest.sel_entry(0x01A4))
    out.append(BmcRequest.sdr_info())
    out.append(BmcRequest.sdr(0x0102))
    return out^


def _contains(values: List[Int], wanted: Int) -> Bool:
    for i in range(len(values)):
        if values[i] == wanted:
            return True
    return False


# Proves every request of the health look's table is encoded as the command it names, with its record id least significant byte
# first and reservation 0, offset 0 and the whole record, and that none is a command that changes the BMC's logs. Catches a request
# encoded as another command than the one it names, with its record id in the wrong byte order, or with a reservation, an offset or
# a length other than 0, 0 and the whole record; and catches the table growing a request that reserves, clears, deletes, adds or
# sets: the branches below name every kind, so a new one is judged here, and none of the commands that change the BMC's logs is any
# request's.
def test_the_health_look_sends_only_reads() raises:
    # Reserve, Add, Partial Add, Delete, Clear and Set Time of the SEL; Reserve, Add, Partial Add, Delete and Clear of the SDR
    # repository.
    var writes: List[Int] = [0x42, 0x44, 0x45, 0x46, 0x47, 0x49, 0x22, 0x24, 0x25, 0x26, 0x27]
    var requests = _every_request()
    for i in range(len(requests)):
        var request = requests[i].copy()
        var command = request.command()
        var netfn = Int(command[0])
        var cmd = Int(command[1])
        var data = request.data()
        var label = String(request)
        if request.kind == BmcRequest.DEVICE_ID:
            assert_equal(netfn, 0x06, label)
            assert_equal(cmd, 0x01, label)
            assert_equal(len(data), 0, label)
        elif request.kind == BmcRequest.SEL_INFO:
            assert_equal(netfn, 0x0A, label)
            assert_equal(cmd, 0x40, label)
            assert_equal(len(data), 0, label)
        elif request.kind == BmcRequest.SEL_ENTRY:
            assert_equal(netfn, 0x0A, label)
            assert_equal(cmd, 0x43, label)
            assert_true(data == bytes_of(0, 0, 0xA4, 0x01, 0, 0xFF), label)
        elif request.kind == BmcRequest.SDR_INFO:
            assert_equal(netfn, 0x0A, label)
            assert_equal(cmd, 0x20, label)
            assert_equal(len(data), 0, label)
        else:
            assert_equal(netfn, 0x0A, label)
            assert_equal(cmd, 0x23, label)
            assert_true(data == bytes_of(0, 0, 0x02, 0x01, 0, 0xFF), label)
        var is_read = (netfn == Int(NETFN_APP) and cmd == 0x01) or (
            netfn == Int(NETFN_STORAGE) and not _contains(writes, cmd)
        )
        assert_true(is_read, label + " is not a read")


# Proves a request of the table is sent as encoded to the BMC and answered byte for byte, completion code first, and one that gets no
# answer is an error. Catches a request sent with its network function, command or data changed on the way, and the answer not
# returned completion code first.
def test_a_request_of_the_table_is_sent_as_encoded_and_answered_byte_for_byte() raises:
    var requests = _every_request()
    for i in range(len(requests)):
        var bmc = ScriptedConnection.answering(bytes_of(0x00, 0x51, 0x01))
        assert_true(exchange(bmc, requests[i]) == bytes_of(0x00, 0x51, 0x01))
        var command = requests[i].command()
        assert_equal(len(bmc.asked), 1)
        assert_true(bmc.asked[0] == IpmiRequest(command[0], command[1], requests[i].data()))
        assert_true(bmc.asked[0] == requests[i].message())
    var silent = ScriptedConnection.silent()
    var error = _exchange_error(silent, BmcRequest.device_id())
    assert_true(Bool(error))
    assert_equal(String(error.value()), "timed out")


# Proves each request of the table writes the text Rust's `Debug` gives it, and that two requests are equal when their kind and id
# are. Catches a message that names the wrong request.
def test_a_request_writes_its_rust_debug_text() raises:
    assert_equal(String(BmcRequest.device_id()), "DeviceId")
    assert_equal(String(BmcRequest.sel_info()), "SelInfo")
    assert_equal(String(BmcRequest.sel_entry(420)), "SelEntry(420)")
    assert_equal(String(BmcRequest.sdr_info()), "SdrInfo")
    assert_equal(String(BmcRequest.sdr(258)), "Sdr(258)")
    assert_true(BmcRequest.sel_entry(1) == BmcRequest.sel_entry(1))
    assert_true(BmcRequest.sel_entry(1) != BmcRequest.sel_entry(2))
    assert_true(BmcRequest.sel_entry(1) != BmcRequest.sdr(1))
    var response = IpmiResponse.of(0x0D, 0x02, bytes_of(0, 1), 7).value().copy()
    assert_equal(String(response), "IpmiResponse { seq: 7, netfn: 13, cmd: 2, data: [0, 1] }")
    assert_true(response == IpmiResponse(7, 0x0D, 0x02, bytes_of(0, 1)))
    assert_true(response != IpmiResponse(8, 0x0D, 0x02, bytes_of(0, 1)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
