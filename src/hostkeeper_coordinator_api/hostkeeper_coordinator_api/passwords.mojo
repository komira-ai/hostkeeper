# =============================================================================
# passwords.mojo -- the password policy, the stored hash and the cap on hashes in flight.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/password.rs over komira's `password` (Argon2id) and `unicode_norm` (NFKC): a hash is an
# Argon2id PHC string with a 16 byte salt from the system's random bytes, a password is NFKC normalised before it is hashed, compared or
# measured, and a login for a user that cannot log in spends one verify against a fixed hash (`verify_absent`). No crypto is written here.
#
# Differences from the Rust, each a test:
# - komira's `Argon2idHash` reads only `$argon2id$v=19$` with at most 262144 KiB, 16 passes and 16 lanes, and a tag of 16 to 64 bytes.
#   A stored Argon2i or Argon2d hash, or a `v=16` one, is therefore unreadable here: it is `Verdict.WRONG` and spends one Argon2 run (the
#   work of an absent user), where the Rust verifies it and replaces it. No release of the coordinator ever wrote one.
# - `Passwords.new()` refuses settings above komira's caps (`memory cost is too large`, `too many threads`, `time cost is too large`)
#   after the checks `argon2::Params::new` makes, because a hash made under them could never be read back.
# - komira refuses a password over 1024 bytes: a password of at most 256 bytes whose NFKC form is longer (85 characters of U+FDFA)
#   is a `PasswordError.HASH` of `hash`, where the Rust hashes it.
# - the counters are public fields (`verifies`, `argon2_runs`), and a `HashSlot` is a guard with `release` (idempotent with its destructor).
# =============================================================================

from std.memory import ArcPointer

from password import (
    ARGON2ID_MAX_ITERATIONS,
    ARGON2ID_MAX_MEMORY_KIB,
    ARGON2ID_MAX_PARALLELISM,
    Argon2idCost,
    Argon2idHash,
)
from sync import SpinMutex
from unicode_norm import nfkc

comptime MAX_PASSWORD_BYTES: Int = 256
"""The most bytes of a password, as typed (the coordinator's own cap; komira's is 1024)."""

comptime _MAX_LANES: Int = 0xFFFFFF
"""The most lanes `argon2::Params::new` takes."""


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


struct PasswordError(Copyable, Equatable, Movable, Writable):
    """Why the passwords cannot be set up or a hash cannot be made: `PARAMS` (the Argon2id parameters are outside what the algorithm,
    or komira, takes) or `HASH` (the hash could not be made)."""

    comptime PARAMS: UInt8 = 0
    comptime HASH: UInt8 = 1

    var kind: UInt8
    var why: String
    """What the algorithm said."""

    def __init__(out self, kind: UInt8, why: String):
        self.kind = kind
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.PARAMS:
            writer.write("the password hash parameters are refused: ", self.why)
        else:
            writer.write("a password could not be hashed: ", self.why)


struct PolicyError(Copyable, Equatable, Movable, Writable):
    """Why a new password is refused. The texts name the rule, never the password."""

    comptime TOO_SHORT: UInt8 = 0
    comptime TOO_LONG: UInt8 = 1
    comptime SAME_AS_USER_NAME: UInt8 = 2
    comptime SAME_AS_CURRENT: UInt8 = 3

    var kind: UInt8
    var min: Int
    """For `TOO_SHORT`, the setting `--password-min-length`."""

    def __init__(out self, kind: UInt8, min: Int = 0):
        self.kind = kind
        self.min = min

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.min == other.min

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_SHORT:
            writer.write("the password must be at least ", self.min, " characters")
        elif self.kind == Self.TOO_LONG:
            writer.write("the password must be at most ", MAX_PASSWORD_BYTES, " bytes")
        elif self.kind == Self.SAME_AS_USER_NAME:
            writer.write("the password must not be the user name")
        else:
            writer.write("the new password must differ from the current one")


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


struct Verdict(Copyable, Movable):
    """The answer of `Passwords.verify`: `WRONG` (the password is wrong, or the stored hash is not one this reads), or `RIGHT` with the hash to
    store in its place when the stored one is weaker than the settings."""

    comptime WRONG: UInt8 = 0
    comptime RIGHT: UInt8 = 1

    var kind: UInt8
    var rehash: Optional[StoredHash]
    """For `RIGHT`, the new hash to store; none when the stored one is as strong as the settings."""

    def __init__(out self, kind: UInt8, var rehash: Optional[StoredHash] = Optional[StoredHash]()):
        self.kind = kind
        self.rehash = rehash^


