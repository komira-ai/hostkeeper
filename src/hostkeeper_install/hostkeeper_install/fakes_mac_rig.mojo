# =============================================================================
# fakes_mac_rig.mojo -- the rig of the `macos-pkg` tests: a host root, a packages directory, a lock file, a fake Mac and a record
# store, with the steps run as the core runs them, and the in-memory record store.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/macos_pkg/support/mod.rs (the record store, `Rig`, `replaces`, `names`).
#
# Deviations from the Rust: `Rig.new(...)` is `Rig(name)`, `Rig.with_ids` takes the offsets of the three accounts from the test
# user's uid and gid; the signers of a rig are a field a test replaces; `snapshot` answers a text (every entry but `/var`, one
# line each, with its kind, mode and content) that two snapshots compare whole.
# =============================================================================

from runtime_paths import test_tmpdir
from std.memory import ArcPointer

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_launchd.label import Label

from hostkeeper_steps._sys import chmod, mkdir_p, rename, unlink
from hostkeeper_steps.fakes import scratch

from hostkeeper_install._sys import join, list_names, lstat, readlink
from hostkeeper_install.fakes_apt_verbs import is_dir, read_text, write_text
from hostkeeper_install.fakes_mac import (
    IDENTIFIER,
    SERVICE,
    FakeMac,
    FakePkg,
    fp,
    leaf,
    put_file,
)
from hostkeeper_install.host import Host, Ids, Kind, remove_tree, walk
from hostkeeper_install.lock import InstallerLock
from hostkeeper_install.macos_activate import Activated, Replaced
from hostkeeper_install.macos_order import Bounds, Order
from hostkeeper_install.macos_pkg import MacosInstaller
from hostkeeper_install.macos_record import PkgRecord, PkgRecordError, PkgRecords
from hostkeeper_install.macos_signers import Fingerprint, Signers
from hostkeeper_install.outcome import Failure


struct _Saved(Movable):
    var services: List[String]
    var records: List[PkgRecord]
    var saves: List[PkgRecord]
    var fail_load: Bool
    var fail_holder: Bool
    var fail_save_at: Int
    """The index of the save that fails, counting every attempt from 0; -1 for none."""
    var attempts: Int

    def __init__(out self):
        self.services = List[String]()
        self.records = List[PkgRecord]()
        self.saves = List[PkgRecord]()
        self.fail_load = False
        self.fail_holder = False
        self.fail_save_at = -1
        self.attempts = 0

    def at(self, service: String) -> Int:
        for i in range(len(self.services)):
            if self.services[i] == service:
                return i
        return -1


struct MemPkgRecords(Copyable, Movable, PkgRecords):
    """The records in memory, with the saves in order and failures to ask for. A handle: its copies share one memory."""

    var _s: ArcPointer[_Saved]

    def __init__(out self):
        self._s = ArcPointer[_Saved](_Saved())

    def get(self, service: String) -> Optional[PkgRecord]:
        var at = self._s[].at(service)
        if at < 0:
            return None
        return Optional[PkgRecord](self._s[].records[at].copy())

    def set(self, service: String, record: PkgRecord):
        var at = self._s[].at(service)
        if at < 0:
            self._s[].services.append(service.copy())
            self._s[].records.append(record.copy())
        else:
            self._s[].records[at] = record.copy()

    def count(self) -> Int:
        """How many services have a record."""
        return len(self._s[].services)

    def saves(self) -> List[PkgRecord]:
        """Every record saved since the start, oldest first."""
        return self._s[].saves.copy()

    def fail_load(self, on: Bool):
        self._s[].fail_load = on

    def fail_holder(self, on: Bool):
        self._s[].fail_holder = on

    def fail_save_nth(self, n: Int):
        """Fails the `n`th save from now on (0 is the next)."""
        self._s[].fail_save_at = self._s[].attempts + n

    def load(self, service: ServiceName) raises PkgRecordError -> Optional[PkgRecord]:
        if self._s[].fail_load:
            raise PkgRecordError("cannot read placed.json")
        return self.get(service.as_str())

    def save(self, service: ServiceName, record: PkgRecord) raises PkgRecordError:
        var attempt = self._s[].attempts
        self._s[].attempts += 1
        if self._s[].fail_save_at == attempt:
            raise PkgRecordError("cannot write placed.json")
        self._s[].saves.append(record.copy())
        self.set(service.as_str(), record)

    def holder(self, identifier: String, service: ServiceName) raises PkgRecordError -> Optional[ServiceName]:
        if self._s[].fail_holder:
            raise PkgRecordError("cannot read placed.json")
        for i in range(len(self._s[].services)):
            if self._s[].records[i].identifier == identifier and self._s[].services[i] != service.as_str():
                try:
                    return Optional[ServiceName](ServiceName.parse(self._s[].services[i]))
                except e:
                    raise PkgRecordError(String(e))
        return None


