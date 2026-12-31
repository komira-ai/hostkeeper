# =============================================================================
# fakes.mojo -- fakes of the loop's ports that stand alone: the clock, the log,
# the sleepers, the lookup, the coordinator link and the certificate source.
# =============================================================================
#
# The port of the first part of crates/hostkeeper-link/src/testing.rs and of
# testing_reach.rs. Each fake records what the loop asked of it; none touches the
# network, the host or the wall clock. A fake is a handle (as
# `hostkeeper_steps.fakes.FakeClock`): its copies share one state behind an
# `ArcPointer`, under a spin lock of komira's `sync`, so a test keeps one and hands
# the other to the loop, as Rust keeps an `Arc`. The rest of the fakes (the step
# records, the observer, the executor, the halts, the sinks) are `fakes_ports`; the
# dispatcher, the bundle of ports and the world are `fakes_dispatch`.
#
# Deviations from the Rust: a script of `Result<Reply, LinkError>` is `FakeLink.answer`
# (a reply) and `FakeLink.refuse` (an error); the jobs a facts file counts in the
# dispatcher are a `JobCount` both share (the file lives in `fakes_ports`, the
# dispatcher in `fakes_dispatch`, which imports it); `ScriptedSleeper` and
# `StoppingSleeper` are the sleepers the loop's tests play its waits with.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.clock import BootId, BootIdError, StepClock

from hostkeeper_link.beat import Heartbeat
from hostkeeper_link.order import Reply
from hostkeeper_link.port_traits import (
    BeatObserver,
    CertSource,
    CoordinatorLink,
    Lookup,
    SockAddr4,
    Sleeper,
    UnixClock,
)
from hostkeeper_link.reach import Reach
from hostkeeper_link.ports import BeatOutcome, CertState, ClientIdentity, LinkError, Log, Tick

comptime LOOKUP_FAILED = "the resolver did not answer"
"""The words of the error of a lookup the fake fails."""


struct _ClockState(Movable):
    var lock: SpinMutex
    var mono: UInt64
    var unix: UInt64
    var waits: List[UInt64]

    def __init__(out self, unix: UInt64, mono: UInt64):
        self.lock = SpinMutex()
        self.mono = mono
        self.unix = unix
        self.waits = List[UInt64]()


struct FakeClock(StepClock, UnixClock, Copyable, Movable):
    """A clock that moves only when told to, or when a wait passes: its unix seconds and its monotonic seconds, which start far
    apart so a test tells them apart."""

    var _state: ArcPointer[_ClockState]

    def __init__(out self, unix: UInt64, mono: UInt64):
        """A clock at `unix` unix seconds and `mono` monotonic seconds."""
        self._state = ArcPointer[_ClockState](_ClockState(unix, mono))

    def set_unix(self, unix: UInt64):
        """Sets the unix clock to `unix`, forward or back, as a clock that was set would; the monotonic clock does not move."""
        self._state[].lock.lock()
        self._state[].unix = unix
        self._state[].lock.unlock()

    def advance(self, secs: UInt64):
        """Moves both clocks on by `secs`."""
        self._state[].lock.lock()
        self._state[].mono += secs
        self._state[].unix += secs
        self._state[].lock.unlock()

    def waits(self) -> List[UInt64]:
        """The waits asked of it, in seconds."""
        self._state[].lock.lock()
        var out = self._state[].waits.copy()
        self._state[].lock.unlock()
        return out^

    def unix_secs(self) -> UInt64:
        self._state[].lock.lock()
        var now = self._state[].unix
        self._state[].lock.unlock()
        return now

    def mono_secs(self) -> UInt64:
        self._state[].lock.lock()
        var now = self._state[].mono
        self._state[].lock.unlock()
        return now

    def boot_id(self) raises BootIdError -> BootId:
        return BootId.new("the fake clock", "fake-boot")

    def sleep_secs(self, secs: UInt64):
        """Records `secs` and moves both clocks by them: no real sleep."""
        self._state[].lock.lock()
        self._state[].waits.append(secs)
        self._state[].mono += secs
        self._state[].unix += secs
        self._state[].lock.unlock()


