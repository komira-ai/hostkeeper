# =============================================================================
# fakes_env.mojo -- for tests: what the apt suite shares: the host of a test (scratch directory, the scripted package manager,
# the records port, the lock, a recording pause), the order of the service `mdm`, the package models it installs and the
# assertions on a failure.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/harness.rs, with the file helpers the Rust modules of the suite keep to
# themselves (`listing`, `files_in`, `mode_of`, `exists`, `is_link`, ...).
#
# Deviations from the Rust: `MemRecords` and `RecPause` are handles (their copies share what they record); a `Mutex` is not
# needed and not ported; `Env.stage_using` is the stage with a mirror port given, where the Rust sets the field `mirror`; the
# helpers `stage_into_refusal`, `activate_refusal`, `remove_refusal`, `retire_refusal`, `pin_of_refusal` and `drift_refusal`
# run a step the test expects to refuse and answer its failure; `exists` is `symlink_metadata().is_ok()`.
# =============================================================================

from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from libc.path_calls import FileKind

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.fakes import Notes, scratch

from hostkeeper_install._path import insert_sorted
from hostkeeper_install._sys import join, list_names, lstat, mkdir_mode, mkdir_p, readlink
from hostkeeper_install._sys import is_file as _is_file
from hostkeeper_install.fakes_apt import Deb, FakeHost, Inst
from hostkeeper_install.fakes_apt_verbs import is_dir as _is_dir
from hostkeeper_install.fakes_apt_verbs import read_text, write_text
from hostkeeper_install.repository import Bounds, HostDirs, Order, Staged
from hostkeeper_install.repository_config import Repositories, Repository, parse
from hostkeeper_install.repository_installer import NoMirror, RepositoryInstaller
from hostkeeper_install.repository_lock import InstallerLock
from hostkeeper_install.repository_mirror import Mirror
from hostkeeper_install.repository_outcome import Class, Failure, Outcome, Reason
from hostkeeper_install.repository_record import PackageRecord, RecordError, Records
from hostkeeper_install.repository_tools import LockWait, Pause

comptime SERVICE = "mdm"
comptime PACKAGE = "mdm"
comptime REPO = "main"
comptime URI = "https://repo.example.test/debian"
comptime MAX: UInt64 = 1048576
comptime STAGE_SECS: UInt64 = 60
comptime ACTIVATE_SECS: UInt64 = 120
comptime REMOVE_SECS: UInt64 = 10
comptime LOCK_WAIT_SECS: UInt64 = 10
"""The seconds a step of the tests' installer waits for the package manager's lock: five tries of two seconds and a sixth that
gives up."""
comptime V1 = "1.4.0-1"
comptime V2 = "1.5.0-1"
comptime V3 = "1.6.0-1"
comptime UNIT_DIR = "usr/lib/systemd/system"


def service(name: String) -> ServiceName:
    """The service `name`."""
    return ServiceName(_checked=name)


def RUN1() -> List[String]:
    """The run units of `deb`: `mdm.service`."""
    var out: List[String] = ["mdm.service"]
    return out^


def RUN3() -> List[String]:
    """The run units of `mdm_deb`; three of them are run units."""
    var out: List[String] = ["mdm.service", "mdm-worker.service", "mdm.timer"]
    return out^


def run3_links() -> List[String]:
    """The enablement links of `RUN3()`, as the record names them, sorted."""
    var links: List[String] = [
        "multi-user.target.wants/mdm.service",
        "multi-user.target.wants/mdm-worker.service",
        "timers.target.wants/mdm.timer",
    ]
    var out = List[String]()
    for link in links:
        insert_sorted(out, "/etc/systemd/system/" + link)
    return out^


# ---- files -----------------------------------------------------------------------------------------------------------------


def write(path: String, text: String) raises:
    """Writes `text` to the file `path`."""
    write_text(path, text)


def read(path: String) raises -> String:
    """The text of the file `path`."""
    return read_text(path)


def exists(path: String) -> Bool:
    """Whether anything is at `path`, a link not followed."""
    try:
        return Bool(lstat(path))
    except:
        return False


def is_file(path: String) -> Bool:
    """Whether `path`, a link followed, is a regular file."""
    return _is_file(path)


def is_dir(path: String) -> Bool:
    """Whether `path`, a link followed, is a directory."""
    return _is_dir(path)


def is_link(path: String) -> Bool:
    """Whether `path` is a link."""
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.SYMLINK
    except:
        return False


def link_target(path: String) -> Optional[String]:
    """Where the link `path` leads, as written; `None` when it is no link."""
    try:
        return Optional[String](readlink(path))
    except:
        return None


