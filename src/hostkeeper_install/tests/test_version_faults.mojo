# =============================================================================
# test_version_faults.mojo -- a full disk, a crash at every call of the port, and what a crash
# leaves behind; the lock of a service; the modes an earlier release left.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/version/faults.rs (all fourteen tests, under the
# names they have there). `Faulty` is `hostkeeper_install.fakes.Faulty`, the recording port in
# front of the real one: its rules are data (`Matcher`, `fail`, `fail_all`, `fail_after`,
# `crash_at`, `partial`, `mac_rename`) and its hook a `CallHook`. The fill and the check of a
# version already there are the traits `FillTree` and `SameCheck`; `_publish` is the Rust
# `publish` helper and answers its result or the core's error as one value.
#
# The tests that need a directory nobody can write say so and skip the one assertion where they run
# as root. A test that needs the sealed version to pass the layout's tree check stops, with the
# reason, in a place that check refuses by itself (`VersionRig.place_is_open`).
#
# No fixture file is read.
# =============================================================================

from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_steps._sys import chmod, geteuid, join, list_names, lstat, mkdir, mkdir_p, readlink, remove_tree, symlink, write_atomic
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.seal import Seal, read_seal

from hostkeeper_install.fakes import (
    EACCES,
    EIO,
    Call,
    CallHook,
    Matcher,
    SERVICE,
    VERSION,
    VersionRig,
    faulty,
    faulty_hooked,
    me,
    mode_of,
    names_text,
    sha256_hex,
)
from hostkeeper_install.version_error import UnpackError
from hostkeeper_install.version_fill import (
    CallerError,
    FillError,
    FillOrder,
    FillTree,
    Filled,
    SameCheck,
    stage_filled,
)
from hostkeeper_install.version_fs import HostFs, PackageFs
from hostkeeper_install.version_service import remove_orphans

comptime ENOSPC = 28
comptime EDQUOT = 69 if CompilationTarget.is_macos() else 122
"""This platform's EDQUOT: 122 on Linux, 69 on a Mac."""


def _digest(version: String) -> Sha256Hex:
    """The package digest the tests give `version`."""
    return Sha256Hex.parse(sha256_hex("the package of " + version)).value().copy()


struct _NoSame(SameCheck, Copyable, Movable):
    """The check of a version already there: it passes."""

    def __init__(out self):
        pass

    def check(self, dir: String) raises CallerError:
        pass


struct _Fill(FillTree, Copyable, Movable):
    """What an installer writes into a stage: a program, a file of more than two buffers, and a plain file."""

    def __init__(out self):
        pass

    def _write(self, stage: String) raises:
        mkdir(join(stage, "tree"))
        mkdir(join(stage, "tree/usr"))
        mkdir(join(stage, "tree/usr/bin"))
        for name in ["tree", "tree/usr", "tree/usr/bin"]:
            chmod(join(stage, String(name)), 0o755)
        with open(join(stage, "tree/usr/bin/x"), "w") as f:
            f.write("#!x\n")
        chmod(join(stage, "tree/usr/bin/x"), 0o755)
        var big = List[UInt8]()
        for _ in range(200 * 1024):
            big.append(UInt8(9))
        write_atomic(join(stage, "tree/usr/bin"), "big", Span(big))
        chmod(join(stage, "tree/usr/bin/big"), 0o644)
        with open(join(stage, "target.json"), "w") as f:
            f.write("{}\n")
        chmod(join(stage, "target.json"), 0o644)

    def fill(self, stage: String) raises CallerError:
        try:
            self._write(stage)
        except e:
            raise CallerError(String(e))


struct _Published(Movable):
    """The result of a publish: the version directory, or the core's error."""

    var filled: Optional[Filled]
    var error: Optional[UnpackError]

    def __init__(out self):
        self.filled = None
        self.error = None


