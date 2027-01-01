# =============================================================================
# test_ipmi_device.mojo -- the host's BMC behind the Linux IPMI device: a path that names nothing, a file that is no device, the
# wait for an answer on a clock a test moves, and the numbers of the two requests the device takes.
# =============================================================================
#
# The port of the last test of crates/hostkeeper-daemon/src/ipmi_tests.rs (1 test): no_device_is_not_found.
# The other six tests of that file are in `test_ipmi.mojo`. Two tests of crates/hostkeeper-daemon/tests/bmc_claim.rs are ported
# here too: the_hosts_bmc_is_behind_dev_ipmi0 (in no_device_is_not_found's assertions on `IPMI_DEVICE` and `DevIpmi.host()`) and
# a_path_with_no_ipmi_device_behind_it_answers_nothing (in no_device_is_not_found and a_file_that_is_no_ipmi_device_refuses_the_request).
# Not ported: the other four tests of bmc_claim.rs, enrollment's claims (step H18):
# a_linux_hosts_enrollment_request_carries_the_mac_its_bmc_answers_with, an_openrc_host_claims_as_a_linux_host,
# a_linux_host_with_no_ipmi_device_enrolls_without_a_bmc_mac and a_mac_asks_no_bmc.
#
# New in the Mojo port (the Rust leaves the device and its wait to `ipmi_rs::File`, which has its own tests): the real device
# path is tested against a scratch regular file (it opens, and the `ioctl` fails with ENOTTY, with the text Rust's `io::Error`
# writes), the wait for an answer is driven by a manual clock and a pause that moves it (no sleep, no real time), the failure of a
# receive and a response for another message id are tested as functions, and the two request numbers are the driver's
# (linux/ipmi.h: IPMICTL_SEND_COMMAND 0x8028690d, IPMICTL_RECEIVE_MSG_TRUNC 0xc030690b).
#
# Where the Mojo differs from the Rust: the scratch directory is `testing_scratch.Scratch`; errors are told by their text and
# kind (`IoError`).
# =============================================================================

from clock import ManualClock
from libc.sys_error import SysError
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, write_private
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.ipmi import ANSWER_TIMEOUT_MS, IPMI_DEVICE, BmcRequest, send_recv
from hostkeeper_daemon_health.ipmi_device import (
    DeviceConnection,
    DevIpmi,
    EAGAIN,
    MicroSleep,
    PAUSE_MICROS,
    Pause,
    ReceiveStep,
    SleepPause,
    finish_receive,
    host_pause,
    receive_failure,
    receive_message_request,
    send_command_request,
    wait_for_answer,
)
from hostkeeper_daemon_health.ipmi_frame import IpmiRequest, IpmiResponse, new_recv_frame
from hostkeeper_daemon_health.testing_ipmi import bytes_of
from hostkeeper_daemon_health.testing_scratch import Scratch


def _ask_error(device: DevIpmi, request: BmcRequest) -> Optional[IoError]:
    try:
        _ = device.ask(request)
    except e:
        return Optional[IoError](e.copy())
    return Optional[IoError]()


def _lan_error(device: DevIpmi) -> Optional[IoError]:
    try:
        _ = device.lan_parameter(1, 5)
    except e:
        return Optional[IoError](e.copy())
    return Optional[IoError]()


# Proves both questions of a reader whose device path names nothing fail `NotFound`, which the health look reads as "no BMC
# device", whatever the order, and that the lock is free again after each (a second question is asked at all). Catches a device
# that is not there read as a BMC that does not answer.
def test_no_device_is_not_found() raises:
    var scratch = Scratch.new("ipmi-absent")
    var device = DevIpmi(scratch.join("ipmi0"))
    var asked = _ask_error(device, BmcRequest.device_id())
    assert_true(Bool(asked))
    assert_equal(asked.value().kind, IoError.NOT_FOUND)
    assert_equal(String(asked.value()), "No such file or directory (os error 2)")
    var lan = _lan_error(device)
    assert_true(Bool(lan))
    assert_equal(lan.value().kind, IoError.NOT_FOUND)
    var again = _ask_error(device.copy(), BmcRequest.sel_info())
    assert_true(Bool(again))
    assert_equal(again.value().kind, IoError.NOT_FOUND)
    assert_equal(String(IPMI_DEVICE), "/dev/ipmi0")
    assert_equal(DevIpmi.host().device, "/dev/ipmi0")


