# =============================================================================
# fake.mojo -- fakes of the observer's ports, for this package's tests and the daemon's.
# =============================================================================
#
# The port of the four port fakes of crates/hostkeeper-observe/src/fake.rs (`FakeCommandRunner` and the transport are in
# `fake_io`). Each is a handle: copies share one script, so a test keeps a copy to script answers and to read what was asked
# after it gave the other to an `Observer`.
#
# A scripted answer is steady (given on every call) or queued (given once, before the steady one). Asked something it has no
# answer for, a fake answers as the host would for a thing that is not there: an unknown unit is not found, an unknown pid is an
# error, an unknown URL does not answer, a version with no seal has no digest.
#
# Deviations from the Rust: the Rust `then(key, Result)` is two methods, `then` and `then_error` (and `then_identity`,
# `set_stat`, `set_digest` each with an `_error` twin); the script is a pair of lists searched by key, behind a spin lock, in a
# `ArcPointer` (the Rust `Arc<Mutex>`); a lock is never held across a raise.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.limits import Digest
from hostkeeper_observe.ports import (
    ActiveState,
    Deadline,
    ExeStat,
    ExpectedExe,
    HealthClient,
    HealthReply,
    ProcessIdentity,
    ProcessProbe,
    ServiceManager,
    UnitState,
)
from hostkeeper_observe.url import HealthUrl


struct _Ans[T: Copyable & Deinitable & Movable](Copyable, Movable):
    """A scripted answer: a value, or the error the call fails with."""

    var value: Optional[Self.T]
    """The value, when the call succeeds."""
    var error: Optional[ObserveError]
    """The error, when it fails."""

    def __init__(out self, value: Optional[Self.T], error: Optional[ObserveError]):
        self.value = value.copy()
        self.error = error.copy()

    def give(self) raises ObserveError -> Self.T:
        """The value, or the error raised."""
        if self.error:
            raise self.error.value().copy()
        return self.value.value().copy()


struct _Script[T: Copyable & Deinitable & Movable](Movable):
    """Answers per key: queued ones first, then the steady one."""

    var steady_keys: List[String]
    """The keys with a steady answer."""
    var steady: List[Self.T]
    """The steady answers, by position of their key."""
    var queued_keys: List[String]
    """The keys of the queued answers, oldest first."""
    var queued: List[Self.T]
    """The queued answers, by position of their key."""

    def __init__(out self):
        self.steady_keys = List[String]()
        self.steady = List[Self.T]()
        self.queued_keys = List[String]()
        self.queued = List[Self.T]()

    def set(mut self, key: String, answer: Self.T):
        """Gives `answer` on every call for `key` from now on."""
        for i in range(len(self.steady_keys)):
            if self.steady_keys[i] == key:
                self.steady[i] = answer.copy()
                return
        self.steady_keys.append(key)
        self.steady.append(answer.copy())

    def queue(mut self, key: String, answer: Self.T):
        """Gives `answer` on the next call for `key`, once, after the ones queued before it."""
        self.queued_keys.append(key)
        self.queued.append(answer.copy())

    def next(mut self, key: String) -> Optional[Self.T]:
        """The answer of the next call for `key`: the oldest queued one, else the steady one, else none."""
        for i in range(len(self.queued_keys)):
            if self.queued_keys[i] == key:
                _ = self.queued_keys.pop(i)
                return Optional[Self.T](self.queued.pop(i))
        for i in range(len(self.steady_keys)):
            if self.steady_keys[i] == key:
                return Optional[Self.T](self.steady[i].copy())
        return None


def _ok[T: Copyable & Deinitable & Movable](value: T) -> _Ans[T]:
    """A successful answer."""
    return _Ans[T](Optional[T](value.copy()), None)


def _err[T: Copyable & Deinitable & Movable](error: ObserveError) -> _Ans[T]:
    """A failing answer."""
    return _Ans[T](None, Optional[ObserveError](error.copy()))


