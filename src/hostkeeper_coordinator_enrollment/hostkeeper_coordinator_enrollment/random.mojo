# =============================================================================
# random.mojo -- the random source of the coordinator's enrollment, and the single-use nonces a Poll is signed over.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/enrollment/nonce.rs (the header of `hostkeeper/agent/v1/agent.proto`).
# The coordinator chooses each nonce, `NONCE_BYTES` random bytes, gives it in the answer to a `Poll`, and remembers it for
# the request it was given for. A signed `Poll` must carry one of them: it is taken when the `Poll` is answered, whatever
# the answer, so it is good for one `Poll`. A request keeps its newest `NONCES_PER_REQUEST` nonces; an older one is
# forgotten. Nonces are kept in memory only: after a restart a daemon's signed `Poll` is refused `bad_signature`, and it
# starts again with an unsigned one, as it does after an answer it lost.
#
# Differences from the Rust:
#   * Rust `Random` is a boxed closure and `Nonces` owns it; Mojo has no closure a struct can keep, so the source is the
#     trait `RandomSource` (`OsRandom` for production, drawing from komira's `system_entropy`, which is AWS-LC's
#     RAND_bytes; `FixedRandom` for tests), and `Nonces` keeps the nonces only: the source is passed to `take` (the Rust
#     `give`). `accept` is the Rust `take`. The Rust `Nonces::fill` (random bytes for the caller) is `RandomSource.fill`.
#   * The Rust map is a `BTreeMap` behind a `Mutex`; here a list of requests and `mut self` (no threads in this step).
# =============================================================================

from crypto import system_entropy

from hostkeeper_enrollment.names import KeyHash

comptime NONCE_BYTES = 32
"""The length of a nonce the coordinator gives, in bytes (the header allows 16 to 64)."""

comptime NONCES_PER_REQUEST = 4
"""How many nonces one request keeps: enough for a daemon that lost an answer or two."""


trait RandomSource(Copyable, Deinitable, Movable):
    """Fills a buffer with random bytes."""

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        """Fills `dst` (all of it) with random bytes; False when it could not."""
        ...


struct OsRandom(Copyable, Movable, RandomSource):
    """The operating system's random bytes (komira's `system_entropy`)."""

    def __init__(out self):
        pass

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        if len(dst) == 0:
            return True
        try:
            system_entropy(Span(dst))
            return True
        except:
            return False


struct FixedRandom(Copyable, Movable, RandomSource):
    """A source for tests: the nonces in `next` first (each is given whole, in order), then bytes that differ at every call
    (a call counter), so a test never runs dry; `fail` makes every call fail without consuming anything."""

    var next: List[List[UInt8]]
    """The buffers to give next, oldest first."""
    var fail: Bool
    """Whether every call fails."""
    var calls: UInt64
    """How many buffers were made from the counter."""

    def __init__(out self):
        self.next = List[List[UInt8]]()
        self.fail = False
        self.calls = 0

    def fill(mut self, mut dst: List[UInt8]) -> Bool:
        if self.fail:
            return False
        if len(self.next) > 0:
            var first = self.next.pop(0)
            dst.clear()
            for i in range(len(first)):
                dst.append(first[i])
            return True
        self.calls += 1
        for i in range(len(dst)):
            var counter = UInt8((self.calls >> UInt64(8 * (i % 8))) & UInt64(0xFF))
            dst[i] = counter ^ UInt8((i * 29 + 7) % 256)
        return True


struct _Given(Copyable, Movable):
    """The nonces given for one request and not yet taken, oldest first."""

    var request: KeyHash
    var nonces: List[List[UInt8]]

    def __init__(out self, var request: KeyHash):
        self.request = request^
        self.nonces = List[List[UInt8]]()


struct Nonces(Copyable, Movable):
    """The nonces given and not yet taken, per request."""

    var _given: List[_Given]

    def __init__(out self):
        self._given = List[_Given]()

    def take[G: RandomSource](mut self, mut random: G, request: KeyHash) -> Optional[List[UInt8]]:
        """A new nonce for `request`, remembered as good for one `Poll`; the request's oldest is forgotten when it has more
        than `NONCES_PER_REQUEST`. None when no random bytes could be had (nothing is changed then)."""
        var nonce = List[UInt8](length=NONCE_BYTES, fill=0)
        if not random.fill(nonce):
            return Optional[List[UInt8]]()
        var at = self._find(request)
        if at < 0:
            self._given.append(_Given(request.copy()))
            at = len(self._given) - 1
        self._given[at].nonces.append(nonce.copy())
        if len(self._given[at].nonces) > NONCES_PER_REQUEST:
            _ = self._given[at].nonces.pop(0)
        return Optional[List[UInt8]](nonce^)

    def accept(mut self, request: KeyHash, nonce: Span[UInt8, _]) -> Bool:
        """Whether `nonce` was given for `request` and not yet taken. It is taken now: a second `Poll` with it is refused."""
        var at = self._find(request)
        if at < 0:
            return False
        var found = -1
        for i in range(len(self._given[at].nonces)):
            if self._same(self._given[at].nonces[i], nonce):
                found = i
                break
        if found < 0:
            return False
        _ = self._given[at].nonces.pop(found)
        if len(self._given[at].nonces) == 0:
            _ = self._given.pop(at)
        return True

    def _find(self, request: KeyHash) -> Int:
        for i in range(len(self._given)):
            if self._given[i].request == request:
                return i
        return -1

    @staticmethod
    def _same(kept: List[UInt8], nonce: Span[UInt8, _]) -> Bool:
        if len(kept) != len(nonce):
            return False
        for i in range(len(kept)):
            if kept[i] != nonce[i]:
                return False
        return True