struct _LogState(Movable):
    var lock: SpinMutex
    var lines: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.lines = List[String]()


struct RecordingLog(Log, Copyable, Movable):
    """A log that keeps its lines."""

    var _state: ArcPointer[_LogState]

    def __init__(out self):
        self._state = ArcPointer[_LogState](_LogState())

    def lines(self) -> List[String]:
        self._state[].lock.lock()
        var out = self._state[].lines.copy()
        self._state[].lock.unlock()
        return out^

    def line(self, text: String):
        self._state[].lock.lock()
        self._state[].lines.append(text.copy())
        self._state[].lock.unlock()


struct _CountState(Movable):
    var lock: SpinMutex
    var count: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.count = 0


struct JobCount(Copyable, Movable):
    """How many jobs a dispatcher holds, shared with the fakes that note it when they are written to (a facts file counts the
    jobs held at each write, so a test sees what came first)."""

    var _state: ArcPointer[_CountState]

    def __init__(out self):
        self._state = ArcPointer[_CountState](_CountState())

    def set(self, count: Int):
        self._state[].lock.lock()
        self._state[].count = count
        self._state[].lock.unlock()

    def get(self) -> Int:
        self._state[].lock.lock()
        var count = self._state[].count
        self._state[].lock.unlock()
        return count


struct _SleeperState(Movable):
    var lock: SpinMutex
    var beats: Int
    var stop_at: Int
    var waits: List[UInt64]

    def __init__(out self, beats: Int, stop_at: Int):
        self.lock = SpinMutex()
        self.beats = beats
        self.stop_at = stop_at
        self.waits = List[UInt64]()


struct ScriptedSleeper(Sleeper, Copyable, Movable):
    """A sleeper that lets the loop beat `beats` more times, then stops it, recording each wait."""

    var _state: ArcPointer[_SleeperState]

    def __init__(out self, beats: Int):
        self._state = ArcPointer[_SleeperState](_SleeperState(beats, 0))

    def waits(self) -> List[UInt64]:
        """The waits asked of it, in seconds."""
        self._state[].lock.lock()
        var out = self._state[].waits.copy()
        self._state[].lock.unlock()
        return out^

    def sleep(mut self, secs: UInt64) -> Tick:
        self._state[].lock.lock()
        self._state[].waits.append(secs)
        var left = self._state[].beats
        if left > 0:
            self._state[].beats = left - 1
        self._state[].lock.unlock()
        if left == 0:
            return Tick.STOP
        return Tick.BEAT


struct StoppingSleeper(Sleeper, Copyable, Movable):
    """A sleeper that says `Tick.STOP` at its `stop_at`th wait (counted from 1) and `Tick.BEAT` at every wait before it,
    recording each wait: the loop's wait is played from a script, a slice at a time."""

    var _state: ArcPointer[_SleeperState]

    def __init__(out self, stop_at: Int):
        self._state = ArcPointer[_SleeperState](_SleeperState(0, stop_at))

    def waits(self) -> List[UInt64]:
        """The waits asked of it, in seconds."""
        self._state[].lock.lock()
        var out = self._state[].waits.copy()
        self._state[].lock.unlock()
        return out^

    def sleep(mut self, secs: UInt64) -> Tick:
        self._state[].lock.lock()
        self._state[].waits.append(secs)
        var stop = len(self._state[].waits) >= self._state[].stop_at
        self._state[].lock.unlock()
        if stop:
            return Tick.STOP
        return Tick.BEAT


struct Call(Copyable, Movable):
    """One call of the link: the pair it was made with, and the heartbeat."""

    var identity: ClientIdentity
    var beat: Heartbeat

    def __init__(out self, var identity: ClientIdentity, var beat: Heartbeat):
        self.identity = identity^
        self.beat = beat^