def _judged(settings: PasswordSettings) raises PasswordError:
    """Refuses `settings` the algorithm refuses, in the order `argon2::Params::new` judges them, then those above komira's caps."""
    var m = settings.memory_kib
    var t = settings.iterations
    var p = settings.parallelism
    if m < 8:
        raise PasswordError(PasswordError.PARAMS, "memory cost is too small")
    if p < 1:
        raise PasswordError(PasswordError.PARAMS, "not enough threads")
    if p > _MAX_LANES:
        raise PasswordError(PasswordError.PARAMS, "too many threads")
    if m < 8 * p:
        raise PasswordError(PasswordError.PARAMS, "memory cost is too small")
    if t < 1:
        raise PasswordError(PasswordError.PARAMS, "time cost is too small")
    if m > ARGON2ID_MAX_MEMORY_KIB:
        raise PasswordError(PasswordError.PARAMS, "memory cost is too large")
    if p > ARGON2ID_MAX_PARALLELISM:
        raise PasswordError(PasswordError.PARAMS, "too many threads")
    if t > ARGON2ID_MAX_ITERATIONS:
        raise PasswordError(PasswordError.PARAMS, "time cost is too large")


def _hash_with(cost: Argon2idCost, normalised: String) raises PasswordError -> StoredHash:
    """The hash of the already normalised `normalised` at `cost`, with a fresh salt."""
    try:
        return StoredHash(Argon2idHash.create(normalised, cost).as_str())
    except e:
        raise PasswordError(PasswordError.HASH, String(e))


def _char_count(text: String) -> Int:
    """The Unicode scalar values of `text`: its bytes that are not continuation bytes."""
    var bytes = text.as_bytes()
    var count = 0
    for i in range(len(bytes)):
        if (Int(bytes[i]) & 0xC0) != 0x80:
            count += 1
    return count