struct StageTry(Movable):
    """What `try_stage` found: the failure, when `stage` refused, and the staging directory."""

    var failure: Optional[Failure]
    var staging: String

    def __init__(out self, var failure: Optional[Failure], staging: String):
        self.failure = failure^
        self.staging = staging.copy()


struct Rig(Movable):
    """A host root, a packages directory, a lock file, a fake Mac and a record store."""

    var base: String
    var root: String
    var packages: String
    var downloads: String
    var lock_path: String
    var euid: UInt32
    var egid: UInt32
    var ids: Ids
    var mac: FakeMac
    var records: MemPkgRecords
    var signers: Signers
    var _staged: ArcPointer[Int]

    def __init__(out self, name: String, wheel: Int = 0, admin: Int = 1, root: Int = 0) raises:
        """A rig whose accounts are the test user's by default: root, `wheel` and a group `admin` it is not in."""
        self.base = scratch(test_tmpdir(), name)
        var stat = lstat(self.base).value()
        self.euid = stat.uid
        self.egid = stat.gid
        self.ids = Ids(
            UInt32(Int(self.euid) + root),
            UInt32(Int(self.egid) + wheel),
            UInt32(Int(self.egid) + admin),
        )
        self.root = join(self.base, "host")
        self.packages = join(self.base, "packages")
        self.downloads = join(self.base, "downloads")
        mkdir_p(self.root)
        mkdir_p(self.packages)
        mkdir_p(self.downloads)
        self.lock_path = join(self.base, "installer.lock")
        var signer = Fingerprint.parse(leaf())
        var list = List[Fingerprint]()
        list.append(signer.take())
        self.signers = Signers.new(list^)
        self.mac = FakeMac(self.root, self.lock_path, self.ids, self.euid, self.egid)
        self.records = MemPkgRecords()
        self._staged = ArcPointer[Int](0)

    def host(self) -> Host:
        return Host(self.root, self.ids)

    def host_with(self, ids: Ids) -> Host:
        """A host over this rig's root whose accounts are `ids`."""
        return Host(self.root, ids)

    def lock(self) -> InstallerLock:
        return InstallerLock(self.lock_path)

    def pkg(self) -> MacosInstaller[FakeMac, MemPkgRecords]:
        """The installer over this rig's host."""
        return self.pkg_on(self.host())

    def pkg_on(self, var host: Host) -> MacosInstaller[FakeMac, MemPkgRecords]:
        """The installer over `host`, another view of the same root."""
        return MacosInstaller[FakeMac, MemPkgRecords](
            self.mac.copy(), host^, self.records.copy(), self.lock(), self.signers.copy()
        )

    def order(self, version: String) raises -> Order:
        """The order for version `version` running the job named `svc`."""
        return self.order_run(version, [SERVICE])

    def order_run(self, version: String, labels: List[String]) raises -> Order:
        var run = List[Label]()
        for label in labels:
            run.append(Label.parse(label))
        return Order(
            ServiceName.parse(SERVICE),
            Version.parse(version),
            IDENTIFIER,
            run^,
            Bounds(UInt64(60), UInt64(60), UInt64(60)),
            Optional[String](),
        )

    def artifact(self, name: String) raises -> String:
        """Writes the verified file of package `name` as the core's fetch leaves it."""
        var path = join(self.downloads, name + ".pkg")
        write_text(path, "fake-pkg:" + name)
        return path^

    def try_stage(self, order: Order, name: String) raises -> StageTry:
        """`stage` of package `name` into a fresh staging directory: its failure, if it refused, and the directory."""
        var n = self._staged[]
        self._staged[] += 1
        var staging = join(join(self.packages, SERVICE), ".stage-" + String(n))
        mkdir_p(staging)
        var failure = Optional[Failure]()
        var artifact = self.artifact(name)
        try:
            self.pkg().stage(order, artifact, staging)
        except e:
            failure = Optional[Failure](e^)
        return StageTry(failure^, staging)

    def stage(self, order: Order, name: String) raises -> String:
        """Stages package `name` as the core does: `stage`, then the staging directory renamed to
        `<packages>/<service>/<version>`. The version directory."""
        var tried = self.try_stage(order, name)
        if tried.failure:
            raise Error("stage refused: " + String(tried.failure.value()))
        var dir = join(join(self.packages, SERVICE), order.version.as_str())
        remove_tree(dir)
        rename(tried.staging, dir)
        return dir^

    def manual_dir(self, version: String, name: String) raises -> String:
        """A version directory made from package `name` without `stage`: the artifact and the payload as the fake expands it
        (for contents `stage` refuses on this platform)."""
        var dir = join(join(self.packages, SERVICE), version)
        mkdir_p(dir)
        write_text(join(dir, "artifact"), "fake-pkg:" + name)
        mkdir_p(join(dir, "macos-pkg"))
        write_text(join(join(dir, "macos-pkg"), "artifact.pkg"), "fake-pkg:" + name)
        var pkg = self.mac.pkg_named(name)
        var work = join(self.packages, ".expand-" + name)
        self.mac.materialize(pkg, work)
        rename(join(work, "Payload"), join(dir, "tree"))
        remove_tree(work)
        return dir^

    def activate(self, order: Order, dir: String, from_: Optional[Replaced]) raises Failure -> Activated:
        return self.pkg().activate(order, dir, from_)

    # --- the host ---

    def real(self, logical: String) -> String:
        return self.host().real(logical)

    def mkdir(self, logical: String, mode: Int) raises:
        """A directory at `logical` with exactly `mode`, the ones above it made 0755."""
        mkdir_p(self.real(logical))
        chmod(self.real(logical), mode)

    def write(self, logical: String, text: String, mode: Int) raises:
        """A file at `logical` with exactly `mode`, one there replaced."""
        put_file(self.real(logical), text, mode)

    def read_at(self, logical: String) raises -> String:
        return read_text(self.real(logical))

    def exists(self, logical: String) raises -> Bool:
        """Whether anything, a link included, is at `logical`."""
        return Bool(lstat(self.real(logical)))

    def remove_file(self, logical: String) raises:
        unlink(self.real(logical))

    def snapshot(self) raises -> String:
        """Every entry under the host root but the receipts' area (`/var`), one line each: its path, kind, mode and content."""
        var out = String()
        for entry in walk(self.root, self.ids):
            if entry.path == "/var" or entry.path.startswith("/var/"):
                continue
            var real = self.real(entry.path)
            var line = entry.path + " " + String(entry.meta.mode)
            if entry.meta.kind == Kind.DIR:
                line += " dir"
            elif entry.meta.kind == Kind.LINK:
                line += " link " + readlink(real)
            elif entry.meta.kind == Kind.FILE:
                line += " file " + read_text(real)
            else:
                line += " other"
            out += line + "\n"
        return out^

    def paths(self) raises -> List[String]:
        """The paths of `snapshot`."""
        var out = List[String]()
        for entry in walk(self.root, self.ids):
            if entry.path == "/var" or entry.path.startswith("/var/"):
                continue
            out.append(entry.path.copy())
        return out^

    def is_dir_at(self, logical: String) -> Bool:
        return is_dir(self.real(logical))


