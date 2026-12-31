# =============================================================================
# step_log.mojo -- what a launcher hands its log after each run of a step: how the program ended and what was kept of its
# output.
# =============================================================================
#
# The port of `Captured` and `StepLog` of crates/hostkeeper-steps/src/systemd.rs; the rest of that file (the systemd launcher
# and its spawner) is not ported in this step.
#
# Deviations from the Rust: `StepLog` is a trait of a handle (`Arc<dyn Fn(&str, &Captured)>` in Rust): a launcher is generic in
# its log, and a handle's copies share what it keeps; the launcher that has no log (Rust's `Option<StepLog>` that is `None`)
# holds a `NoLog`. `Captured` writes its code as Rust's `Debug` does and the size of each stream, where Rust writes the rings.
# =============================================================================

from hostkeeper_steps.capture import Ring


struct Captured(Copyable, Equatable, Movable, Writable):
    """How a program ended, and what is kept of its output."""

    var code: Optional[Int]
    """The exit status; nothing when the program was killed by a signal."""
    var stdout: Ring
    """The last `RING_BYTES` of its standard output."""
    var stderr: Ring
    """The last `RING_BYTES` of its standard error."""

    def __init__(out self, var code: Optional[Int], var stdout: Ring, var stderr: Ring):
        self.code = code^
        self.stdout = stdout^
        self.stderr = stderr^

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.code) != Bool(other.code):
            return False
        if self.code and self.code.value() != other.code.value():
            return False
        return self.stdout == other.stdout and self.stderr == other.stderr

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes the code, then the number of bytes each stream kept."""
        writer.write("Captured { code: ")
        if self.code:
            writer.write("Some(", self.code.value(), ")")
        else:
            writer.write("None")
        writer.write(
            ", stdout: ", len(self.stdout.bytes()), " bytes, stderr: ", len(self.stderr.bytes()), " bytes }"
        )


trait StepLog(Copyable, Deinitable, Movable):
    """Where a launcher gives the unit and what it captured after each run of a step."""

    def log(self, unit: String, captured: Captured):
        """Takes what the run of `unit` captured."""
        ...


struct NoLog(StepLog, Copyable, Movable):
    """The log of a launcher that has none: it takes what it is given and does nothing."""

    def __init__(out self):
        pass

    def log(self, unit: String, captured: Captured):
        pass
