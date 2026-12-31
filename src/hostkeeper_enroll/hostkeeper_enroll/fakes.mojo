# =============================================================================
# fakes.mojo -- what the tests of the enroller stand on: the world of one test
# (a coordinator, clocks, entropy, claims, managed preferences and a pki
# directory in a scratch directory), and the small fakes it is made of.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/support.rs, the part that is
# not the coordinator (`fakes_coordinator` holds that, with the wall clock, the
# event log and the constants, and this module re-exports them). A fake is a
# handle: its copies share one state behind an `ArcPointer`, so a test keeps one
# and hands the other to the enroller; the state sits behind a spin lock of
# komira's `sync`.
#
# Where the port differs from the Rust:
# - the Rust `World` fields that tests lock and change (`claims`, `managed`,
#   `image`) are a handle with `set` and `get`, and a plain field of the world;
# - `managed_plist` and `nonce_plist` write the XML of the property list by
#   hand: komira's `write_plist_xml` writes no data and no integers, and the
#   tests need both. The text has no DOCTYPE, which the reader does not need;
# - a world takes its scratch directory from `runtime_paths.test_tmpdir` and
#   removes what an earlier run left in it;
# - `World.enrolled` and the other helpers that assert in Rust raise an error
#   naming what went wrong.
# =============================================================================

from std.memory import ArcPointer

from encoding import base64_encode
from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_config.daemon import Sha256Hex
from libc.at_calls import OpenFlags
from libc.path_calls import FileKind

from hostkeeper_steps._sys import (
    IoError,
    _open,
    _write_all,
    chmod,
    join,
    list_names,
    lstat,
    mkdir_p,
    read_text,
    readlink,
    remove_tree,
    symlink,
    unlink,
    write_private as steps_write_private,
)
from hostkeeper_steps.fakes import FakeClock
from hostkeeper_enroll.testcerts import HOST_ROLE_URI, T0, TestCa, WEEK

from hostkeeper_enroll.claims import ClaimsError, ClaimsSource
from hostkeeper_enroll.enroller import Enroller, RunHooks
from hostkeeper_enroll.enroller_types import (
    EnrollError,
    Enrollment,
    Identity,
    Outcome,
    Ports,
    Settings,
    StepResult,
)
from hostkeeper_enroll.renewal import Renewal, RenewalState
from hostkeeper_enroll.fakes_coordinator import (
    EventLog,
    FakeCoordinator,
    FakeWall,
    HOST,
    IMAGE,
    IssueSpec,
    KeyProbe,
    Op,
    Row,
    contract_poll_message,
    csr_spki,
    not_after_of,
)
from hostkeeper_enroll.key import Entropy, EntropyError, HostKey
from hostkeeper_enroll.managed import ManagedPreferences
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.store_types import FaultGate, KeyFrom, Store, StoreError, StoreLock, Stored
from hostkeeper_enroll.trust import TrustError
from hostkeeper_enroll.verify import sha256_hex
from hostkeeper_enroll.wire import Claims, Reason


def pin_of(ca_der: List[UInt8]) -> Sha256Hex:
    """The pin of a daemon config whose `ca_sha256` is the SHA-256 of `ca_der`."""
    return Sha256Hex.parse(sha256_hex(Span(ca_der))).value().copy()


def names(dir: String) raises IoError -> List[String]:
    """The names in `dir`, sorted."""
    return list_names(dir)


def write_private(path: String, bytes: Span[UInt8, _]) raises IoError:
    """Writes `bytes` to `path` with mode 0600, as the daemon writes a key."""
    steps_write_private(path, bytes)


def host_key(byte: UInt8) raises -> HostKey:
    """The P-256 key of one repeated byte (any byte below 0xff is a valid scalar)."""
    var entropy = ScriptedEntropy([byte])
    return HostKey.generate(entropy)


def pkcs8(byte: UInt8) raises -> List[UInt8]:
    """The PKCS#8 DER of `host_key(byte)`."""
    return host_key(byte).pkcs8_der()


# ---- entropy -----------------------------------------------------------------------------------------------------


struct _ByteCell(Movable):
    var lock: SpinMutex
    var next: UInt8

    def __init__(out self):
        self.lock = SpinMutex()
        self.next = 0