def _publish[F: PackageFs](fs: F, version: String) raises -> _Published:
    """Publishes `version` through `fs`, filling it with `_Fill`."""
    var order = FillOrder(ServiceName.parse(SERVICE), Version.parse(version), _digest(version))
    var res = _Published()
    try:
        res.filled = stage_filled(order, fs, _NoSame(), _Fill())
    except e:
        if e.kind == FillError.UNPACK:
            res.error = e.unpack.copy()
        else:
            raise Error("the fill failed: " + String(e))
    return res^


def _filled(res: _Published) raises -> Filled:
    if not res.filled:
        raise Error("the publish failed: " + String(res.error.value()))
    return res.filled.value().copy()


def _error(res: _Published) raises -> UnpackError:
    if not res.error:
        raise Error("the publish passed")
    return res.error.value().copy()


def _install(rig: VersionRig, version: String) raises:
    """Publishes `version` on the healthy port."""
    _ = _filled(_publish(rig.host(), version))


def _state(rig: VersionRig) raises -> String:
    """What is in the service directory: each name with what a link points at."""
    var text = String()
    for name in rig.listing():
        var path = join(rig.service(), name)
        text += name
        if lstat(path).value().kind == FileKind.SYMLINK:
            text += "->" + readlink(path)
        text += ";"
    return text^


def _published() -> String:
    return VERSION + "," + VERSION + ".seal"


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


def _orphans[F: PackageFs](service: String, fs: F) raises -> String:
    """The reason `remove_orphans` fails with, or `ok`."""
    var name = ServiceName.parse(service)
    try:
        remove_orphans(name, fs)
    except e:
        return e.reason()
    return "ok"


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _two_installed(rig: VersionRig) raises -> Layout:
    """1.4.1 and 1.4.2 installed, `current` at the second and `previous` at the first."""
    _install(rig, "1.4.1")
    _install(rig, "1.4.2")
    var layout = Layout.package(rig.service())
    layout.switch("1.4.1")
    layout.switch("1.4.2")
    return layout^


def _enospc_matcher(which: Int) -> Matcher:
    if which == 0:
        return Matcher.of(Call.WRITE).with_path_suffix(".1.5.0.seal.tmp")
    if which == 1:
        return Matcher.of(Call.FILE_SYNC)
    if which == 2:
        return Matcher.of(Call.SYNC_DIR)
    return Matcher.of(Call.CREATE_FILE)


# Proves a full disk (ENOSPC at the write of the seal, at its fsync and at a directory fsync) and an
# exceeded quota (EDQUOT at the create of the seal) are each `NoSpace` (reason `no_space`, text starting
# "no space left"), and no `.stage-*`, no new version and no seal of it stay: the versions `current` and
# `previous` point at, their seals and both links are as they were. Catches a full disk that leaves a
# partial version, or makes room by deleting.
def test_enospc_while_publishing_leaves_no_partial_version() raises:
    for which in range(4):
        var rig = VersionRig.new(test_tmpdir(), "f_enospc")
        if rig.place_is_open():
            return
        var layout = _two_installed(rig)
        var before = _state(rig)
        var fake = faulty(rig.host())
        fake.fail(_enospc_matcher(which), 0, EDQUOT if which == 3 else ENOSPC)
        var err = _error(_publish(fake, VERSION))
        assert_true(err.kind == UnpackError.NO_SPACE, String(which))
        assert_equal(err.reason(), "no_space", String(which))
        assert_true(String(err).startswith("no space left"), String(err))
        assert_equal(_state(rig), before, String(which))
        layout.check_tree("1.4.1")
        layout.check_tree("1.4.2")
        assert_equal(layout.current().value(), "1.4.2")
        assert_equal(layout.previous().value(), "1.4.1")