struct _Answer(Copyable, Movable):
    var reply: Reply
    var error: Optional[LinkError]

    def __init__(out self, var reply: Reply, var error: Optional[LinkError]):
        self.reply = reply^
        self.error = error^


struct _LinkState(Movable):
    var lock: SpinMutex
    var answers: List[_Answer]
    var calls: List[Call]

    def __init__(out self):
        self.lock = SpinMutex()
        self.answers = List[_Answer]()
        self.calls = List[Call]()


struct FakeLink(CoordinatorLink, Copyable, Movable):
    """A coordinator that answers from a script, and `Reply()` once the script is out."""

    var _state: ArcPointer[_LinkState]

    def __init__(out self):
        self._state = ArcPointer[_LinkState](_LinkState())

    def answer(self, var reply: Reply):
        """Adds `reply` to the end of the script."""
        self._state[].lock.lock()
        self._state[].answers.append(_Answer(reply^, Optional[LinkError]()))
        self._state[].lock.unlock()

    def refuse(self, var error: LinkError):
        """Adds a failure `error` to the end of the script."""
        self._state[].lock.lock()
        self._state[].answers.append(_Answer(Reply(), Optional[LinkError](error^)))
        self._state[].lock.unlock()

    def calls(self) -> List[Call]:
        """Every call so far: the pair it was made with, and the heartbeat."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def beats(self) -> List[Heartbeat]:
        """The heartbeats sent so far."""
        var out = List[Heartbeat]()
        for call in self.calls():
            out.append(call.beat.copy())
        return out^

    def heartbeat(mut self, identity: ClientIdentity, beat: Heartbeat) raises LinkError -> Reply:
        self._state[].lock.lock()
        self._state[].calls.append(Call(identity.copy(), beat.copy()))
        var answer = Optional[_Answer]()
        if len(self._state[].answers) > 0:
            answer = Optional[_Answer](self._state[].answers.pop(0))
        self._state[].lock.unlock()
        if not answer:
            return Reply()
        if answer.value().error:
            raise answer.value().error.value().copy()
        return answer.value().reply.copy()


def identity(tag: String) -> ClientIdentity:
    """A pair of a certificate and a key, both `tag` in their text."""
    return ClientIdentity(
        List[UInt8](("certificate " + tag).as_bytes()),
        List[UInt8](("key " + tag).as_bytes()),
    )


struct _CertsState(Movable):
    var lock: SpinMutex
    var state: CertState

    def __init__(out self, var state: CertState):
        self.lock = SpinMutex()
        self.state = state^


struct FakeCerts(CertSource, Copyable, Movable):
    """A certificate source whose state the test sets."""

    var _state: ArcPointer[_CertsState]

    def __init__(out self, var state: CertState):
        self._state = ArcPointer[_CertsState](_CertsState(state^))

    def set(self, var state: CertState):
        self._state[].lock.lock()
        self._state[].state = state^
        self._state[].lock.unlock()

    def current(mut self) -> CertState:
        self._state[].lock.lock()
        var out = self._state[].state.copy()
        self._state[].lock.unlock()
        return out^


struct Asked(Copyable, Equatable, Movable):
    """A name and a port a lookup was asked."""

    var host: String
    var port: UInt16

    def __init__(out self, host: String, port: UInt16):
        self.host = host.copy()
        self.port = port

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.port == other.port

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _LookupState(Movable):
    var lock: SpinMutex
    var addresses: List[IpAddr]
    var failure: Optional[Int]
    var asked: List[Asked]

    def __init__(out self):
        self.lock = SpinMutex()
        self.addresses = List[IpAddr]()
        self.failure = None
        self.asked = List[Asked]()


struct FakeLookup(Lookup, Copyable, Movable):
    """A lookup that answers what the test last set: addresses, or a failure of a kind with the words `LOOKUP_FAILED`. It keeps
    the names and ports it was asked."""

    var _state: ArcPointer[_LookupState]

    def __init__(out self):
        self._state = ArcPointer[_LookupState](_LookupState())

    @staticmethod
    def answering(*addresses: IpAddr) -> Self:
        """A lookup that answers `addresses`."""
        var list = List[IpAddr]()
        for i in range(len(addresses)):
            list.append(addresses[i].copy())
        return Self.answering_list(list)

    @staticmethod
    def answering_list(addresses: List[IpAddr]) -> Self:
        """A lookup that answers `addresses`."""
        var lookup = Self()
        lookup.answer(addresses)
        return lookup^

    @staticmethod
    def failing(kind: Int) -> Self:
        """A lookup that fails with the `IoError` kind `kind`."""
        var lookup = Self()
        lookup.fail(kind)
        return lookup^

    def answer(self, addresses: List[IpAddr]):
        """From now on, answers `addresses`."""
        self._state[].lock.lock()
        self._state[].addresses = addresses.copy()
        self._state[].failure = None
        self._state[].lock.unlock()

    def fail(self, kind: Int):
        """From now on, fails with the `IoError` kind `kind`."""
        self._state[].lock.lock()
        self._state[].failure = Optional[Int](kind)
        self._state[].lock.unlock()

    def asked(self) -> List[Asked]:
        """The names and ports asked, in order."""
        self._state[].lock.lock()
        var out = self._state[].asked.copy()
        self._state[].lock.unlock()
        return out^

    def lookup(mut self, host: String, port: UInt16) raises IoError -> List[SockAddr4]:
        self._state[].lock.lock()
        self._state[].asked.append(Asked(host, port))
        var failure = self._state[].failure.copy()
        var addresses = self._state[].addresses.copy()
        self._state[].lock.unlock()
        if failure:
            raise IoError.own(failure.value(), LOOKUP_FAILED)
        var out = List[SockAddr4]()
        for address in addresses:
            out.append(SockAddr4(address.copy(), port))
        return out^


struct _SeenState(Movable):
    var lock: SpinMutex
    var outcomes: List[BeatOutcome]

    def __init__(out self):
        self.lock = SpinMutex()
        self.outcomes = List[BeatOutcome]()


struct SeenBeats(BeatObserver, Copyable, Movable):
    """A beat observer that keeps what each heartbeat came to, in order."""

    var _state: ArcPointer[_SeenState]

    def __init__(out self):
        self._state = ArcPointer[_SeenState](_SeenState())

    def outcomes(self) -> List[BeatOutcome]:
        """What the heartbeats came to, in order."""
        self._state[].lock.lock()
        var out = self._state[].outcomes.copy()
        self._state[].lock.unlock()
        return out^

    def seen(mut self, outcome: BeatOutcome):
        self._state[].lock.lock()
        self._state[].outcomes.append(outcome.copy())
        self._state[].lock.unlock()


def error_of[L: CoordinatorLink](mut link: L, identity: ClientIdentity, beat: Heartbeat) -> Optional[LinkError]:
    """The error one heartbeat of `link` raises; none when it is answered."""
    try:
        _ = link.heartbeat(identity, beat)
    except e:
        return Optional[LinkError](e^)
    return None


def lookup_error_of[L: Lookup](mut lookup: L, host: String, port: UInt16) -> Optional[IoError]:
    """The error a lookup of `host` raises; none when it answers."""
    try:
        _ = lookup.lookup(host, port)
    except e:
        return Optional[IoError](e^)
    return None


def candidates_error_of[L: Lookup, G: Log](reach: Reach[L, G]) -> Optional[IoError]:
    """The error the candidates of `reach` raise; none when it has some."""
    try:
        _ = reach.candidates()
    except e:
        return Optional[IoError](e^)
    return None