struct SharedEntropy(Copyable, Entropy, Movable):
    """Entropy shared by every enroller of a test: each draw is 32 copies of the next byte, so a key made again is a
    different key."""

    var _state: ArcPointer[_ByteCell]

    def __init__(out self):
        self._state = ArcPointer[_ByteCell](_ByteCell())

    def fill(mut self, mut buf: List[UInt8]) raises EntropyError:
        self._state[].lock.lock()
        self._state[].next += 1
        var byte = self._state[].next
        self._state[].lock.unlock()
        for i in range(len(buf)):
            buf[i] = byte


struct _CountCell(Movable):
    var lock: SpinMutex
    var calls: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.calls = 0


struct ScriptedEntropy(Copyable, Entropy, Movable):
    """Entropy that gives `draws` in turn (each is 32 copies of one byte), then fails."""

    var draws: List[UInt8]
    var _state: ArcPointer[_CountCell]

    def __init__(out self, var draws: List[UInt8]):
        self.draws = draws^
        self._state = ArcPointer[_CountCell](_CountCell())

    def calls(self) -> Int:
        """How many times it was asked, the failed ones included."""
        self._state[].lock.lock()
        var calls = self._state[].calls
        self._state[].lock.unlock()
        return calls

    def fill(mut self, mut buf: List[UInt8]) raises EntropyError:
        self._state[].lock.lock()
        var at = self._state[].calls
        self._state[].calls += 1
        self._state[].lock.unlock()
        if at >= len(self.draws):
            raise EntropyError("no more draws")
        for i in range(len(buf)):
            buf[i] = self.draws[at]


# ---- claims ------------------------------------------------------------------------------------------------------


def claims() -> Claims:
    """The claims of the tests' host."""
    var out = Claims()
    out.machine_id = Optional[String]("0123456789abcdef0123456789abcdef")
    out.product_uuid = Optional[String]("4c4c4544-0000-1000-8000-000000000001")
    out.network_addresses = ["02:00:00:00:00:01"]
    return out^


struct _ClaimsCell(Movable):
    var lock: SpinMutex
    var claims: Claims

    def __init__(out self, var claims: Claims):
        self.lock = SpinMutex()
        self.claims = claims^


struct SharedClaims(ClaimsSource, Copyable, Movable):
    """Claims a test can change between steps, as a host's interfaces or DMI data can change."""

    var _state: ArcPointer[_ClaimsCell]

    def __init__(out self):
        self._state = ArcPointer[_ClaimsCell](_ClaimsCell(claims()))

    def get(self) -> Claims:
        """The claims now."""
        self._state[].lock.lock()
        var out = self._state[].claims.copy()
        self._state[].lock.unlock()
        return out^

    def set(self, var claims: Claims):
        """Replaces the claims, for every copy of the handle."""
        self._state[].lock.lock()
        self._state[].claims = claims^
        self._state[].lock.unlock()

    def claims(self) raises ClaimsError -> Claims:
        return self.get()


# ---- managed preferences -----------------------------------------------------------------------------------------


struct Managed(Copyable, Movable):
    """What a Mac's managed preferences file is, as a test sets it."""

    comptime MISSING: Int = 0
    """No file."""
    comptime NOT_ROOTS: Int = 1
    """A file owned by another account than the trusted one."""
    comptime WRITABLE: Int = 2
    """A file the group or others can write."""
    comptime BYTES: Int = 3
    """A trusted file with these bytes."""

    var kind: Int
    var bytes: List[UInt8]

    def __init__(out self, kind: Int, var bytes: List[UInt8]):
        self.kind = kind
        self.bytes = bytes^

    @staticmethod
    def missing() -> Self:
        return Self(Self.MISSING, List[UInt8]())

    @staticmethod
    def not_roots() -> Self:
        return Self(Self.NOT_ROOTS, List[UInt8]())

    @staticmethod
    def writable() -> Self:
        return Self(Self.WRITABLE, List[UInt8]())

    @staticmethod
    def with_bytes(var bytes: List[UInt8]) -> Self:
        return Self(Self.BYTES, bytes^)


struct _ManagedCell(Movable):
    var lock: SpinMutex
    var file: Managed
    var reads: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.file = Managed.missing()
        self.reads = 0


