# =============================================================================
# passwords.mojo -- the password policy, the stored hash and the cap on hashes in flight.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/password.rs over komira's `password` (Argon2id) and `unicode_norm` (NFKC).
# FOUNDATION SHELL: the types and constructors below are the contract the `Api` is built over (api.mojo); the accounts work
# of this step adds `PasswordError`, `PolicyError`, `Verdict`, `Passwords.new`, `hash`, `check_policy`, `verify`,
# `verify_absent` and the counters' getters, and `HashSlots.try_acquire`, and keeps every name here. No crypto is written in Mojo.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex


struct PasswordSettings(Copyable, Equatable, Movable, Writable):
    """The cost of a hash and the shortest password."""

    var memory_kib: Int
    var iterations: Int
    var parallelism: Int
    var min_length: Int
    """The shortest password, in characters."""

    def __init__(out self, memory_kib: Int = 19456, iterations: Int = 2, parallelism: Int = 1, min_length: Int = 12):
        """The OWASP minimum: 19456 KiB, 2 passes, 1 lane, 12 characters."""
        self.memory_kib = memory_kib
        self.iterations = iterations
        self.parallelism = parallelism
        self.min_length = min_length

    def __eq__(self, other: Self) -> Bool:
        return (
            self.memory_kib == other.memory_kib
            and self.iterations == other.iterations
            and self.parallelism == other.parallelism
            and self.min_length == other.min_length
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "PasswordSettings { memory_kib: ", self.memory_kib, ", iterations: ", self.iterations,
            ", parallelism: ", self.parallelism, ", min_length: ", self.min_length, " }",
        )


struct StoredHash(Copyable, Equatable, Movable, Writable):
    """A password hash as stored: an Argon2id PHC string. Its text is never printed."""

    var _text: String

    def __init__(out self, text: String):
        self._text = text.copy()

    def as_str(self) -> String:
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("StoredHash(..)")


struct Passwords(Movable):
    """The password policy of one coordinator."""

    var settings: PasswordSettings
    var dummy: StoredHash
    """The hash an absent user is verified against, so that the work is that of a real one."""
    var verifies: UInt64
    """How many verifies were made (a test reads it)."""
    var argon2_runs: UInt64
    """How many Argon2 runs verifies spent."""

    def __init__(out self, var settings: PasswordSettings, var dummy: StoredHash):
        """The plain fields; `Passwords.new` (added by the accounts group) validates `settings` and makes `dummy`."""
        self.settings = settings^
        self.dummy = dummy^
        self.verifies = 0
        self.argon2_runs = 0


struct SlotCell(Movable):
    """What the copies of a `HashSlots` share."""

    var mutex: SpinMutex
    var max: Int
    var running: Int

    def __init__(out self, max: Int):
        self.mutex = SpinMutex()
        self.max = max
        self.running = 0


struct HashSlots(Copyable, Movable):
    """The cap on the password hashes at once (the Rust limiter of concurrent hashes), sized at start. A copy shares the count."""

    var _cell: ArcPointer[SlotCell]

    def __init__(out self, max: Int):
        """A cap of `max` hashes at once; 0 is made 1."""
        var cap = max
        if cap < 1:
            cap = 1
        self._cell = ArcPointer[SlotCell](SlotCell(cap))
