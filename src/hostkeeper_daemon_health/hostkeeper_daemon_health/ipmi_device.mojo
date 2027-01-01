# =============================================================================
# ipmi_device.mojo -- the host's BMC behind the Linux IPMI device: opened, asked and closed, one question at a time.
# =============================================================================
#
# The port of `DevIpmi` and its use of `ipmi_rs::File` in crates/hostkeeper-daemon/src/ipmi.rs. The device is asked with two
# `ioctl`s (docs/design/mojo-hostkeeper.md, the IPMI row and K57): `IPMICTL_SEND_COMMAND` sends the request and
# `IPMICTL_RECEIVE_MSG_TRUNC` receives the answer, both through komira's `libc.ioctl_calls`, whose `IoctlArg` writes the
# addresses of the buffers a block points to for the call and zeroes them again. The bytes of both blocks are `ipmi_frame`'s.
#
# A host with no BMC has no device (or a device that does not answer): every question is then an error, which the claims take
# as an absent BMC MAC, never as a failed enrollment. Only root can open the device.
#
# The answer is waited for as ipmi-rs's `File` waits: its message id must be the one sent (a message the driver hands back
# for another request is an error), and one that does not come in `ANSWER_TIMEOUT_MS` is `EAGAIN`.
#
# Every question of the claims and of the health look is asked under one lock, one at a time (`DevIpmi`).
#
# Deviations from the Rust:
#   * komira's `libc` has no `poll`. The driver answers `IPMICTL_RECEIVE_MSG_TRUNC` with `EAGAIN` while no message is queued
#     for the descriptor, so the wait asks again, a millisecond (`sleep_micros`) apart, until the message comes or the
#     monotonic clock passes the timeout; ipmi-rs polls the descriptor for one answer and asks once. The wait is
#     `wait_for_answer`, over a step, a clock and a pause, so a test drives it with a manual clock and no sleep.
#   * The lock is one per `DevIpmi` value, shared by its copies (an `ArcPointer`), not a process-wide static: the daemon makes
#     one `DevIpmi.host()` and gives a copy to the claims and to the health look.
#   * The timeout error is `IoError.os(EAGAIN)` (`Resource temporarily unavailable (os error 11)` on Linux), whose kind is `OTHER`
#     where Rust's is `WouldBlock`; no caller of this package tells that kind apart.
#   * The device is opened with `openat` read-only (as `File::open`), not with `O_NOFOLLOW`: a link at `/dev/ipmi0` is followed.
#   * ipmi-rs's debug and trace logging of each message is not ported.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock, MonotonicClock
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.ioctl_calls import IoctlArg, IoctlDirection, ioctl, ioctl_request
from libc.owned_fd import OwnedFd
from libc.sys_error import Errno, SysError
from std.sys.info import CompilationTarget
from sync import SpinMutex

from hostkeeper_steps._sys import IoError, sleep_micros

from hostkeeper_daemon_health.ipmi import (
    ANSWER_TIMEOUT_MS,
    IPMI_DEVICE,
    BmcPort,
    BmcRequest,
    IpmiConnection,
    answer,
    lan_request,
    send_recv,
)
from hostkeeper_daemon_health.ipmi_frame import (
    RECV_ADDR_AT,
    RECV_BLOCK_LEN,
    RECV_DATA_AT,
    SEND_ADDR_AT,
    SEND_BLOCK_LEN,
    SEND_DATA_AT,
    IpmiRequest,
    IpmiResponse,
    decode_recv,
    encode_send,
    new_recv_frame,
)
from hostkeeper_daemon_health.ipmi_lan import Ipmi

comptime EAGAIN: Int = 35 if CompilationTarget.is_macos() else 11
"""This platform's `EAGAIN` (11 on Linux, 35 on a Mac): what an answer that does not come in time is."""

comptime PAUSE_MICROS: UInt32 = 1000
"""How long the wait for an answer sleeps between two asks of the driver: a millisecond."""


def send_command_request() raises SysError -> UInt64:
    """`IPMICTL_SEND_COMMAND`, `_IOR('i', 13, struct ipmi_req)`."""
    return ioctl_request(IoctlDirection.READ, UInt8(ord("i")), UInt8(13), SEND_BLOCK_LEN)