struct FakeManaged(Copyable, ManagedPreferences, Movable):
    """The managed preferences an enroller holds: what the test set, and how often the enroller read them."""

    var _state: ArcPointer[_ManagedCell]

    def __init__(out self):
        self._state = ArcPointer[_ManagedCell](_ManagedCell())

    def set(self, var file: Managed):
        """From now on, the managed preferences file is `file`."""
        self._state[].lock.lock()
        self._state[].file = file^
        self._state[].lock.unlock()

    def reads(self) -> Int:
        """How often the enroller read the managed preferences."""
        self._state[].lock.lock()
        var reads = self._state[].reads
        self._state[].lock.unlock()
        return reads

    def read(self) raises TrustError -> List[UInt8]:
        self._state[].lock.lock()
        self._state[].reads += 1
        var kind = self._state[].file.kind
        var bytes = self._state[].file.bytes.copy()
        self._state[].lock.unlock()
        if kind == Managed.MISSING:
            raise TrustError.from_io(IoError.os(2))
        if kind == Managed.NOT_ROOTS:
            raise TrustError.owner(501, 0)
        if kind == Managed.WRITABLE:
            raise TrustError.writable(0o664)
        return bytes^


struct PlistEntry(Copyable, Movable):
    """One entry of the dictionary `managed_plist` writes."""

    comptime STRING: Int = 0
    comptime DATA: Int = 1
    comptime BOOLEAN: Int = 2
    comptime INTEGER: Int = 3

    var key: String
    var kind: Int
    var text: String
    var bytes: List[UInt8]
    var flag: Bool
    var number: Int

    def __init__(out self, key: String, kind: Int, text: String, var bytes: List[UInt8], flag: Bool, number: Int):
        self.key = key.copy()
        self.kind = kind
        self.text = text.copy()
        self.bytes = bytes^
        self.flag = flag
        self.number = number

    @staticmethod
    def string(key: String, text: String) -> Self:
        return Self(key, Self.STRING, text, List[UInt8](), False, 0)

    @staticmethod
    def data(key: String, var bytes: List[UInt8]) -> Self:
        return Self(key, Self.DATA, String(), bytes^, False, 0)

    @staticmethod
    def boolean(key: String, flag: Bool) -> Self:
        return Self(key, Self.BOOLEAN, String(), List[UInt8](), flag, 0)

    @staticmethod
    def integer(key: String, number: Int) -> Self:
        return Self(key, Self.INTEGER, String(), List[UInt8](), False, number)


def _escape(text: String) -> String:
    var out = String()
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if b == UInt8(ord("&")):
            out += "&amp;"
        elif b == UInt8(ord("<")):
            out += "&lt;"
        elif b == UInt8(ord(">")):
            out += "&gt;"
        else:
            out += chr(Int(b))
    return out^


def plist_document(body: String) -> List[UInt8]:
    """The bytes of an XML property list whose one top value is `body` (its XML)."""
    var text = '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">\n' + body + "\n</plist>\n"
    var out = List[UInt8]()
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        out.append(bytes[i])
    return out^


def managed_plist(entries: List[PlistEntry]) -> List[UInt8]:
    """The XML property list, a dictionary, of the managed preferences of `dev.hostkeeper.enrollment` holding `entries`."""
    var body = String("<dict>\n")
    for i in range(len(entries)):
        ref entry = entries[i]
        body += "\t<key>" + _escape(entry.key) + "</key>\n"
        if entry.kind == PlistEntry.STRING:
            body += "\t<string>" + _escape(entry.text) + "</string>\n"
        elif entry.kind == PlistEntry.DATA:
            body += "\t<data>" + base64_encode(Span(entry.bytes)) + "</data>\n"
        elif entry.kind == PlistEntry.BOOLEAN:
            body += "\t<true/>\n" if entry.flag else "\t<false/>\n"
        else:
            body += "\t<integer>" + String(entry.number) + "</integer>\n"
    body += "</dict>"
    return plist_document(body)


def nonce_plist(request_id: String, nonce: List[UInt8]) -> List[UInt8]:
    """The managed preferences the gate makes: `nonce` for the request `request_id`."""
    var entries = List[PlistEntry]()
    entries.append(PlistEntry.data("nonce", nonce.copy()))
    entries.append(PlistEntry.string("request_id", request_id))
    return managed_plist(entries)


# ---- the store ---------------------------------------------------------------------------------------------------