# Proves the publish stopped at each call of the port in turn, as a crash there would stop it, leaves
# `<version>` either absent or whole with a seal that matches it and the package, and that after
# `remove_orphans` the next publish gives the sealed version with nothing else beside it, at 0700; only
# a crash at the last three calls finds the version in place. Catches a version directory that can exist
# half-written, or without its seal.
def test_a_crash_during_a_publish_leaves_no_version_directory() raises:
    var clean = VersionRig.new(test_tmpdir(), "f_crash_count")
    if clean.place_is_open():
        return
    var counted = faulty(clean.host())
    _ = _filled(_publish(counted, VERSION))
    var calls = len(counted.calls())
    assert_true(calls > 10, String(calls))
    var found = 0
    for crash in range(calls):
        var rig = VersionRig.new(test_tmpdir(), "f_crash")
        var fake = faulty(rig.host())
        fake.crash_at(crash)
        var result = _publish(fake, VERSION)
        assert_true(Bool(result.error), "a crash at call " + String(crash) + " was not seen")
        var layout = Layout.package(rig.service())
        var dir = layout.version_path(VERSION)
        if _exists(dir):
            found += 1
            layout.check_tree(VERSION)
            var bytes = _seal_bytes(layout, VERSION)
            var seal = Seal.parse(Span(bytes))
            assert_equal(seal.package_digest(), _digest(VERSION).as_str(), "crash at " + String(crash))
        assert_equal(_orphans(SERVICE, rig.host()), "ok")
        var again = _filled(_publish(rig.host(), VERSION))
        assert_equal(again.dir, dir, "crash at " + String(crash))
        assert_equal(names_text(rig.listing()), _published(), "crash at " + String(crash))
        assert_equal(mode_of(dir), 0o700, "crash at " + String(crash))
    assert_equal(found, 3)


def _seal_bytes(layout: Layout, version: String) raises -> List[UInt8]:
    """The bytes of the seal of `version` of `layout`."""
    return read_seal(layout.seal_path(version))


# Proves a publish works where a directory that is not writable cannot be renamed: on a port that
# renames as macOS does for a caller that is not root (a directory its owner cannot write is refused
# with EACCES, even within one parent), the stage is renamed while its owner can still write it, and the
# published version is whole, sealed and 0700. The port is shown to refuse such a rename first, so the
# test cannot pass on a port that renames everything. Catches a publish that renames a read-only stage.
def test_the_stage_is_renamed_where_a_read_only_directory_cannot_be_renamed() raises:
    var rig = VersionRig.new(test_tmpdir(), "f_mac_rename")
    if rig.place_is_open():
        return
    var fake = faulty(rig.host())
    fake.mac_rename()
    mkdir_p(join(rig.service(), "ro"))
    chmod(join(rig.service(), "ro"), 0o555)
    var refused = -1
    try:
        fake.rename(SERVICE + "/ro", SERVICE + "/moved")
    except e:
        refused = e.errno
    assert_equal(refused, EACCES)
    chmod(join(rig.service(), "ro"), 0o755)
    remove_tree(join(rig.service(), "ro"))
    var first = _filled(_publish(fake, VERSION))
    assert_true(first.fresh)
    assert_equal(names_text(rig.listing()), _published())
    var layout = Layout.package(rig.service())
    layout.check_tree(VERSION)
    assert_equal(mode_of(layout.version_path(VERSION)), 0o700)


def _version_mode_matcher() -> Matcher:
    """The mode 0700 given to the published version directory itself."""
    return Matcher.of(Call.SET_MODE).with_path(SERVICE + "/" + VERSION).with_mode(0o700)


