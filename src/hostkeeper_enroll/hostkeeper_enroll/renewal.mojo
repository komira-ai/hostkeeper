# =============================================================================
# renewal.mojo -- what the enrollment loop last said of the host's certificate,
# kept where the daemon's heartbeat reads it: the last second the current
# certificate is valid, and why the last step failed, if it did.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/renewal.rs. `RenewalState` is a
# handle: its copies share one cell behind an `ArcPointer`, guarded by komira's
# `SpinMutex`, as the Rust `Arc<Mutex<Renewal>>` is shared by its clones. The
# loop (`Enroller.run_loop`) writes it after each step and the heartbeat reads it.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_enroll.enroller_types import Enrollment, StepResult


@fieldwise_init
struct Renewal(Copyable, Equatable, Movable):
    """What the enrollment loop's last step left."""

    var not_after: Optional[UInt64]
    """The last second the host's current certificate is valid, in seconds since the epoch; none while the host holds no
    certificate."""
    var last_error: Optional[String]
    """Why the last step (of enrollment or renewal, or of opening the enroller) failed, as its error says it; none once a
    step succeeds."""

    def __init__(out self):
        self.not_after = Optional[UInt64]()
        self.last_error = Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return self.not_after == other.not_after and self.last_error == other.last_error

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _Cell(Movable):
    var lock: SpinMutex
    var renewal: Renewal

    def __init__(out self):
        self.lock = SpinMutex()
        self.renewal = Renewal()


struct RenewalState(Copyable, Movable):
    """The enrollment loop's `Renewal`, shared by every copy of the handle. It starts with no certificate and no error."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self):
        self._cell = ArcPointer[_Cell](_Cell())

    def get(self) -> Renewal:
        """What the last step left."""
        self._cell[].lock.lock()
        var out = self._cell[].renewal.copy()
        self._cell[].lock.unlock()
        return out^

    def failed(self, why: String):
        """Notes that a step failed for `why`, before any enroller step could say otherwise (the enroller could not be
        opened): the certificate stays as it was noted."""
        self._cell[].lock.lock()
        self._cell[].renewal.last_error = Optional[String](why.copy())
        self._cell[].lock.unlock()

    def record(self, step: StepResult, enrollment: Enrollment):
        """Notes the end of a step that came to `step` and left the host's enrollment at `enrollment`: the certificate's end
        is the enrollment's (none for a host not enrolled; kept as it was when the pki directory could not be read), and the
        error is the step's, cleared by a step that succeeded."""
        self._cell[].lock.lock()
        if enrollment.kind == Enrollment.ENROLLED:
            self._cell[].renewal.not_after = Optional[UInt64](enrollment.not_after)
        elif enrollment.kind == Enrollment.UNENROLLED or enrollment.kind == Enrollment.PENDING:
            self._cell[].renewal.not_after = Optional[UInt64]()
        if step.error:
            self._cell[].renewal.last_error = Optional[String](String(step.error.value()))
        else:
            self._cell[].renewal.last_error = Optional[String]()
        self._cell[].lock.unlock()