struct _ManagerState(Movable):
    """The script and the log of a `FakeServiceManager`."""

    var lock: SpinMutex
    """Guards the rest."""
    var answers: _Script[_Ans[UnitState]]
    """The answers per unit."""
    var calls: List[String]
    """The units asked about."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.answers = _Script[_Ans[UnitState]]()
        self.calls = List[String]()


struct FakeServiceManager(ServiceManager, Copyable, Movable):
    """A service manager that answers what it is told, per unit and per call."""

    var _state: ArcPointer[_ManagerState]
    """The shared script and log."""

    def __init__(out self):
        self._state = ArcPointer[_ManagerState](_ManagerState())

    def set(self, unit: String, active: ActiveState, main_pid: Optional[UInt32]):
        """`unit` is in `active` with `main_pid` on every call from now on; its sub state is the Debug name of `active` in
        lower case, and it has no restarts."""
        self.set_state(unit, UnitState(active, active.lower(), main_pid, None))

    def set_state(self, unit: String, state: UnitState):
        """`unit` is `state` on every call from now on."""
        self._state[].lock.lock()
        self._state[].answers.set(unit, _ok(state))
        self._state[].lock.unlock()

    def then(self, unit: String, state: UnitState):
        """The next call for `unit` answers `state`, once."""
        self._state[].lock.lock()
        self._state[].answers.queue(unit, _ok(state))
        self._state[].lock.unlock()

    def then_error(self, unit: String, error: ObserveError):
        """The next call for `unit` fails with `error`, once."""
        self._state[].lock.lock()
        self._state[].answers.queue(unit, _err[UnitState](error))
        self._state[].lock.unlock()

    def fail(self, unit: String):
        """Every call for `unit` fails from now on, with the reason `failed on command`."""
        self._state[].lock.lock()
        self._state[].answers.set(unit, _err[UnitState](ObserveError.manager(unit, "failed on command")))
        self._state[].lock.unlock()

    def calls(self) -> List[String]:
        """The units asked about, in order."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def unit_state(self, unit: String) raises ObserveError -> UnitState:
        """The scripted answer for `unit`; a unit nothing was scripted for is not found."""
        self._state[].lock.lock()
        self._state[].calls.append(unit)
        var answer = self._state[].answers.next(unit)
        self._state[].lock.unlock()
        if answer:
            return answer.value().give()
        return UnitState(ActiveState.NOT_FOUND, "dead", None, None)


struct _ProcessState(Movable):
    """The script and the log of a `FakeProcessProbe`."""

    var lock: SpinMutex
    """Guards the rest."""
    var identity: _Script[_Ans[ProcessIdentity]]
    """The identity answers per pid."""
    var stat: _Script[_Ans[ExeStat]]
    """The stat answers per pid."""
    var digest: _Script[_Ans[Digest]]
    """The digest answers per pid."""
    var digest_calls: Int
    """How many digests were taken."""
    var calls: List[String]
    """Every call, in order."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.identity = _Script[_Ans[ProcessIdentity]]()
        self.stat = _Script[_Ans[ExeStat]]()
        self.digest = _Script[_Ans[Digest]]()
        self.digest_calls = 0
        self.calls = List[String]()


def _no_such_process(pid: UInt32) -> ObserveError:
    """The answer for a pid nothing was scripted for."""
    return ObserveError.process(pid, "no such process")


struct FakeProcessProbe(ProcessProbe, Copyable, Movable):
    """A process table that answers what it is told, and counts the digests taken."""

    var _state: ArcPointer[_ProcessState]
    """The shared script and log."""

    def __init__(out self):
        self._state = ArcPointer[_ProcessState](_ProcessState())

    def set(self, pid: UInt32, start_time: UInt64, stat: ExeStat, digest: Digest):
        """`pid` started at `start_time` and runs an executable of `stat` whose digest is `digest`, on every call from now on."""
        var key = String(pid)
        self._state[].lock.lock()
        self._state[].identity.set(key, _ok(ProcessIdentity(pid, start_time)))
        self._state[].stat.set(key, _ok(stat))
        self._state[].digest.set(key, _ok(digest))
        self._state[].lock.unlock()

    def then_identity(self, pid: UInt32, identity: ProcessIdentity):
        """The next identity read of `pid` answers `identity`, once."""
        self._state[].lock.lock()
        self._state[].identity.queue(String(pid), _ok(identity))
        self._state[].lock.unlock()

    def then_identity_error(self, pid: UInt32, error: ObserveError):
        """The next identity read of `pid` fails with `error`, once."""
        self._state[].lock.lock()
        self._state[].identity.queue(String(pid), _err[ProcessIdentity](error))
        self._state[].lock.unlock()

    def set_stat(self, pid: UInt32, stat: ExeStat):
        """Every stat of `pid`'s executable answers `stat` from now on."""
        self._state[].lock.lock()
        self._state[].stat.set(String(pid), _ok(stat))
        self._state[].lock.unlock()

    def set_stat_error(self, pid: UInt32, error: ObserveError):
        """Every stat of `pid`'s executable fails with `error` from now on."""
        self._state[].lock.lock()
        self._state[].stat.set(String(pid), _err[ExeStat](error))
        self._state[].lock.unlock()

    def set_digest(self, pid: UInt32, digest: Digest):
        """Every digest of `pid`'s executable answers `digest` from now on."""
        self._state[].lock.lock()
        self._state[].digest.set(String(pid), _ok(digest))
        self._state[].lock.unlock()

    def set_digest_error(self, pid: UInt32, error: ObserveError):
        """Every digest of `pid`'s executable fails with `error` from now on."""
        self._state[].lock.lock()
        self._state[].digest.set(String(pid), _err[Digest](error))
        self._state[].lock.unlock()

    def digest_calls(self) -> Int:
        """How many digests were taken."""
        self._state[].lock.lock()
        var n = self._state[].digest_calls
        self._state[].lock.unlock()
        return n

    def calls(self) -> List[String]:
        """Every call, in order: `identity`, `exe_stat` or `exe_digest`."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def identity(self, pid: UInt32) raises ObserveError -> ProcessIdentity:
        """The scripted identity of `pid`; a pid nothing was scripted for is an error."""
        self._state[].lock.lock()
        self._state[].calls.append("identity")
        var answer = self._state[].identity.next(String(pid))
        self._state[].lock.unlock()
        if answer:
            return answer.value().give()
        raise _no_such_process(pid)

    def exe_stat(self, pid: UInt32) raises ObserveError -> ExeStat:
        """The scripted stat of `pid`'s executable; a pid nothing was scripted for is an error."""
        self._state[].lock.lock()
        self._state[].calls.append("exe_stat")
        var answer = self._state[].stat.next(String(pid))
        self._state[].lock.unlock()
        if answer:
            return answer.value().give()
        raise _no_such_process(pid)

    def exe_digest(self, pid: UInt32) raises ObserveError -> Digest:
        """The scripted digest of `pid`'s executable; a pid nothing was scripted for is an error."""
        self._state[].lock.lock()
        self._state[].digest_calls += 1
        self._state[].calls.append("exe_digest")
        var answer = self._state[].digest.next(String(pid))
        self._state[].lock.unlock()
        if answer:
            return answer.value().give()
        raise _no_such_process(pid)