# Proves that when the mode 0700 of the version directory after its rename fails, or its fsync does, the
# publish is an `io_error` ("cannot close the version to other users") that leaves the version whole,
# sealed and 0700 (as the stage was made); the next publish of the order takes it as it is and sets no
# mode, so a failing mode cannot fail it. Catches a version lost, or written again, when the last step of
# its publish fails.
def test_a_version_whose_mode_or_fsync_failed_after_its_rename_is_taken_by_the_next_publish() raises:
    for what in range(2):
        var rig = VersionRig.new(test_tmpdir(), "f_settle")
        if rig.place_is_open():
            return
        var fake = faulty(rig.host())
        if what == 0:
            fake.fail(_version_mode_matcher(), 0, EIO)
        else:
            fake.fail(Matcher.of(Call.SYNC_DIR).with_path(SERVICE + "/" + VERSION), 0, EIO)
        var err = _error(_publish(fake, VERSION))
        assert_true(err.kind == UnpackError.IO, String(what))
        assert_equal(err.what, "cannot close the version to other users")
        assert_equal(err.reason(), "io_error", String(what))
        assert_equal(names_text(rig.listing()), _published(), String(what))
        var layout = Layout.package(rig.service())
        layout.check_tree(VERSION)
        var dir = layout.version_path(VERSION)
        assert_equal(mode_of(dir), 0o700, String(what))

        var failing = faulty(rig.host())
        failing.fail(_version_mode_matcher(), 0, EIO)
        var again = _filled(_publish(failing, VERSION))
        assert_false(again.fresh, String(what))
        for call in failing.calls():
            assert_false(call.kind == Call.SET_MODE, String(what))
        assert_equal(mode_of(dir), 0o700, String(what))
        layout.check_tree(VERSION)


# Proves a version an earlier release left open (0555) is set 0700 by the next publish of the order; when
# that mode fails, the publish is an `io_error` that leaves the version whole, sealed and as it was, and the
# publish after it closes it. Catches a version staying open, or being lost, when it cannot be closed.
def test_a_version_left_open_by_an_earlier_release_is_closed_by_the_next_publish() raises:
    var rig = VersionRig.new(test_tmpdir(), "f_close_open")
    if rig.place_is_open():
        return
    _ = _filled(_publish(rig.host(), VERSION))
    var layout = Layout.package(rig.service())
    var dir = layout.version_path(VERSION)
    chmod(dir, 0o555)

    var failing = faulty(rig.host())
    failing.fail(_version_mode_matcher(), 0, EIO)
    var err = _error(_publish(failing, VERSION))
    assert_true(err.kind == UnpackError.IO)
    assert_equal(err.what, "cannot close the version to other users")
    assert_equal(mode_of(dir), 0o555)
    layout.check_tree(VERSION)
    assert_equal(names_text(rig.listing()), _published())

    var again = _filled(_publish(rig.host(), VERSION))
    assert_false(again.fresh)
    assert_equal(mode_of(dir), 0o700)
    layout.check_tree(VERSION)


# Proves `remove_orphans` removes every `.stage-*` (read-only contents included), every `.<version>.seal.tmp`
# and every seal without its version, keeps a sealed version, its seal, the links, other files and every other
# service's directory, has nothing to remove for a service with no directory, and refuses a service that is a file
# (`io_error`). Catches orphans left behind, or more than orphans removed.
def test_a_crashed_staging_directory_is_removed_at_start() raises:
    var rig = VersionRig.new(test_tmpdir(), "f_orphans")
    if rig.place_is_open():
        return
    _install(rig, "1.4.2")
    var service = rig.service()
    mkdir_p(join(service, ".stage-x/bin"))
    _put(join(service, ".stage-x/bin/half"), "half")
    chmod(join(service, ".stage-x/bin"), 0o555)
    chmod(join(service, ".stage-x"), 0o555)
    mkdir(join(service, ".stage-y"))
    _put(join(service, "." + VERSION + ".seal.tmp"), "{")
    _put(join(service, "9.9.9.seal"), "{}")
    _put(join(service, "notes"), "kept")
    symlink("1.4.2", join(service, "current"))
    var other = join(rig.packages, "other")
    mkdir_p(join(other, ".stage-z"))
    _put(join(other, "1.0.seal"), "{}")

    assert_equal(_orphans(SERVICE, rig.host()), "ok")
    assert_equal(names_text(rig.listing()), "1.4.2,1.4.2.seal,current,notes")
    Layout.package(service).check_tree("1.4.2")
    assert_true(_exists(join(other, ".stage-z")))
    assert_true(_exists(join(other, "1.0.seal")))

    assert_equal(_orphans("absent", rig.host()), "ok")
    assert_false(_exists(join(rig.packages, "absent")))

    _put(join(rig.packages, "afile"), "x")
    var err = String()
    var afile = ServiceName.parse("afile")
    var host = rig.host()
    try:
        remove_orphans(afile, host)
    except e:
        assert_true(e.kind == UnpackError.IO)
        err = e.reason()
    assert_equal(err, "io_error")