def mode_of(path: String) raises -> Int:
    """The permission bits of `path`, not followed."""
    var found = lstat(path)
    if not found:
        raise Error(path + ": No such file or directory (os error 2)")
    return found.value().mode & 0o7777


def files_in(dir: String) raises -> List[String]:
    """The regular files directly in `dir`, by path."""
    var out = List[String]()
    for name in list_names(dir):
        var found = lstat(join(dir, name))
        if found and found.value().kind == FileKind.REGULAR:
            out.append(join(dir, name))
    return out^


def _walk(base: String, rel: String, mut out: List[String]):
    var names = List[String]()
    try:
        names = list_names(join(base, rel) if rel.byte_length() > 0 else base)
    except:
        return
    for name in names:
        var path = name.copy()
        if rel.byte_length() > 0:
            path = join(rel, name)
        var is_directory = False
        try:
            var found = lstat(join(base, path))
            is_directory = Bool(found) and found.value().kind == FileKind.DIRECTORY
        except:
            pass
        if is_directory:
            insert_sorted(out, path + "/")
            _walk(base, path, out)
        else:
            insert_sorted(out, path)


def listing(dir: String) -> List[String]:
    """Every path below `dir`, relative, with a `/` after a directory; links are not followed."""
    var out = List[String]()
    _walk(dir, String(), out)
    return out^


def index_of(log: List[String], text: String) raises -> Int:
    """The place of the first line `text` in `log`."""
    for i in range(len(log)):
        if log[i] == text:
            return i
    raise Error("not in the log: " + text)


# ---- the models ------------------------------------------------------------------------------------------------------------


def unit(wanted_by: Optional[String]) -> String:
    """A unit file, with an `[Install]` section when `wanted_by` names a target."""
    var text = String("[Unit]\nDescription=mdm\n[Service]\nExecStart=/usr/bin/mdm\n")
    if wanted_by:
        text += "[Install]\nWantedBy=" + wanted_by.value() + "\n"
    return text^


def deb(version: String) -> Deb:
    """The package `mdm` at `version`: its program, the unit `mdm.service` and a checksum list."""
    return (
        Deb.new(PACKAGE, version, "amd64")
        .file("usr/bin/mdm", 0o755, "#!/bin/sh\n")
        .file(String(UNIT_DIR) + "/mdm.service", 0o644, unit(Optional[String]("multi-user.target")))
        .member("md5sums")
    )


def mdm_deb(version: String) -> Deb:
    """The same package with the eight units of the package `mdm`; three of them are run units."""
    var names: List[String] = [
        "mdm.socket",
        "mdm.timer",
        "mdm-worker.service",
        "mdm-worker.timer",
        "mdm@.service",
        "mdm-cleanup.service",
        "mdm-reload.timer",
    ]
    var targets: List[String] = [
        "sockets.target",
        "timers.target",
        "multi-user.target",
        "timers.target",
        "",
        "",
        "",
    ]
    var out = deb(version)
    for i in range(len(names)):
        var wanted = Optional[String]()
        if targets[i].byte_length() > 0:
            wanted = Optional[String](targets[i].copy())
        out = out.file(String(UNIT_DIR) + "/" + names[i], 0o644, unit(wanted))
    return out^


def order_of(name: String, package: Deb, run: List[String]) -> Order:
    """The order of the service `name` for `package`, with `run` as its run units."""
    return Order(
        service(name),
        Version(_checked="1.4.0"),
        package.package,
        package.version,
        String(REPO),
        package.pin(),
        run.copy(),
        None,
        Bounds(STAGE_SECS, ACTIVATE_SECS, REMOVE_SECS),
        MAX,
    )


def order(package: Deb, run: List[String]) -> Order:
    """The order of the service `mdm` for `package`, with `run` as its run units."""
    return order_of(SERVICE, package, run)


def assert_failure(failure: Failure, reason: Reason, class_: Class, outcome: Outcome) raises:
    """Asserts a failure's reason, class and outcome (packages-repositories.md section 4.5)."""
    assert_true(failure.reason() == reason, String(failure))
    assert_true(failure.reason().class_of() == class_, String(failure))
    assert_true(failure.reason().outcome() == outcome, String(failure))


# ---- the ports -------------------------------------------------------------------------------------------------------------