def replaces(dir: String, order: Order) -> Optional[Replaced]:
    """The version an `activate` replaces: the version directory `dir`, activated for `order`, whose `run` is what the version
    ran."""
    var run = List[Label]()
    for label in order.run:
        run.append(label.copy())
    return Optional[Replaced](Replaced(dir, run^))


def names(dir: String) raises -> List[String]:
    """The entries of `dir` by name."""
    return list_names(dir)


comptime HOME = "/Library/Application Support/svc"


def BOTH() -> List[String]:
    """The two jobs version 1.0 runs."""
    return [SERVICE, "svc.worker"]


def home(rel: String) -> String:
    return String(HOME) + "/" + rel


def v1() -> FakePkg:
    """Version 1.0: runs two jobs, and lists a directory and a file version 2.0 drops."""
    return FakePkg.standard(SERVICE, IDENTIFIER, "1.0").label("svc.worker").file("old/legacy", "legacy", 0o644)


def v2() -> FakePkg:
    """Version 2.0: runs one job, and lists a directory version 1.0 lacks."""
    return FakePkg.standard(SERVICE, IDENTIFIER, "2.0").file("lib/x", "lib v2", 0o644)


struct Installed(Movable):
    """A rig with 1.0 staged and activated as a first install."""

    var rig: Rig
    var dir1: String
    var order1: Order

    def __init__(out self, var rig: Rig, dir1: String, var order1: Order):
        self.rig = rig^
        self.dir1 = dir1.copy()
        self.order1 = order1^

    def stage_v2(self) raises -> Staged2:
        """Stages 2.0 beside 1.0."""
        self.rig.mac.add(v2())
        var order = self.rig.order("2.0")
        var dir = self.rig.stage(order, "svc-2.0")
        return Staged2(dir, order^)


struct Staged2(Movable):
    var dir: String
    var order: Order

    def __init__(out self, dir: String, var order: Order):
        self.dir = dir.copy()
        self.order = order^


def installed(name: String) raises -> Installed:
    var rig = Rig(name)
    rig.mac.add(v1())
    var order1 = rig.order_run("1.0", BOTH())
    var dir1 = rig.stage(order1, "svc-1.0")
    _ = rig.activate(order1, dir1, None)
    return Installed(rig^, dir1, order1^)