struct KeyWriteFails(Movable, Store):
    """The pki directory, except that writing the pending key fails, as a failed fsync would."""

    var pki: PkiDir

    def __init__(out self, var pki: PkiDir):
        self.pki = pki^

    def open(self) raises StoreError -> StoreLock:
        return self.pki.open()

    def pending_key(self) raises StoreError -> Optional[List[UInt8]]:
        return self.pki.pending_key()

    def write_pending_key(self, pkcs8_der: Span[UInt8, _]) raises StoreError:
        raise StoreError.io(IoError.other("fsync failed"))

    def current(self) raises StoreError -> Optional[Stored]:
        return self.pki.current()

    def write_generation(self, cert_pem: String, ca_pem: String, key: KeyFrom) raises StoreError -> Stored:
        return self.pki.write_generation(cert_pem, ca_pem, key)

    def prune(self, used: UInt64) raises StoreError:
        self.pki.prune(used)

    def renewal_asked(self) raises StoreError -> Bool:
        return self.pki.renewal_asked()

    def clear_renewal(self) raises StoreError:
        self.pki.clear_renewal()


# ---- the world ---------------------------------------------------------------------------------------------------

comptime WorldEnroller = Enroller[FakeCoordinator, PkiDir, SharedClaims, SharedEntropy, FakeWall, FakeClock, FakeManaged]
"""An enroller over the world's pki directory."""

comptime WorldPorts = Ports[FakeCoordinator, PkiDir, SharedClaims, SharedEntropy, FakeWall, FakeClock, FakeManaged]
"""The ports of an enroller over the world's pki directory."""


struct World(Movable):
    """One test's coordinator, clocks, entropy and pki directory. Its handles (`coordinator`, `wall`, `clock`, `claims`,
    `managed`) share their state with the copies the enrollers hold."""

    var dir: String
    """The scratch directory of the test."""
    var coordinator: FakeCoordinator
    var wall: FakeWall
    var clock: FakeClock
    var entropy: SharedEntropy
    var claims: SharedClaims
    var managed: FakeManaged
    var image: String
    """The image the enrollers send; a test changes it between two starts."""
    var pin: Sha256Hex
    """The `ca_sha256` the enrollers are configured with."""

    def __init__(out self, var dir: String, var coordinator: FakeCoordinator, var wall: FakeWall, var pin: Sha256Hex):
        self.dir = dir^
        self.coordinator = coordinator^
        self.wall = wall^
        self.clock = FakeClock()
        self.entropy = SharedEntropy()
        self.claims = SharedClaims()
        self.managed = FakeManaged()
        self.image = String(IMAGE)
        self.pin = pin^

    @staticmethod
    def new(name: String) raises -> World:
        """A coordinator presenting its CA, a daemon config pinning it, the wall clock at `T0`, in a new scratch directory
        called `name` below the test directory."""
        return Self.at(test_tmpdir(), name)

    @staticmethod
    def at(base: String, name: String) raises -> World:
        """`new` below the directory `base`."""
        var dir = join(base, "enroll_" + name)
        remove_tree(dir)
        mkdir_p(dir)
        var ca = TestCa.new(0x70)
        var pin = pin_of(ca.der)
        var wall = FakeWall()
        var coordinator = FakeCoordinator(ca^, wall.copy())
        return World(dir^, coordinator^, wall^, pin^)

    def use_real_ca(mut self) raises:
        """From now on the coordinator issues from a real CA made at the wall clock's time, and the enrollers pin it."""
        var der = self.coordinator.use_real_ca()
        self.pin = pin_of(der)

    def pki(self) -> String:
        """The pki directory."""
        return join(self.dir, "pki")

    def settings(self) -> Settings:
        return Settings(self.pin.copy(), self.image.copy())

    def set_managed(self, var file: Managed):
        """From now on, the managed preferences file is `file`."""
        self.managed.set(file^)

    def managed_reads(self) -> Int:
        """How often the enroller read the managed preferences."""
        return self.managed.reads()

    def set_now(self, now: UInt64):
        self.wall.set(now)

    def sites(self) -> List[String]:
        """The names of the sites that read the wall clock, in order."""
        return self.wall.sites()

    def sleeps(self) -> List[UInt64]:
        """The seconds of every sleep of the monotonic clock, in order."""
        return self.clock.slept()

    def ports(self) -> WorldPorts:
        """The ports of an enroller over the pki directory."""
        return self.ports_with(PkiDir.new(self.pki()))

    def ports_with[S: Store](
        self, var store: S
    ) -> Ports[FakeCoordinator, S, SharedClaims, SharedEntropy, FakeWall, FakeClock, FakeManaged]:
        """The ports of an enroller over `store`, in place of the pki directory."""
        return self.ports_of(store^, self.entropy.copy())

    def ports_of[
        S: Store, E: Entropy
    ](self, var store: S, var entropy: E) -> Ports[
        FakeCoordinator, S, SharedClaims, E, FakeWall, FakeClock, FakeManaged
    ]:
        """The ports of an enroller over `store` and `entropy`, in place of the pki directory and the shared entropy."""
        return Ports[FakeCoordinator, S, SharedClaims, E, FakeWall, FakeClock, FakeManaged](
            self.coordinator.copy(),
            store^,
            self.claims.copy(),
            entropy^,
            self.wall.copy(),
            self.clock.copy(),
            Optional[FakeManaged](self.managed.copy()),
        )

    def open_with_faults(self, var gate: FaultGate) raises -> WorldEnroller:
        """An enroller over the pki directory that fails where `gate` says."""
        return WorldEnroller.open(self.settings(), self.ports_with(PkiDir.new(self.pki()).with_faults(gate^)))

    def try_open(self) raises EnrollError -> WorldEnroller:
        return WorldEnroller.open(self.settings(), self.ports())

    def open(self) raises -> WorldEnroller:
        """An enroller over the pki directory; an error when it cannot be opened."""
        return self.try_open()

    def enrolled(self) raises -> WorldEnroller:
        """An enroller that has its first certificate, issued at the wall clock's time."""
        var enroller = self.open()
        var first = enroller.run_once()
        if first.kind != Outcome.PENDING:
            raise Error("the first step did not post: " + String(first))
        self.coordinator.approve(String(HOST))
        var outcome = enroller.run_once()
        if outcome.kind != Outcome.ENROLLED:
            raise Error("the second step did not enroll: " + String(outcome))
        return enroller^

    def current(self) -> Optional[String]:
        """The target of `current`, `None` when there is no link."""
        try:
            return Optional[String](readlink(join(self.pki(), "current")))
        except:
            return Optional[String]()

    def current_is(self, target: String) -> Bool:
        """Whether `current` is a link to `target`."""
        var now = self.current()
        return Bool(now) and now.value() == target

    def names(self) raises IoError -> List[String]:
        """The names in the pki directory, sorted."""
        return list_names(self.pki())