struct _Saved(Movable):
    var names: List[String]
    var records: List[PackageRecord]
    """The records by service, sorted by service."""
    var saves: List[PackageRecord]
    var attempts: Int
    var fail_load: Bool
    var fail_holder: Bool
    var fail_clear: Bool
    var fail_save: Bool
    var save_nth: Int
    """The save with this index (counting every attempt from 0) fails; -1 for none."""

    def __init__(out self):
        self.names = List[String]()
        self.records = List[PackageRecord]()
        self.saves = List[PackageRecord]()
        self.attempts = 0
        self.fail_load = False
        self.fail_holder = False
        self.fail_clear = False
        self.fail_save = False
        self.save_nth = -1

    def at(self, name: String) -> Int:
        for i in range(len(self.names)):
            if self.names[i] == name:
                return i
        return -1

    def put(mut self, name: String, record: PackageRecord):
        var found = self.at(name)
        if found >= 0:
            self.records[found] = record.copy()
            return
        var place = 0
        while place < len(self.names) and self.names[place] < name:
            place += 1
        self.names.insert(place, name)
        self.records.insert(place, record.copy())


def _broken(what: String) -> RecordError:
    return RecordError(what + " failed")


struct MemRecords(Copyable, Movable, Records):
    """The records port in memory, with the failures a test asks for. A handle: its copies share one memory."""

    var _s: ArcPointer[_Saved]
    var _events: Notes

    def __init__(out self, events: Notes):
        self._s = ArcPointer[_Saved](_Saved())
        self._events = events.copy()

    def get(self, service: String) -> Optional[PackageRecord]:
        """The record of `service`."""
        var at = self._s[].at(service)
        if at < 0:
            return None
        return Optional[PackageRecord](self._s[].records[at].copy())

    def put(self, service: String, record: PackageRecord):
        """Gives `service` the record."""
        self._s[].put(service, record)

    def saved(self) -> List[PackageRecord]:
        """Every record saved, in order."""
        return self._s[].saves.copy()

    def fail_load(self, on: Bool):
        self._s[].fail_load = on

    def fail_holder(self, on: Bool):
        self._s[].fail_holder = on

    def fail_clear(self, on: Bool):
        self._s[].fail_clear = on

    def fail_save(self, on: Bool):
        """Every save fails."""
        self._s[].fail_save = on

    def fail_save_nth(self, nth: Int):
        """The save with the index `nth` (counting every attempt from 0) fails."""
        self._s[].save_nth = nth

    def load(self, service: ServiceName) raises RecordError -> Optional[PackageRecord]:
        if self._s[].fail_load:
            raise _broken("load")
        return self.get(service.as_str())

    def save(self, service: ServiceName, record: PackageRecord) raises RecordError:
        var nth = self._s[].attempts
        self._s[].attempts += 1
        if self._s[].fail_save or self._s[].save_nth == nth:
            raise _broken("save")
        var state = String("done")
        if record.pending:
            state = "pending"
        self._events.add("save " + state + " " + record.version)
        self._s[].saves.append(record.copy())
        self._s[].put(service.as_str(), record)

    def clear(self, service: ServiceName) raises RecordError:
        if self._s[].fail_clear:
            raise _broken("clear")
        self._events.add("clear")
        var at = self._s[].at(service.as_str())
        if at >= 0:
            _ = self._s[].names.pop(at)
            _ = self._s[].records.pop(at)

    def holder(self, package: String, service: ServiceName) raises RecordError -> Optional[ServiceName]:
        if self._s[].fail_holder:
            raise _broken("holder")
        for i in range(len(self._s[].names)):
            if self._s[].records[i].package == package and self._s[].names[i] != service.as_str():
                return Optional[ServiceName](ServiceName(_checked=self._s[].names[i]))
        return None


struct _Paused(Movable):
    var paused: List[UInt64]
    var waits: List[LockWait]

    def __init__(out self):
        self.paused = List[UInt64]()
        self.waits = List[LockWait]()


struct RecPause(Copyable, Movable, Pause):
    """A pause that records the seconds it was asked to wait, and the waits for the lock it was told of, and waits for none:
    the tests' clock. A handle: its copies share one record."""

    var _s: ArcPointer[_Paused]

    def __init__(out self):
        self._s = ArcPointer[_Paused](_Paused())

    def pause(self, secs: UInt64):
        self._s[].paused.append(secs)

    def lock_wait(self, wait: LockWait):
        self._s[].waits.append(wait.copy())

    def calls(self) -> List[UInt64]:
        """The seconds paused, in order."""
        return self._s[].paused.copy()

    def waits(self) -> List[LockWait]:
        """The waits for the lock reported, in order."""
        return self._s[].waits.copy()


# ---- the host --------------------------------------------------------------------------------------------------------------


