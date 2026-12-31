# =============================================================================
# testing_ipmi.mojo -- what the tests of the BMC's requests, its LAN settings and its heartbeat report stand on.
# =============================================================================
#
# The test doubles of the Rust tests of crates/hostkeeper-daemon/src/ipmi_tests.rs and bmc_tests.rs and of crates/hostkeeper-
# enroll/tests/enroll/bmc_lan.rs: a connection that keeps each request it is sent and answers a script (`ScriptedConnection`),
# an `Ipmi` that answers by channel and parameter and counts its questions (`FakeIpmi`), and a clock a test sets
# (`TestUnixClock`). No device is opened and no time passes: every time is a number the test gives. They are here, not in a
# test, because a test program cannot share a file with another (the package's tests are separate programs).
#
# Deviations from the Rust: the fakes are handles (their copies share what they hold, behind an `ArcPointer`) where Rust
# shares an `Arc`; `FakeIpmi` is the `FakeBmc` of both `bmc_tests.rs` (a BMC on channel 1 with a MAC and an address) and
# `bmc_lan.rs` (answers by (channel, parameter)), the one record of what was asked; a timeout and an invalid answer are the
# `IoError`s `ScriptedConnection.recv` makes with the texts of Rust's `ErrorKind::TimedOut` (`timed out`) and
# `ErrorKind::InvalidData` (`invalid data`).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_health.ipmi import IpmiConnection
from hostkeeper_daemon_health.ipmi_frame import IpmiRequest, IpmiResponse
from hostkeeper_daemon_health.ipmi_lan import Ipmi
from hostkeeper_daemon_health.link_seam import UnixClock


struct ScriptedConnection(IpmiConnection, Movable):
    """A BMC connection that keeps each request it is sent and answers with `reply`, or fails with a timeout when it has none."""

    var reply: Optional[List[UInt8]]
    """What it answers with: the completion code and the data; none: no answer."""
    var asked: List[IpmiRequest]
    """Every request sent, in order."""

    def __init__(out self, var reply: Optional[List[UInt8]]):
        self.reply = reply^
        self.asked = List[IpmiRequest]()

    @staticmethod
    def answering(raw: List[UInt8]) -> Self:
        """A connection that answers `raw`."""
        return Self(Optional[List[UInt8]](raw.copy()))

    @staticmethod
    def silent() -> Self:
        """A connection that answers nothing."""
        return Self(Optional[List[UInt8]]())

    def send(mut self, request: IpmiRequest) raises IoError:
        self.asked.append(request.copy())

    def recv(mut self) raises IoError -> IpmiResponse:
        if not self.reply:
            raise IoError.own(IoError.OTHER, "timed out")
        var made = IpmiResponse.of(UInt8(0x0D), UInt8(0x02), self.reply.value().copy(), 0)
        if not made:
            raise IoError.own(IoError.INVALID_DATA, "invalid data")
        return made.value().copy()


struct _Answer(Copyable, Movable):
    var channel: UInt8
    var parameter: UInt8
    var bytes: List[UInt8]

    def __init__(out self, channel: UInt8, parameter: UInt8, var bytes: List[UInt8]):
        self.channel = channel
        self.parameter = parameter
        self.bytes = bytes^


struct _IpmiState(Movable):
    var answers: List[_Answer]
    var asked: List[Tuple[UInt8, UInt8]]

    def __init__(out self):
        self.answers = List[_Answer]()
        self.asked = List[Tuple[UInt8, UInt8]]()


struct FakeIpmi(Ipmi, Copyable, Movable):
    """A BMC that answers each (channel, parameter) as it was told, an error for any other, and records each question."""

    var _state: ArcPointer[_IpmiState]

    def __init__(out self):
        self._state = ArcPointer[_IpmiState](_IpmiState())

    def answer(self, channel: UInt8, parameter: UInt8, var bytes: List[UInt8]):
        """Answers `bytes` to `parameter` on `channel`."""
        self._state[].answers.append(_Answer(channel, parameter, bytes^))

    def clear(self):
        """Forgets every answer: the BMC cannot be asked."""
        self._state[].answers = List[_Answer]()

    def asked(self) -> List[Tuple[UInt8, UInt8]]:
        """The questions asked so far, as (channel, parameter)."""
        return self._state[].asked.copy()

    def count(self) -> Int:
        """How many questions were asked."""
        return len(self._state[].asked)

    def lan_parameter(self, channel: UInt8, parameter: UInt8) raises IoError -> List[UInt8]:
        self._state[].asked.append((channel, parameter))
        for i in range(len(self._state[].answers)):
            if self._state[].answers[i].channel == channel and self._state[].answers[i].parameter == parameter:
                return self._state[].answers[i].bytes.copy()
        raise IoError.other("no such channel")


struct _Seconds(Movable):
    var value: UInt64

    def __init__(out self, value: UInt64):
        self.value = value


struct TestUnixClock(UnixClock, Copyable, Movable):
    """A unix clock a test sets: its copies read what the test last set."""

    var _seconds: ArcPointer[_Seconds]

    def __init__(out self, value: UInt64 = 0):
        self._seconds = ArcPointer[_Seconds](_Seconds(value))

    def set(self, value: UInt64):
        """Sets the second every copy reads."""
        self._seconds[].value = value

    def unix_secs(self) -> UInt64:
        return self._seconds[].value


def bytes_of(*values: Int) -> List[UInt8]:
    """The bytes `values`."""
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^
