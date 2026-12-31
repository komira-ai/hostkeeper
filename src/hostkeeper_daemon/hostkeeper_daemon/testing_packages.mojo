# =============================================================================
# testing_packages.mojo -- the package source and the readiness notifier of the daemon's tests.
# =============================================================================
#
# The port of `FakePackages` and `FakeNotifier` of crates/hostkeeper-daemon/src/testing.rs.
#
# `FakePackages` serves the artifacts a test gave it by their pin (`Packages.pinned`): the `.pkg` of a `macos-pkg` entry. It
# compares no digest beyond the one the artifact was added under; a test makes a fetch fail with `fail`. An entry whose artifact
# was not added is `package_digest_mismatch` (`PackageError.digest_mismatch`), as in the Rust. The bytes are written to a file
# under the service's directory of the packages directory, which is removed when the last copy of the answer is dropped.
#
# `FakeNotifier` counts its notices, writes `ready` to its `Notes`, and fails when told, with `the service manager is gone`.
#
# Deviations from the Rust: both are handles (their copies share one state: `ArcPointer` over a `SpinMutex`); the entries
# asked for are `Target` values and `asked` gives each as `<service>:<digest>`; `fetched` is `asked` under its API name;
# `FakePackages()` with no directory serves nothing (a fetch with an artifact is `PackageError.other` on its write) and
# `FakePackages.new(dir)` is Rust's `FakePackages::new(packages_dir)`; `serves` is `add_pinned` with the version the API names
# (it is not looked at: the pin is the digest).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_config.names import ServiceName
from hostkeeper_package.stage import TempFile
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import IoError, chmod, join, mkdir_p
from hostkeeper_steps.fakes import Notes
from sync import SpinMutex

from hostkeeper_daemon._sys import write_plain
from hostkeeper_daemon.notify import ReadyNotifier
from hostkeeper_daemon.packages import PackageError, Packages, Pinned


struct _Failure(Copyable, Movable):
    var service: String
    var digest: String
    var error: PackageError

    def __init__(out self, service: String, digest: String, error: PackageError):
        self.service = service.copy()
        self.digest = digest.copy()
        self.error = error.copy()


struct _Artifact(Copyable, Movable):
    var service: String
    var digest: String
    var bytes: List[UInt8]

    def __init__(out self, service: String, digest: String, bytes: List[UInt8]):
        self.service = service.copy()
        self.digest = digest.copy()
        self.bytes = bytes.copy()


struct _PackagesState(Movable):
    var lock: SpinMutex
    var root: String
    var failures: List[_Failure]
    var asked: List[String]
    var entries: List[Target]
    var pinned: List[_Artifact]

    def __init__(out self, root: String):
        self.lock = SpinMutex()
        self.root = root.copy()
        self.failures = List[_Failure]()
        self.asked = List[String]()
        self.entries = List[Target]()
        self.pinned = List[_Artifact]()