struct _HealthState(Movable):
    """The script and the log of a `FakeHealthClient`."""

    var lock: SpinMutex
    """Guards the rest."""
    var answers: _Script[_Ans[HealthReply]]
    """The answers per URL."""
    var requests: List[String]
    """The URLs asked, in order."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.answers = _Script[_Ans[HealthReply]]()
        self.requests = List[String]()


struct FakeHealthClient(HealthClient, Copyable, Movable):
    """A health client that answers what it is told, per URL, and records every URL asked."""

    var _state: ArcPointer[_HealthState]
    """The shared script and log."""

    def __init__(out self):
        self._state = ArcPointer[_HealthState](_HealthState())

    def answer(self, url: String, status: UInt16):
        """Every GET of `url` answers `status` from now on."""
        self.answer_body(url, status, List[UInt8]())

    def answer_body(self, url: String, status: UInt16, body: List[UInt8]):
        """Every GET of `url` answers `status` with the first bytes of its body `body` from now on."""
        self._state[].lock.lock()
        self._state[].answers.set(url, _ok(HealthReply(status, len(body), body)))
        self._state[].lock.unlock()

    def then(self, url: String, reply: HealthReply):
        """The next GET of `url` answers `reply`, once."""
        self._state[].lock.lock()
        self._state[].answers.queue(url, _ok(reply))
        self._state[].lock.unlock()

    def then_error(self, url: String, error: ObserveError):
        """The next GET of `url` fails with `error`, once."""
        self._state[].lock.lock()
        self._state[].answers.queue(url, _err[HealthReply](error))
        self._state[].lock.unlock()

    def requests(self) -> List[String]:
        """The URLs asked, in order."""
        self._state[].lock.lock()
        var out = self._state[].requests.copy()
        self._state[].lock.unlock()
        return out^

    def get(self, url: HealthUrl, deadline: Deadline) raises ObserveError -> HealthReply:
        """The scripted answer for `url`; a URL nothing was scripted for does not answer. The deadline is ignored."""
        var text = String(url)
        self._state[].lock.lock()
        self._state[].requests.append(text)
        var answer = self._state[].answers.next(text)
        self._state[].lock.unlock()
        if answer:
            return answer.value().give()
        raise ObserveError.unreachable(text, "nothing listens")


struct _SealState(Movable):
    """The seals of a `FakeExpectedExe`."""

    var lock: SpinMutex
    """Guards the rest."""
    var keys: List[String]
    """The service and version of each seal, joined by a space (neither holds one)."""
    var digests: List[Digest]
    """The digest of each seal."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.keys = List[String]()
        self.digests = List[Digest]()


struct FakeExpectedExe(ExpectedExe, Copyable, Movable):
    """The sealed executable digests, per service and version."""

    var _state: ArcPointer[_SealState]
    """The shared seals."""

    def __init__(out self):
        self._state = ArcPointer[_SealState](_SealState())

    def seal(self, service: String, version: String, digest: Digest):
        """`version` of `service` was sealed with an executable of `digest`."""
        var key = service + " " + version
        self._state[].lock.lock()
        for i in range(len(self._state[].keys)):
            if self._state[].keys[i] == key:
                self._state[].digests[i] = digest.copy()
                self._state[].lock.unlock()
                return
        self._state[].keys.append(key)
        self._state[].digests.append(digest.copy())
        self._state[].lock.unlock()

    def digest(self, service: String, version: String) -> Optional[Digest]:
        """The digest sealed for `version` of `service`, none when there is no seal."""
        var key = service + " " + version
        var found = Optional[Digest]()
        self._state[].lock.lock()
        for i in range(len(self._state[].keys)):
            if self._state[].keys[i] == key:
                found = Optional[Digest](self._state[].digests[i].copy())
                break
        self._state[].lock.unlock()
        return found^