def receive_message_request() raises SysError -> UInt64:
    """`IPMICTL_RECEIVE_MSG_TRUNC`, `_IOWR('i', 11, struct ipmi_recv)`."""
    return ioctl_request(IoctlDirection.READ_WRITE, UInt8(ord("i")), UInt8(11), RECV_BLOCK_LEN)


trait ReceiveStep(Movable, Deinitable):
    """One ask of the device for the answer: the message, or none yet."""

    def try_receive(mut self) raises IoError -> Optional[IpmiResponse]:
        """The answer when the driver has one; none when it has not (`EAGAIN`); an error for any other failure."""
        ...


trait Pause(Movable, Deinitable):
    """The wait between two asks of the device."""

    def pause(self):
        """Waits a little."""
        ...


trait MicroSleep(Copyable, Movable, Deinitable):
    """Where a pause sleeps: one sleep of `micros` microseconds."""

    def sleep(self, micros: UInt32):
        """Sleeps `micros` microseconds."""
        ...


struct SystemMicroSleep(MicroSleep, Copyable, Movable):
    """The machine's sleep (usleep(3), through `hostkeeper_steps._sys.sleep_micros`)."""

    def __init__(out self):
        pass

    def sleep(self, micros: UInt32):
        sleep_micros(micros)


struct SleepPause[S: MicroSleep](Pause, Copyable, Movable):
    """The production pause: one sleep of `PAUSE_MICROS`, on `SystemMicroSleep` on a host."""

    var sleeper: Self.S
    """Where it sleeps."""

    def __init__(out self, sleeper: Self.S):
        self.sleeper = sleeper.copy()

    def pause(self):
        self.sleeper.sleep(PAUSE_MICROS)


def host_pause() -> SleepPause[SystemMicroSleep]:
    """The pause of a host: `SleepPause` over the machine's sleep."""
    return SleepPause[SystemMicroSleep](SystemMicroSleep())


def wait_for_answer[
    S: ReceiveStep, C: Clock, P: Pause
](mut step: S, clock: C, pause: P, timeout_ms: UInt64) raises IoError -> IpmiResponse:
    """The answer `step` gives within `timeout_ms` of `clock`'s time: it asks first, then again after each `pause` until the
    time is up (so an answer ready at once is read, whatever the timeout). Past the time it is `EAGAIN`, as ipmi-rs's poll that
    found nothing."""
    var deadline = clock.now_ns() + timeout_ms * 1_000_000
    while True:
        var received = step.try_receive()
        if received:
            return received.value().copy()
        if clock.now_ns() >= deadline:
            raise IoError.os(EAGAIN)
        pause.pause()


def receive_failure(error: SysError) raises IoError -> Optional[IpmiResponse]:
    """What a failed `IPMICTL_RECEIVE_MSG_TRUNC` comes to: `EAGAIN` is no message yet (none); any other errno is the error."""
    if error.errno == Errno.EAGAIN:
        return Optional[IpmiResponse]()
    raise IoError.os(Int(error.code))


def finish_receive(block: List[UInt8], data: List[UInt8], seq: Int64) raises IoError -> IpmiResponse:
    """The response the device left in `block` and `data`, which must answer the request whose message id is `seq`: a message
    for another id is an error, as ipmi-rs's `File` gives it."""
    var response = decode_recv(block, data)
    if response.seq != seq:
        raise IoError.other(
            "Invalid sequence number on response. Expected " + String(seq) + ", got " + String(response.seq)
        )
    return response^


struct _DeviceReceive(ReceiveStep, Movable):
    """One `IPMICTL_RECEIVE_MSG_TRUNC` of the descriptor `fd`, the answer to the request whose message id is `seq`."""

    var fd: Int32
    var seq: Int64

    def __init__(out self, fd: Int32, seq: Int64):
        self.fd = fd
        self.seq = seq

    def try_receive(mut self) raises IoError -> Optional[IpmiResponse]:
        var frame = new_recv_frame()
        var arg = IoctlArg(frame.block.copy())
        var data = List[UInt8]()
        try:
            arg.attach(RECV_ADDR_AT, frame.addr.copy())
            arg.attach(RECV_DATA_AT, frame.data.copy())
            _ = ioctl(self.fd, receive_message_request(), arg)
            data = arg.attached(1)
        except e:
            return receive_failure(e)
        return Optional[IpmiResponse](finish_receive(arg.block, data, self.seq))