struct RecordedEntry(Copyable, Movable):
    """A service's record."""

    var service: String
    var record: PackageRecord

    def __init__(out self, service: String, var record: PackageRecord):
        self.service = service.copy()
        self.record = record^


struct Snapshot(Copyable, Equatable, Movable):
    """What a test's host holds, to compare before and after a step."""

    var installed: List[Inst]
    var records: List[RecordedEntry]
    var root: List[String]

    def __init__(out self, var installed: List[Inst], var records: List[RecordedEntry], var root: List[String]):
        self.installed = installed^
        self.records = records^
        self.root = root^

    def record_of(self, service: String) -> Optional[PackageRecord]:
        """The record of `service` at the time of the snapshot."""
        for entry in self.records:
            if entry.service == service:
                return Optional[PackageRecord](entry.record.copy())
        return None

    def __eq__(self, other: Self) -> Bool:
        if self.installed != other.installed or self.root != other.root:
            return False
        if len(self.records) != len(other.records):
            return False
        for i in range(len(self.records)):
            if self.records[i].service != other.records[i].service:
                return False
            if self.records[i].record != other.records[i].record:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct StageResult(Movable):
    """The end of a `stage` into a new staging directory."""

    var dir: String
    """The staging directory."""
    var staged: Optional[Staged]
    var failure: Optional[Failure]

    def __init__(out self, dir: String, var staged: Optional[Staged], var failure: Optional[Failure]):
        self.dir = dir.copy()
        self.staged = staged^
        self.failure = failure^

    def ok(self) raises -> Staged:
        """The staged version; raises when the stage was refused."""
        if self.staged:
            return self.staged.value().copy()
        raise Error("the version does not stage: " + String(self.failure.value()))

    def refusal(self) raises -> Failure:
        """The failure the stage was refused with; raises when it staged."""
        if self.failure:
            return self.failure.value().copy()
        raise Error("taken: the version staged")


struct Planned(Movable):
    """An order and the staging directory its version was staged in."""

    var order: Order
    var dir: String

    def __init__(out self, var order: Order, dir: String):
        self.order = order^
        self.dir = dir.copy()


struct _Counter(Movable):
    var n: Int

    def __init__(out self):
        self.n = 0