def _step_matcher(step: Int) -> Matcher:
    if step == 0 or step == 1:
        return Matcher.of(Call.WRITE)
    if step == 2:
        return Matcher.of(Call.FILE_SYNC).with_path_suffix(".1.5.0.seal.tmp")
    if step == 3:
        return Matcher.of(Call.RENAME).with_path_suffix(".1.5.0.seal.tmp")
    if step == 4:
        return Matcher.of(Call.SYNC_DIR).with_path(SERVICE)
    return Matcher.of(Call.RENAME).with_to_suffix("1.5.0")


# Proves a failure at a step of the publish, or a half-done write, gives the reason of its error (a write of the seal
# that fails half done with ENOSPC or EIO, the fsync of the temporary seal, the rename of the seal, the fsync of the
# service directory after it, the rename of the tree), leaves no new version and no seal of it, and the installed
# versions and links as they were. Catches a seal left without its version, or a changed installed version.
def test_a_failure_at_each_step_of_the_publish_leaves_the_host_as_it_was() raises:
    for step in range(6):
        var rig = VersionRig.new(test_tmpdir(), "f_publish")
        if rig.place_is_open():
            return
        var layout = _two_installed(rig)
        var before = _state(rig)
        var fake = faulty(rig.host())
        fake.partial()
        var errno = ENOSPC if (step == 0 or step == 2) else EIO
        var reason = "no_space" if (step == 0 or step == 2) else "io_error"
        fake.fail(_step_matcher(step), 0, errno)
        var err = _error(_publish(fake, VERSION))
        assert_equal(err.reason(), reason, String(step) + ": " + String(err))
        assert_equal(_state(rig), before, String(step))
        layout.check_tree("1.4.1")
        layout.check_tree("1.4.2")


# Proves that when the removal of the staging directory fails too, the error of the publish stands, what is left
# is only orphans, and `remove_orphans` then leaves the host as it was. Catches a cleanup that fails taken for a clean
# host, or leaving what the next run cannot remove.
def test_a_cleanup_that_fails_leaves_only_orphans() raises:
    var rig = VersionRig.new(test_tmpdir(), "f_cleanup")
    if rig.place_is_open():
        return
    _install(rig, "1.4.2")
    var before = _state(rig)
    var fake = faulty(rig.host())
    var kinds = List[Int]()
    kinds.append(Call.FILE_SYNC)
    kinds.append(Call.REMOVE_TREE)
    fake.fail_all(Matcher.of_kinds(kinds), ENOSPC)
    var err = _error(_publish(fake, VERSION))
    assert_true(err.kind == UnpackError.NO_SPACE)
    var any_stage = False
    for name in rig.listing():
        if name.startswith(".stage-"):
            any_stage = True
    assert_true(any_stage, names_text(rig.listing()))
    assert_equal(_orphans(SERVICE, rig.host()), "ok")
    assert_equal(_state(rig), before)


# Proves a failure of the last fsync, after the tree's rename, loses neither the version nor its seal: the version stays
# whole and sealed even when looking at it in the cleanup fails too, and the next publish of the order takes it as it
# is. Catches a published version removed by the cleanup of a failed publish.
def test_a_version_published_before_a_failed_fsync_stays_and_is_used() raises:
    var rig = VersionRig.new(test_tmpdir(), "f_last_fsync")
    if rig.place_is_open():
        return
    var fake = faulty(rig.host())
    fake.fail_after(Matcher.of(Call.SYNC_DIR).with_path(SERVICE), 1, Matcher.of(Call.EXISTS), ENOSPC)
    var err = _error(_publish(fake, VERSION))
    assert_true(err.kind == UnpackError.NO_SPACE)
    assert_equal(names_text(rig.listing()), _published())
    Layout.package(rig.service()).check_tree(VERSION)
    var again = _filled(_publish(rig.host(), VERSION))
    assert_false(again.fresh)