struct DeviceConnection(IpmiConnection, Movable):
    """The IPMI device open: ipmi-rs's `File`. The descriptor is closed when it is dropped; the answers are copied into owned
    values, so nothing of the device outlives a call."""

    var fd: OwnedFd
    """The open device."""
    var seq: Int64
    """The message id of the request sent last; -1 before the first."""
    var timeout_ms: UInt64
    """How long an answer is waited for."""

    def __init__(out self, var fd: OwnedFd, timeout_ms: UInt64):
        self.fd = fd^
        self.seq = -1
        self.timeout_ms = timeout_ms

    @staticmethod
    def open(device: String, timeout_ms: UInt64) raises IoError -> Self:
        """The device at `device`, opened read-only, whose answers wait at most `timeout_ms`."""
        try:
            return Self(openat(at_cwd(), device, OpenFlags.READ_ONLY), timeout_ms)
        except e:
            raise IoError.os(Int(e.code))

    def send(mut self, request: IpmiRequest) raises IoError:
        """Sends `request` to the BMC itself: the next message id, then `IPMICTL_SEND_COMMAND`."""
        self.seq += 1
        var frame = encode_send(request.netfn, request.cmd, request.data.copy(), self.seq)
        var arg = IoctlArg(frame.block.copy())
        try:
            arg.attach(SEND_ADDR_AT, frame.addr.copy())
            if len(frame.data) > 0:
                arg.attach(SEND_DATA_AT, frame.data.copy())
            _ = ioctl(self.fd.raw(), send_command_request(), arg)
        except e:
            raise IoError.os(Int(e.code))

    def recv(mut self) raises IoError -> IpmiResponse:
        """Waits at most the timeout for the answer to the request sent last, and takes it."""
        var step = _DeviceReceive(self.fd.raw(), self.seq)
        return wait_for_answer(step, MonotonicClock(), host_pause(), self.timeout_ms)


struct DevIpmi(BmcPort, Ipmi, Copyable, Movable):
    """The BMC behind the IPMI device at a path, opened afresh for each question. Its copies share one lock."""

    var device: String
    """The path of the device."""
    var _lock: ArcPointer[SpinMutex]

    def __init__(out self, device: String):
        """The BMC behind the IPMI device at `device`."""
        self.device = device.copy()
        self._lock = ArcPointer[SpinMutex](SpinMutex())

    @staticmethod
    def host() -> Self:
        """The host's BMC, behind `IPMI_DEVICE`."""
        return Self(String(IPMI_DEVICE))

    def _exchange(self, request: IpmiRequest) raises IoError -> List[UInt8]:
        """The device opened, asked and closed: the completion code, then the data."""
        var connection = DeviceConnection.open(self.device, ANSWER_TIMEOUT_MS)
        return answer(send_recv(connection, request))

    def _ask_alone(self, request: IpmiRequest) raises IoError -> List[UInt8]:
        """`request` asked under the lock, which is released whatever the answer is."""
        self._lock[].lock()
        var failed = Optional[IoError]()
        var bytes = List[UInt8]()
        try:
            bytes = self._exchange(request)
        except e:
            failed = Optional[IoError](e^)
        self._lock[].unlock()
        if failed:
            raise failed.value().copy()
        return bytes^

    def lan_parameter(self, channel: UInt8, parameter: UInt8) raises IoError -> List[UInt8]:
        """`Get LAN Configuration Parameters`: the device is opened, asked and closed. An error when it cannot be opened
        (absent, not root), when it refuses the request (a file that is no IPMI device), or when no answer comes within
        `ANSWER_TIMEOUT_MS`."""
        return self._ask_alone(lan_request(channel, parameter))

    def ask(self, request: BmcRequest) raises IoError -> List[UInt8]:
        """The device is opened, asked and closed under the lock, as `lan_parameter` is; an answer waits at most
        `ANSWER_TIMEOUT_MS`."""
        return self._ask_alone(request.message())