# Proves a file that is no IPMI device opens, and the request it is sent is refused by the kernel with ENOTTY, for a request with
# data and one with none, through both questions, and a question after a refused one is asked. Catches a refusal read as an answer,
# a request sent before the open, or the lock left held by a failed question.
def test_a_file_that_is_no_ipmi_device_refuses_the_request() raises:
    var scratch = Scratch.new("ipmi-regular-file")
    var path = scratch.join("ipmi0")
    write_private(path, "not a device".as_bytes())
    var device = DevIpmi(path)
    var with_data = _ask_error(device, BmcRequest.sel_entry(7))
    assert_true(Bool(with_data))
    assert_equal(with_data.value().errno, 25)
    assert_equal(String(with_data.value()), "Inappropriate ioctl for device (os error 25)")
    var without = _ask_error(device, BmcRequest.device_id())
    assert_true(Bool(without))
    assert_equal(String(without.value()), "Inappropriate ioctl for device (os error 25)")
    var lan = _lan_error(device)
    assert_true(Bool(lan))
    assert_equal(String(lan.value()), "Inappropriate ioctl for device (os error 25)")
    _ = scratch^


# Proves a receive from a descriptor that is no device fails with the kernel's refusal at once, not after the timeout. Catches a
# receive that waits for a message a device that is no device will never give.
def test_a_receive_from_a_file_is_refused_not_waited_for() raises:
    var scratch = Scratch.new("ipmi-regular-receive")
    var path = scratch.join("ipmi0")
    write_private(path, "not a device".as_bytes())
    var connection = DeviceConnection.open(path, ANSWER_TIMEOUT_MS)
    assert_equal(connection.seq, -1)
    var failure = Optional[IoError]()
    try:
        _ = connection.recv()
    except e:
        failure = Optional[IoError](e.copy())
    assert_true(Bool(failure))
    assert_equal(String(failure.value()), "Inappropriate ioctl for device (os error 25)")
    var refused = Optional[IoError]()
    try:
        _ = send_recv(connection, IpmiRequest(0x06, 0x01, List[UInt8]()))
    except e:
        refused = Optional[IoError](e.copy())
    assert_true(Bool(refused))
    assert_equal(connection.seq, 0, "the message id of the first request is 0")
    _ = scratch^


# Proves the two request numbers are the ones linux/ipmi.h gives for the structures of this size: IPMICTL_SEND_COMMAND 0x8028690d and
# IPMICTL_RECEIVE_MSG_TRUNC 0xc030690b, on a platform whose `_IOR` sets bit 31 (Linux); on a Mac, whose `_IOR` sets bit 30 instead,
# the numbers its macros give for the same direction, group, number and size. Catches a request number built from another direction,
# group, number or size, which the kernel would refuse or, worse, take as another request.
def test_the_request_numbers_are_the_drivers() raises:
    comptime if CompilationTarget.is_macos():
        assert_equal(send_command_request(), UInt64(0x4028690D))
    else:
        assert_equal(send_command_request(), UInt64(0x8028690D))
    assert_equal(receive_message_request(), UInt64(0xC030690B))


struct _Script(ReceiveStep, Movable):
    """A step that gives no message for `empties` asks, then `response`."""

    var empties: Int
    var tries: Int
    var response: IpmiResponse
    var fails: Bool

    def __init__(out self, empties: Int, response: IpmiResponse, fails: Bool = False):
        self.empties = empties
        self.tries = 0
        self.response = response.copy()
        self.fails = fails

    def try_receive(mut self) raises IoError -> Optional[IpmiResponse]:
        self.tries += 1
        if self.fails:
            raise IoError.os(5)
        if self.tries <= self.empties:
            return Optional[IpmiResponse]()
        return Optional[IpmiResponse](self.response.copy())


struct _Millisecond(Pause, Copyable, Movable):
    """A pause that moves a manual clock by a millisecond, and sleeps not at all."""

    var clock: ManualClock

    def __init__(out self, clock: ManualClock):
        self.clock = clock.copy()

    def pause(self):
        self.clock.advance_ns(1_000_000)


def _response(seq: Int64) -> IpmiResponse:
    return IpmiResponse.of(0x0B, 0x43, bytes_of(0, 1), seq).value().copy()


def _wait_error(mut step: _Script, clock: ManualClock, timeout_ms: UInt64) -> Optional[IoError]:
    try:
        _ = wait_for_answer(step, clock.copy(), _Millisecond(clock), timeout_ms)
    except e:
        return Optional[IoError](e.copy())
    return Optional[IoError]()


# Proves the wait asks the device again after each pause until a message comes, and gives the message; one ready at once is read
# without a pause. Catches a wait that gives up at the first empty ask, or one that pauses before the first.
def test_the_wait_asks_again_until_the_answer_comes() raises:
    var clock = ManualClock()
    var ready = _Script(0, _response(0))
    var got = wait_for_answer(ready, clock.copy(), _Millisecond(clock.copy()), 1000)
    assert_true(got == _response(0))
    assert_equal(ready.tries, 1)
    assert_equal(clock.now_ns(), UInt64(0))

    var late = _Script(3, _response(0))
    var after = wait_for_answer(late, clock.copy(), _Millisecond(clock.copy()), 1000)
    assert_true(after == _response(0))
    assert_equal(late.tries, 4)
    assert_equal(clock.now_ns(), UInt64(3_000_000))