struct _Nested(CallHook, Copyable, Movable):
    """Between the rename of the seal and of the tree, a second publish and an orphan removal of the same service, on
    another handle of the packages directory: notes what each said, and whether the first's stage and seal are still there."""

    var packages: String
    var seen: Notes

    def __init__(out self, packages: String, seen: Notes):
        self.packages = packages.copy()
        self.seen = seen.copy()

    def _run(self) raises:
        var other = HostFs.open(self.packages, me())
        var published = _publish(other, VERSION)
        var said = String("ok")
        if published.error:
            said = published.error.value().reason()
        self.seen.add("publish " + said)
        self.seen.add("remove " + _orphans(SERVICE, other))
        var stage = False
        var sealed = False
        for name in list_names(join(self.packages, SERVICE)):
            if name.startswith(".stage-"):
                stage = True
            if name == VERSION + ".seal":
                sealed = True
        self.seen.add("stage and seal " + String(stage and sealed))

    def on_call(self, call: Call):
        try:
            self._run()
        except e:
            self.seen.add("the hook failed: " + String(e))


# Proves that while a publish is between the rename of its seal and of its tree, a second publish of the service and
# `remove_orphans` are each refused with `io_error` and remove nothing, and the first finishes with its version whole; and
# a lock held by another holder refuses a publish the same way. Catches two publishes of one service, or an orphan removal
# during a publish, touching each other's work.
def test_a_publish_holds_its_service_against_other_publishes_and_orphan_removal() raises:
    var rig = VersionRig.new(test_tmpdir(), "f_lock")
    if rig.place_is_open():
        return
    var seen = Notes()
    var fake = faulty_hooked(
        rig.host(),
        Matcher.of(Call.RENAME).with_to_suffix(VERSION),
        _Nested(rig.packages, seen),
    )
    _ = _filled(_publish(fake, VERSION))
    var lines = seen.lines()
    assert_equal(len(lines), 3)
    assert_equal(lines[0], "publish io_error")
    assert_equal(lines[1], "remove io_error")
    assert_equal(lines[2], "stage and seal True")
    assert_equal(names_text(rig.listing()), _published())
    Layout.package(rig.service()).check_tree(VERSION)

    var held = rig.host()
    var hold = held.lock(SERVICE)
    var err = _error(_publish(rig.host(), "1.6.0"))
    assert_true(err.kind == UnpackError.IO)
    assert_true("lock of the service" in err.what, err.what)
    assert_false(_exists(join(rig.service(), "1.6.0")))
    _ = hold^


# Proves a packages directory nobody may write refuses a first publish (`io_error` "cannot create the service
# directory", nothing made), and a failed look at the service directory stops `remove_orphans` before it removes anything
# ("cannot look at the package directory"). Catches a service directory that cannot be made or looked at being passed over.
def test_a_service_directory_that_cannot_be_made_or_looked_at_stops_the_work() raises:
    var rig = VersionRig.new(test_tmpdir(), "f_service_dir")
    if rig.place_is_open():
        return
    if geteuid() == 0:
        print("skipped the refusal of a packages directory nobody may write: root writes it")
    else:
        chmod(rig.packages, 0o555)
        var err = _error(_publish(rig.host(), VERSION))
        assert_true(err.kind == UnpackError.IO)
        assert_equal(err.what, "cannot create the service directory")
        chmod(rig.packages, 0o755)
        assert_false(_exists(rig.service()))
    _install(rig, VERSION)
    mkdir(join(rig.service(), ".stage-left"))
    var fake = faulty(rig.host())
    fake.fail(Matcher.of(Call.EXISTS), 0, EIO)
    var said = String()
    var what = String()
    var named = ServiceName.parse(SERVICE)
    try:
        remove_orphans(named, fake)
    except e:
        said = e.reason()
        what = e.what
    assert_equal(said, "io_error")
    assert_equal(what, "cannot look at the package directory")
    assert_true(_exists(join(rig.service(), ".stage-left")))
    _put(join(rig.packages, "afile"), "x")
    var host = rig.host()
    var failed = False
    try:
        _ = host.exists("afile/x")
    except e:
        failed = True
    assert_true(failed)
    assert_false(host.exists("absent/x"))