struct Env(Movable):
    """One test's host."""

    var scratch: String
    var host: FakeHost
    var records: MemRecords
    var pause: RecPause
    var lock_wait_secs: UInt64
    """The installer's `lock_wait_secs`: `LOCK_WAIT_SECS` unless a test sets another."""
    var lock: InstallerLock
    var repositories: Repositories
    var dirs: HostDirs
    var events: Notes
    var _staged: ArcPointer[_Counter]

    def __init__(out self, name: String) raises:
        var base = scratch(test_tmpdir(), name)
        var root = join(base, "host")
        var work = join(base, "work")
        var keys = join(base, "keys")
        var mirror = join(base, "mirror")
        mkdir_p(root)
        mkdir_p(work)
        mkdir_p(keys)
        var events = Notes()
        var lock_path = join(base, "installer.lock")
        var text = (
            "Types: deb\nURIs: "
            + String(URI)
            + "\nSuites: stable\nComponents: main\nSigned-By: "
            + join(keys, "main.gpg")
            + "\n"
        )
        var entries = List[Repository]()
        entries.append(parse(REPO, text, keys))
        var host = FakeHost(lock_path, events)
        host.watch_root(root)
        self.scratch = base^
        self.host = host^
        self.records = MemRecords(events)
        self.pause = RecPause()
        self.lock_wait_secs = LOCK_WAIT_SECS
        self.lock = InstallerLock(lock_path)
        self.repositories = Repositories(entries^)
        self.dirs = HostDirs(root, work, mirror)
        self.events = events^
        self._staged = ArcPointer[_Counter](_Counter())

    def installer(self) -> RepositoryInstaller[FakeHost, MemRecords, RecPause, NoMirror]:
        """The installer with this host's ports and no mirror."""
        return RepositoryInstaller[FakeHost, MemRecords, RecPause, NoMirror](
            self.host.copy(),
            self.records.copy(),
            self.lock.copy(),
            self.repositories.copy(),
            self.dirs.copy(),
            self.pause.copy(),
            self.lock_wait_secs,
            Optional[NoMirror](),
        )

    def work(self) -> String:
        """The work directory of the service `mdm`."""
        return join(self.dirs.work, SERVICE)

    def publish(self, package: Deb) -> Order:
        """Publishes `package` in the repository, answers the order for it."""
        _ = self.host.publish(URI, package)
        return order(package, RUN1())

    def staging(self) raises -> String:
        """A new empty staging directory."""
        self._staged[].n += 1
        var dir = join(self.scratch, "staging-" + String(self._staged[].n))
        if not mkdir_mode(dir, 0o777):
            raise Error("the staging directory exists")
        return dir^

    def stage(self, order: Order) raises -> StageResult:
        """Stages `order` in a new staging directory."""
        var dir = self.staging()
        try:
            return StageResult(dir, Optional[Staged](self.installer().stage(order, dir)), None)
        except e:
            return StageResult(dir, None, Optional[Failure](e.copy()))

    def stage_using[M: Mirror](self, mirror: M, order: Order) raises -> StageResult:
        """Stages `order` in a new staging directory, with `mirror` as the host's mirror port."""
        var dir = self.staging()
        var installer = RepositoryInstaller[FakeHost, MemRecords, RecPause, M](
            self.host.copy(),
            self.records.copy(),
            self.lock.copy(),
            self.repositories.copy(),
            self.dirs.copy(),
            self.pause.copy(),
            self.lock_wait_secs,
            Optional[M](mirror.copy()),
        )
        try:
            return StageResult(dir, Optional[Staged](installer.stage(order, dir)), None)
        except e:
            return StageResult(dir, None, Optional[Failure](e.copy()))

    def staged(self, package: Deb, run: List[String]) raises -> Planned:
        """Publishes `package`, stages it and expects it to be staged."""
        var wanted = self.publish(package)
        wanted.run = run.copy()
        var result = self.stage(wanted)
        _ = result.ok()
        return Planned(wanted^, result.dir)

    def installed(self, package: Deb, run: List[String]) raises -> Planned:
        """Publishes, stages and activates `package`."""
        var planned = self.staged(package, run)
        _ = self.installer().activate(planned.order, planned.dir)
        return planned^

    def event_log(self) -> List[String]:
        """The events the fake and the records port both log, in order."""
        return self.events.lines()

    def snapshot(self) -> Snapshot:
        """What the host holds now."""
        var entries = List[RecordedEntry]()
        for i in range(len(self.records._s[].names)):
            entries.append(RecordedEntry(self.records._s[].names[i], self.records._s[].records[i].copy()))
        return Snapshot(self.host.all_installed(), entries^, listing(self.dirs.root))

    def assert_unchanged(self, before: Snapshot) raises:
        """Asserts that `before` is what the host still holds, and that no run changed a package."""
        assert_true(self.snapshot() == before, "the host changed")
        assert_equal(len(self.records.saved()), 0, "a record was saved")
        var changing: List[String] = ["apt-get install", "apt-mark hold", "apt-mark unhold", "dpkg --purge"]
        for label in self.host.labels():
            for change in changing:
                assert_true(label != change, label + " ran")

    def has_run(self, label: String) -> Bool:
        """Whether a run with `label` was made."""
        for seen in self.host.labels():
            if seen == label:
                return True
        return False

    def stage_into_refusal(self, order: Order, staging: String) raises -> Failure:
        """The failure of a stage into `staging`."""
        try:
            _ = self.installer().stage(order, staging)
        except e:
            return e.copy()
        raise Error("taken: the stage succeeded")

    def pin_of_refusal(self, order: Order) raises -> Failure:
        """The failure of `pin_of`."""
        try:
            _ = self.installer().pin_of(order)
        except e:
            return e.copy()
        raise Error("taken: the pin was read")

    def activate_refusal(self, order: Order, dir: String) raises -> Failure:
        """The failure of an activate of `order` staged in `dir`."""
        try:
            _ = self.installer().activate(order, dir)
        except e:
            return e.copy()
        raise Error("taken: the activate succeeded")

    def remove_refusal(self, name: ServiceName, remove_secs: UInt64) raises -> Failure:
        """The failure of a remove of `name`."""
        try:
            _ = self.installer().remove(name, remove_secs)
        except e:
            return e.copy()
        raise Error("taken: the remove succeeded")

    def retire_refusal(self, dir: String) raises -> Failure:
        """The failure of a retire of `dir`."""
        try:
            self.installer().retire(dir)
        except e:
            return e.copy()
        raise Error("taken: the retire succeeded")

    def drift_refusal(self, name: ServiceName, package: String, bound: UInt64) raises -> Failure:
        """The failure of the drift check of `name`."""
        try:
            _ = self.installer().drift(name, package, bound)
        except e:
            return e.copy()
        raise Error("taken: the drift was read")


def at_root(env: Env, link: String) -> String:
    """The path `link` of the host's root."""
    return join(env.dirs.root, String(link.lstrip("/")))