# Proves a message that never comes is `EAGAIN` once the timeout has passed on the clock, asked at every millisecond up to it and
# once at the end, and that a timeout of 0 still asks once. Catches a wait that never ends, that ends early, or that fails with
# another error.
def test_a_wait_that_runs_out_is_eagain() raises:
    var clock = ManualClock()
    var never = _Script(1_000_000, _response(0))
    var failed = _wait_error(never, clock, 1000)
    assert_true(Bool(failed))
    assert_equal(String(failed.value()), "Resource temporarily unavailable (os error " + String(EAGAIN) + ")")
    assert_equal(failed.value().errno, EAGAIN)
    assert_equal(never.tries, 1001, "once at each millisecond from 0 to 1000")
    assert_equal(clock.now_ns(), UInt64(1_000_000_000))

    var instant = ManualClock()
    var none = _Script(1_000_000, _response(0))
    assert_true(Bool(_wait_error(none, instant, 0)))
    assert_equal(none.tries, 1)
    var ready = _Script(0, _response(0))
    assert_false(Bool(_wait_error(ready, instant, 0)), "an answer ready is read whatever the timeout")


# Proves a step that fails ends the wait with its error at once. Catches a failure turned into more waiting.
def test_a_failure_of_a_step_ends_the_wait() raises:
    var clock = ManualClock()
    var broken = _Script(0, _response(0), True)
    var failed = _wait_error(broken, clock, 1000)
    assert_true(Bool(failed))
    assert_equal(failed.value().errno, 5)
    assert_equal(broken.tries, 1)
    assert_equal(clock.now_ns(), UInt64(0))


# Proves a receive that failed with `EAGAIN` is no message yet and any other errno is the error. Catches `EAGAIN` raised as a
# failure, which would end the wait at the first empty ask, or another errno waited out.
def test_a_receive_that_found_nothing_is_not_a_failure() raises:
    var nothing = receive_failure(SysError("ioctl", Int32(EAGAIN)))
    assert_false(Bool(nothing))
    var failure = Optional[IoError]()
    try:
        _ = receive_failure(SysError("ioctl", Int32(25)))
    except e:
        failure = Optional[IoError](e.copy())
    assert_true(Bool(failure))
    assert_equal(failure.value().errno, 25)


# Proves a message is taken as the answer when its id is the request's and refused, with ipmi-rs's text, when it is another's.
# Catches the answer to another request taken as this one's.
def test_an_answer_to_another_request_is_refused() raises:
    var frame = new_recv_frame()
    frame.block[24] = 4
    frame.block[32] = 0x0B
    frame.block[34] = 1
    var response = finish_receive(frame.block, frame.data, 4)
    assert_equal(Int(response.seq), 4)
    var failure = Optional[IoError]()
    try:
        _ = finish_receive(frame.block, frame.data, 5)
    except e:
        failure = Optional[IoError](e.copy())
    assert_true(Bool(failure))
    assert_equal(String(failure.value()), "Invalid sequence number on response. Expected 5, got 4")


struct _Sleeps(MicroSleep, Copyable, Movable):
    """A sleeper that writes each sleep it is asked for into `notes`, and sleeps none."""

    var notes: Notes

    def __init__(out self, notes: Notes):
        self.notes = notes.copy()

    def sleep(self, micros: UInt32):
        self.notes.add(String(micros))


# Proves one pause of the wait asks its sleeper for exactly `PAUSE_MICROS` (a millisecond), once, and that the pause of a host is a
# `SleepPause` over the machine's sleep, which returns when asked for nothing (no time is measured). Catches a pause that sleeps
# nothing (the wait would spin a core for its whole second), one that sleeps more than a millisecond or sleeps twice, or a host
# pause not wired to the machine's sleep.
def test_a_pause_sleeps_one_pause_of_its_sleeper() raises:
    var notes = Notes()
    var pause = SleepPause[_Sleeps](_Sleeps(notes))
    assert_equal(len(notes.lines()), 0, "nothing is slept before the pause")
    pause.pause()
    assert_equal(len(notes.lines()), 1)
    assert_equal(notes.lines()[0], String(PAUSE_MICROS))
    assert_equal(PAUSE_MICROS, UInt32(1000))
    pause.pause()
    assert_equal(len(notes.lines()), 2, "each pause is one sleep")
    var host = host_pause()
    host.sleeper.sleep(0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