# ---- files and steps -----------------------------------------------------------------------------------------------


def write_text(path: String, text: String, mode: Int = 0o644) raises IoError:
    """Writes `text` to `path` as it is, with `mode`, whatever was there."""
    var fd = _open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, mode)
    _write_all(fd, text.as_bytes(), path)
    _ = fd^
    chmod(path, mode)


def exists(path: String) -> Bool:
    """Whether anything is at `path`, a link not followed."""
    try:
        return Bool(lstat(path))
    except:
        return False


def is_file(path: String) -> Bool:
    """Whether a regular file is at `path`."""
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.REGULAR
    except:
        return False


def mode_of(path: String) raises IoError -> Int:
    """The permission bits of `path`, a link not followed."""
    var found = lstat(path)
    if not found:
        raise IoError.os(2)
    return found.value().mode & 0o777


def failure(mut enroller: WorldEnroller) raises -> EnrollError:
    """The error of the next step; an error here when the step succeeds."""
    var failed = Optional[EnrollError]()
    var outcome = Outcome.idle()
    try:
        outcome = enroller.run_once()
    except e:
        failed = Optional[EnrollError](e^)
    if not failed:
        raise Error("the step did not fail: " + String(outcome))
    return failed.take()


def identity_of(outcome: Outcome) raises -> Identity:
    """The generation an `ENROLLED` or `RENEWED` outcome stored; an error for any other."""
    if not outcome.identity:
        raise Error("the step stored no generation: " + String(outcome))
    return outcome.identity.value().copy()