struct FakePackages(Packages, Copyable, Movable):
    """A package source that serves the artifacts a test gave it by their pin. A handle: its copies share what it serves and
    what it was asked."""

    var _state: ArcPointer[_PackagesState]

    def __init__(out self):
        """A source with no packages directory: it stages nothing."""
        self._state = ArcPointer[_PackagesState](_PackagesState(String()))

    @staticmethod
    def new(packages_dir: String) -> Self:
        """A source that stages the artifacts it serves under `packages_dir`."""
        var out = Self()
        out._state[].root = packages_dir.copy()
        return out^

    def fail(self, service: String, digest: String, error: PackageError):
        """Makes the fetch of the artifact of `service` whose digest is `digest` fail with `error`."""
        self._state[].lock.lock()
        self._state[].failures.append(_Failure(service, digest, error))
        self._state[].lock.unlock()

    def add_pinned(self, service: String, digest: String, bytes: List[UInt8]):
        """Serves `bytes` as the artifact of `service` whose entry's digest is `digest`."""
        self._state[].lock.lock()
        self._state[].pinned.append(_Artifact(service, digest, bytes))
        self._state[].lock.unlock()

    def serves(self, service: String, version: String, digest: String, bytes: List[UInt8]):
        """`add_pinned`, naming the version too."""
        self.add_pinned(service, digest, bytes)

    def asked(self) -> List[String]:
        """Every artifact asked for, as `<service>:<digest>`, in order."""
        self._state[].lock.lock()
        var out = self._state[].asked.copy()
        self._state[].lock.unlock()
        return out^

    def fetched(self) -> List[String]:
        """As `asked`."""
        return self.asked()

    def entries(self) -> List[Target]:
        """The entry of every artifact asked for, in the order of `asked`."""
        self._state[].lock.lock()
        var out = self._state[].entries.copy()
        self._state[].lock.unlock()
        return out^

    def pinned(self, service: ServiceName, entry: Target) raises PackageError -> Pinned:
        """The bytes `add_pinned` gave for the entry's digest, written to a file under the service's package directory that is
        removed when the answer is dropped; the failure `fail` set for the service at the entry's digest wins. Each ask is one
        of `asked`, and its entry one of `entries`."""
        var name = service.as_str()
        var digest = entry.digest.copy()
        self._state[].lock.lock()
        self._state[].entries.append(entry.copy())
        self._state[].asked.append(name + ":" + digest)
        var failure = Optional[PackageError]()
        for i in range(len(self._state[].failures)):
            if self._state[].failures[i].service == name and self._state[].failures[i].digest == digest:
                failure = Optional[PackageError](self._state[].failures[i].error.copy())
        var bytes = Optional[List[UInt8]]()
        for i in range(len(self._state[].pinned)):
            if self._state[].pinned[i].service == name and self._state[].pinned[i].digest == digest:
                bytes = Optional[List[UInt8]](self._state[].pinned[i].bytes.copy())
        var root = self._state[].root.copy()
        self._state[].lock.unlock()
        if failure:
            raise failure.take()
        if not bytes:
            raise PackageError.digest_mismatch("no artifact of " + digest)
        var dir = join(root, name)
        try:
            mkdir_p(dir)
            chmod(dir, 0o755)
        except:
            pass
        var path = join(dir, ".fetch-pinned-" + digest)
        try:
            write_plain(path, Span(bytes.value()))
        except e:
            raise PackageError.other(String(e))
        return Pinned(path, TempFile(path))


struct _NotifierState(Movable):
    var lock: SpinMutex
    var sent: Int
    var failing: Bool
    var log: Optional[Notes]

    def __init__(out self, failing: Bool, var log: Optional[Notes]):
        self.lock = SpinMutex()
        self.sent = 0
        self.failing = failing
        self.log = log^


struct FakeNotifier(ReadyNotifier, Copyable, Movable):
    """A readiness notifier that counts its notices, writes `ready` to its log, and fails when told. A handle: its copies are
    one notifier."""

    var _state: ArcPointer[_NotifierState]

    def __init__(out self, failing: Bool, var log: Optional[Notes]):
        self._state = ArcPointer[_NotifierState](_NotifierState(failing, log^))

    @staticmethod
    def new(log: Notes) -> Self:
        """A notifier whose notices go through, writing `ready` to `log`."""
        return Self(False, Optional[Notes](log.copy()))

    @staticmethod
    def failing() -> Self:
        """A notifier whose every notice fails, counted all the same."""
        return Self(True, Optional[Notes]())

    def sent(self) -> Int:
        """How many notices were asked for."""
        self._state[].lock.lock()
        var n = self._state[].sent
        self._state[].lock.unlock()
        return n

    def notices(self) -> List[String]:
        """The notices asked for, each as the line it writes (`ready`), in order."""
        var out = List[String]()
        for _ in range(self.sent()):
            out.append("ready")
        return out^

    def ready(self) raises IoError:
        self._state[].lock.lock()
        self._state[].sent += 1
        var log = self._state[].log.copy()
        var failing = self._state[].failing
        self._state[].lock.unlock()
        if log:
            log.value().add("ready")
        if failing:
            raise IoError.other("the service manager is gone")