# Proves a service directory left 0755 (listed by every user), or 0700 (passed through by no service user), is given
# 0711 by the next publish, which publishes into it, and `create_service` on a directory already 0711 changes nothing;
# and a link in the place of the service directory is refused, not followed, and its target (0755) is left as it was.
# Catches a service directory an earlier release left otherwise staying so.
def test_a_service_directory_left_open_or_closed_is_given_its_mode_by_the_next_publish() raises:
    for left in [0o755, 0o700]:
        var rig = VersionRig.new(test_tmpdir(), "f_half_made_" + String(left))
        if rig.place_is_open():
            return
        mkdir(rig.service())
        chmod(rig.service(), left)
        _ = _filled(_publish(rig.host(), VERSION))
        assert_equal(mode_of(rig.service()), 0o711, String(left))
        rig.host().create_service(SERVICE)
        assert_equal(mode_of(rig.service()), 0o711, String(left))
        assert_equal(names_text(rig.listing()), _published(), String(left))

    var rig = VersionRig.new(test_tmpdir(), "f_service_link")
    var elsewhere = join(rig.root, "elsewhere")
    mkdir(elsewhere)
    chmod(elsewhere, 0o755)
    symlink(elsewhere, rig.service())
    var err = _error(_publish(rig.host(), VERSION))
    assert_true(err.kind == UnpackError.IO)
    assert_equal(err.what, "cannot create the service directory")
    assert_equal(mode_of(elsewhere), 0o755)
    assert_equal(len(list_names(elsewhere)), 0)


# Proves that when the removal of a leftover staging directory fails, the publish stops with `io_error` ("cannot remove an
# orphan") before it stages anything. Catches an orphan that cannot be removed being passed over.
def test_an_orphan_that_cannot_be_removed_stops_the_publish() raises:
    var rig = VersionRig.new(test_tmpdir(), "f_orphan_stuck")
    mkdir_p(join(rig.service(), ".stage-old"))
    var fake = faulty(rig.host())
    fake.fail(Matcher.of(Call.REMOVE_TREE), 0, EIO)
    var err = _error(_publish(fake, VERSION))
    assert_true(err.kind == UnpackError.IO)
    assert_equal(err.what, "cannot remove an orphan")
    assert_equal(err.reason(), "io_error")
    for call in fake.calls():
        assert_false(call.kind == Call.CREATE_STAGE)
    assert_equal(names_text(rig.listing()), ".stage-old")


# Proves a 245-byte version, whose `.<version>.seal.tmp` is exactly 255 bytes, is published through the host port to a sealed
# version directory whose seal names the package, no temporary seal stays, and a second publish of the order writes nothing and
# returns the version. Catches a version bound that refuses a version which fits.
def test_the_longest_version_is_published_and_found_again() raises:
    var rig = VersionRig.new(test_tmpdir(), "f_longest")
    if rig.place_is_open():
        return
    var version = String()
    for _ in range(245):
        version += "1"
    assert_equal(("." + version + ".seal.tmp").byte_length(), 255)
    var first = _filled(_publish(rig.host(), version))
    assert_true(first.fresh)
    assert_equal(first.dir, join(rig.service(), version))
    assert_equal(names_text(rig.listing()), version + "," + version + ".seal")
    var layout = Layout.package(rig.service())
    var bytes = _seal_bytes(layout, version)
    var seal = Seal.parse(Span(bytes))
    assert_equal(seal.package_digest(), _digest(version).as_str())
    layout.check_tree(version)
    var fake = faulty(rig.host())
    var again = _filled(_publish(fake, version))
    assert_false(again.fresh)
    for call in fake.calls():
        assert_false(call.writes(), call.path)
    assert_equal(names_text(rig.listing()), version + "," + version + ".seal")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