struct Action(Copyable, Movable):
    """A change the loop's hooks make to the world before step `at`."""

    comptime APPROVE: Int = 0
    """Approves every pending request as the host id `text`."""
    comptime DENY: Int = 1
    """Denies every pending request with the reason `text`."""
    comptime SET_NOW: Int = 2
    """Sets the wall clock to `number`."""
    comptime DOWN: Int = 3
    """The coordinator is out of reach, with the error `text`."""
    comptime UP: Int = 4
    """The coordinator is back."""
    comptime REFUSE_RENEWAL: Int = 5
    """The coordinator refuses renewals with the reason `text`."""
    comptime ALLOW_RENEWAL: Int = 6
    """The coordinator renews again."""
    comptime CORRUPT_FILE: Int = 7
    """Overwrites the file `text` with the text `not a certificate`."""

    var at: Int
    var kind: Int
    var text: String
    var number: UInt64

    def __init__(out self, at: Int, kind: Int, text: String = String(), number: UInt64 = 0):
        self.at = at
        self.kind = kind
        self.text = text.copy()
        self.number = number


struct ScriptedHooks(Movable, RunHooks):
    """The hooks of `run_loop` for a test: the loop runs `steps` steps, `actions` change the world before the step they
    name, and the lines, the steps and the enrollments the loop reports are kept, with what the renewal state held after
    each step. `keep_going` cannot raise (`RunHooks` does not allow it), so an action that fails is kept in `failure`, and the loop
    ends before that step; `check` raises it."""

    var steps: Int
    var actions: List[Action]
    var coordinator: FakeCoordinator
    var wall: FakeWall
    var renewal: RenewalState
    var lines: List[String]
    var results: List[StepResult]
    var enrollments: List[Enrollment]
    var noted: List[Renewal]
    var step: Int
    var failure: Optional[String]
    """Why an action could not be made, when one could not."""

    def __init__(out self, world: World, steps: Int, var actions: List[Action], renewal: RenewalState):
        self.steps = steps
        self.actions = actions^
        self.coordinator = world.coordinator.copy()
        self.wall = world.wall.copy()
        self.renewal = renewal.copy()
        self.lines = List[String]()
        self.results = List[StepResult]()
        self.enrollments = List[Enrollment]()
        self.noted = List[Renewal]()
        self.step = 0
        self.failure = Optional[String]()

    def log(mut self, line: String):
        self.lines.append(line.copy())

    def seen(mut self, step: StepResult, enrollment: Enrollment):
        self.results.append(step.copy())
        self.enrollments.append(enrollment.copy())
        self.noted.append(self.renewal.get())

    def keep_going(mut self) -> Bool:
        var go = self.step < self.steps and not self.failure
        if go:
            for i in range(len(self.actions)):
                if self.actions[i].at == self.step:
                    try:
                        self._act(self.actions[i])
                    except e:
                        self.failure = Optional[String](String(e))
                        go = False
                        break
        self.step += 1
        return go

    def check(self) raises:
        """Raises why an action could not be made, when one could not: a test's own mistake, such as naming a file that cannot be
        written."""
        if self.failure:
            raise Error(self.failure.value())

    def _act(self, action: Action) raises:
        if action.kind == Action.APPROVE:
            self.coordinator.approve(action.text)
        elif action.kind == Action.DENY:
            self.coordinator.deny(action.text)
        elif action.kind == Action.SET_NOW:
            self.wall.set(action.number)
        elif action.kind == Action.DOWN:
            self.coordinator.set_down(Optional[String](action.text))
        elif action.kind == Action.UP:
            self.coordinator.set_down(Optional[String]())
        elif action.kind == Action.REFUSE_RENEWAL:
            self.coordinator.set_renew_refusal(Reason.new(action.text))
        elif action.kind == Action.ALLOW_RENEWAL:
            self.coordinator.set_renew_refusal(Optional[Reason]())
        else:
            try:
                write_text(action.text, "not a certificate")
            except e:
                raise Error("the action cannot corrupt the file " + action.text + ": " + String(e))


def open_failure(world: World) raises -> EnrollError:
    """Why an enroller cannot be opened over the world's pki directory; an error here when it can."""
    var failed = Optional[EnrollError]()
    try:
        var enroller = world.try_open()
        _ = enroller^
    except e:
        failed = Optional[EnrollError](e^)
    if not failed:
        raise Error("the enroller opened")
    return failed.take()