struct Passwords(Movable, Writable):
    """The password policy of one coordinator."""

    var settings: PasswordSettings
    var dummy: StoredHash
    """The hash an absent user is verified against, so that the work is that of a real one."""
    var verifies: UInt64
    """How many verifies were made (a test reads it)."""
    var argon2_runs: UInt64
    """How many Argon2 runs verifies spent."""

    def __init__(out self, var settings: PasswordSettings, var dummy: StoredHash):
        """The plain fields; `Passwords.new()` validates `settings` and makes `dummy`."""
        self.settings = settings^
        self.dummy = dummy^
        self.verifies = 0
        self.argon2_runs = 0

    @staticmethod
    def new(var settings: PasswordSettings) raises PasswordError -> Self:
        """Passwords under `settings`. Makes the fixed hash `verify_absent` verifies against, so it costs one hash. Raises `PARAMS` for
        parameters outside the algorithm's range or komira's, `HASH` when the system's random bytes fail."""
        _judged(settings)
        var cost = Argon2idCost(settings.memory_kib, settings.iterations, settings.parallelism)
        # One byte past the longest password a login takes, so no login can match it.
        var dummy = _hash_with(cost, String("x") * (MAX_PASSWORD_BYTES + 1))
        return Self(settings^, dummy^)

    def _cost(self) -> Argon2idCost:
        return Argon2idCost(self.settings.memory_kib, self.settings.iterations, self.settings.parallelism)

    def hash(self, password: String) raises PasswordError -> StoredHash:
        """The hash of `password` (NFKC first) under the settings, with a fresh salt. The policy is `check_policy`'s, not checked here."""
        return _hash_with(self._cost(), nfkc(password))

    def check_policy(self, new: String, username: String, current: Optional[String]) raises PolicyError:
        """Whether `new` may be the password of `username`, whose password in use is `current` (none: a first choice). Raises the first rule
        `new` breaks: too long (as typed), too short (in characters, normalised), the user name, the current password."""
        if new.byte_length() > MAX_PASSWORD_BYTES:
            raise PolicyError(PolicyError.TOO_LONG)
        var normal = nfkc(new)
        if _char_count(normal) < self.settings.min_length:
            raise PolicyError(PolicyError.TOO_SHORT, self.settings.min_length)
        if normal == nfkc(username):
            raise PolicyError(PolicyError.SAME_AS_USER_NAME)
        if current and normal == nfkc(current.value()):
            raise PolicyError(PolicyError.SAME_AS_CURRENT)

    def verify(mut self, password: String, stored: StoredHash) -> Verdict:
        """Checks `password` against `stored`. A stored string that is not a hash komira reads is `WRONG`, after the work of one hash; a
        password over the cap is never right, and is verified as the empty text so that the work stays bounded."""
        self.verifies += 1
        var oversize = password.byte_length() > MAX_PASSWORD_BYTES
        var text = String() if oversize else nfkc(password)
        var parsed = Argon2idHash.from_encoded(stored.as_str())
        var cost = parsed.cost()
        if not cost:
            try:
                _ = self._counted_hash(text)
            except:
                pass
            return Verdict(Verdict.WRONG)
        var matched = parsed.verify(text)
        self.argon2_runs += 1
        if oversize or not matched:
            return Verdict(Verdict.WRONG)
        var rehash = Optional[StoredHash]()
        if self._is_weaker(cost.value()):
            try:
                rehash = Optional[StoredHash](self._counted_hash(text))
            except:
                pass
        return Verdict(Verdict.RIGHT, rehash^)

    def verify_absent(mut self, password: String):
        """One verify against the fixed hash, for a login that cannot succeed, so it costs what a real one does."""
        _ = self.verify(password, self.dummy.copy())

    def _counted_hash(mut self, normalised: String) raises PasswordError -> StoredHash:
        """The one place a verify hashes (a rehash, or the work spent for an unreadable string); the run is counted after it returns."""
        try:
            var hashed = _hash_with(self._cost(), normalised)
            self.argon2_runs += 1
            return hashed^
        except e:
            self.argon2_runs += 1
            raise e^

    def _is_weaker(self, stored: Argon2idCost) -> Bool:
        return (
            stored.memory_kib < self.settings.memory_kib
            or stored.iterations < self.settings.iterations
            or stored.parallelism < self.settings.parallelism
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Passwords { settings: ", self.settings, ", .. }")


struct SlotCell(Movable):
    """What the copies of a `HashSlots` share."""

    var mutex: SpinMutex
    var max: Int
    var running: Int

    def __init__(out self, max: Int):
        self.mutex = SpinMutex()
        self.max = max
        self.running = 0


def _give_back(cell: ArcPointer[SlotCell]):
    """One slot taken is given back (never below none running)."""
    cell[].mutex.lock()
    if cell[].running > 0:
        cell[].running -= 1
    cell[].mutex.unlock()


struct HashSlot(Movable):
    """One hash's place under the cap, given back when the guard is destroyed or released."""

    var _cell: ArcPointer[SlotCell]
    var _held: Bool

    def __init__(out self, var cell: ArcPointer[SlotCell]):
        self._cell = cell^
        self._held = True

    def release(mut self):
        """Gives the slot back now; a slot released gives nothing back when it is destroyed."""
        if self._held:
            self._held = False
            _give_back(self._cell)

    def __del__(deinit self):
        if self._held:
            _give_back(self._cell)


struct HashSlots(Copyable, Movable):
    """The cap on the password hashes at once (the Rust limiter of concurrent hashes), sized at start. A copy shares the count."""

    var _cell: ArcPointer[SlotCell]

    def __init__(out self, max: Int):
        """A cap of `max` hashes at once; 0 is made 1."""
        var cap = max
        if cap < 1:
            cap = 1
        self._cell = ArcPointer[SlotCell](SlotCell(cap))

    def try_acquire(self) -> Optional[HashSlot]:
        """A slot, or none when the cap's hashes are already running."""
        self._cell[].mutex.lock()
        if self._cell[].running >= self._cell[].max:
            self._cell[].mutex.unlock()
            return Optional[HashSlot]()
        self._cell[].running += 1
        self._cell[].mutex.unlock()
        return Optional[HashSlot](HashSlot(self._cell.copy()))

    def running(self) -> Int:
        """How many hashes hold a slot now."""
        self._cell[].mutex.lock()
        var out = self._cell[].running
        self._cell[].mutex.unlock()
        return out
