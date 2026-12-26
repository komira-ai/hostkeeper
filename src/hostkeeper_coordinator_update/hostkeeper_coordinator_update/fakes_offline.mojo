# =============================================================================
# fakes_offline.mojo -- the fakes the tests of the offline verifier use.
# =============================================================================
#
# The port of `Recorder` and `TrustAllBut` of
# crates/xtask/src/coordinator_update/offline_tests.rs. Each fake keeps its
# record behind an `ArcPointer`, so a copy made with `share()` and handed to
# an `OfflineGh` writes the record the test reads.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_update.ports import ExecSealed, FileTrust, Ran, Sealed


struct _ExecState(Movable):
    var runs: List[Sealed]
    var can_start: Bool
    var start_error: String
    var ran: Ran

    def __init__(out self, can_start: Bool, start_error: String, var ran: Ran):
        self.runs = List[Sealed]()
        self.can_start = can_start
        self.start_error = start_error.copy()
        self.ran = ran^


struct FakeExecSealed(ExecSealed, Movable):
    """An `ExecSealed` that records each run and answers the same `Ran`, or
    that it could not start, every time."""

    var _state: ArcPointer[_ExecState]

    def __init__(out self, var state: ArcPointer[_ExecState]):
        self._state = state^

    @staticmethod
    def says(success: Bool, stdout: String, stderr: List[UInt8]) -> FakeExecSealed:
        """A fake whose runs end as `success` with the text `stdout` and the
        bytes `stderr`."""
        var out = List[UInt8]()
        out.extend(Span(stdout.as_bytes()))
        return FakeExecSealed(ArcPointer[_ExecState](_ExecState(True, String(), Ran(success, out^, stderr.copy()))))

    @staticmethod
    def cannot_start(why: String) -> FakeExecSealed:
        """A fake whose every run fails to start, with `why`."""
        return FakeExecSealed(
            ArcPointer[_ExecState](_ExecState(False, why, Ran(False, List[UInt8](), List[UInt8]())))
        )

    def share(self) -> FakeExecSealed:
        """Another handle on the same record."""
        return FakeExecSealed(self._state.copy())

    def runs(self) -> List[Sealed]:
        """Every run asked for, in order."""
        return self._state[].runs.copy()

    def spawn_sealed(mut self, run: Sealed) raises -> Ran:
        self._state[].runs.append(run.copy())
        if not self._state[].can_start:
            raise Error(self._state[].start_error)
        return self._state[].ran.copy()


struct _TrustState(Movable):
    var refused: List[String]
    var reason: String
    var checked: List[String]

    def __init__(out self, var refused: List[String], reason: String):
        self.refused = refused^
        self.reason = reason.copy()
        self.checked = List[String]()


struct FakeTrust(FileTrust, Movable):
    """A `FileTrust` that trusts every file but the ones it is given, which
    it refuses with a reason; it records each path it is asked about."""

    var _state: ArcPointer[_TrustState]

    def __init__(out self, var state: ArcPointer[_TrustState]):
        self._state = state^

    @staticmethod
    def trusting_all() -> FakeTrust:
        """A fake that trusts every file."""
        return FakeTrust(ArcPointer[_TrustState](_TrustState(List[String](), String())))

    @staticmethod
    def all_but(path: String) -> FakeTrust:
        """A fake that trusts every file but `path`, which it refuses with
        `not this one`."""
        var refused = List[String]()
        refused.append(path.copy())
        return FakeTrust(ArcPointer[_TrustState](_TrustState(refused^, String("not this one"))))

    def share(self) -> FakeTrust:
        """Another handle on the same record."""
        return FakeTrust(self._state.copy())

    def checked(self) -> List[String]:
        """Every path asked about, in order."""
        return self._state[].checked.copy()

    def check(mut self, path: String) -> Optional[String]:
        self._state[].checked.append(path.copy())
        for i in range(len(self._state[].refused)):
            if self._state[].refused[i] == path:
                return Optional[String](self._state[].reason.copy())
        return Optional[String]()
