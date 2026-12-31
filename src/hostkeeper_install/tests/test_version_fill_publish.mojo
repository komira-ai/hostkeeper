# =============================================================================
# test_version_fill_publish.mojo -- `stage_filled`: the failure of each step of the publish, the
# version a failed last step leaves, a crash at every call, the names refused, the orphans removed
# before the fill, and the seal that is not a plain small file.
# =============================================================================
#
# The port of the last ten tests of crates/hostkeeper-install/tests/version/fill.rs, under the
# names they have there (the first ten are in test_version_fill.mojo, whose `_Same`, `_Fill`
# and `_call_with` helpers this file repeats, with two more ways to fill: a fifo and an `apt/`
# nobody can read). The Rust matchers and the hook of `Faulty` are the data `Matcher` and the
# trait `CallHook` of `hostkeeper_install.fakes`; the hook of the last-but-one test chmods the
# stage's `apt/` when the port is asked to fsync the stage.
#
# Where the tests run as root, the assertions that need a directory nobody can read say so and stop.
# A test that needs the sealed version to pass the layout's tree check stops, with the reason, in
# a place that check refuses by itself (`VersionRig.place_is_open`).
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_steps._sys import IoError, chmod, geteuid, join, list_names, mkdir, mkdir_p, mkfifo, read_file, symlink, unlink, write_atomic
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.layout import Layout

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
from hostkeeper_install.version_fs import PackageFs

comptime ENOSPC = 28


def digest() -> Sha256Hex:
    return Sha256Hex.parse(sha256_hex("the .deb")).value().copy()


def other_digest() -> Sha256Hex:
    return Sha256Hex.parse(sha256_hex("another .deb")).value().copy()


comptime INSTALL = 0
"""The fill writes `tree/` and `apt/` and `target.json`."""
comptime FAILING = 1
"""The fill installs, then fails with `dpkg-deb failed`."""
comptime OBSERVE = 2
"""The fill notes the mode of its stage and what is in it, then installs."""
comptime LIST_PARENT = 3
"""The fill notes the names beside its stage, then installs."""
comptime PANIC = 4
"""The fill must not be called: it notes the call and refuses."""
comptime FIFO = 5
"""The fill installs and adds a fifo to `tree/`."""
comptime LOCK_APT = 6
"""The fill installs and takes every permission off `apt/`."""


def _mk(path: String) raises IoError:
    """A directory `path` at 0755."""
    mkdir(path)
    chmod(path, 0o755)


def _put(path: String, text: String, mode: Int) raises IoError:
    try:
        with open(path, "w") as f:
            f.write(text)
    except e:
        raise IoError.other(String(e))
    chmod(path, mode)


def _install_into(stage: String) raises IoError:
    """What an installer writes into a stage: `tree/` and `apt/` of plain files and directories, and `target.json`."""
    _mk(join(stage, "tree"))
    _mk(join(stage, "tree/usr"))
    _mk(join(stage, "tree/usr/bin"))
    _mk(join(stage, "apt"))
    _put(join(stage, "tree/usr/bin/tool"), "#!tool\n", 0o755)
    _put(join(stage, "apt/control"), "Package: tool\n", 0o644)
    _put(join(stage, "target.json"), "{}\n", 0o644)


def _parent(path: String) -> String:
    var at = path.rfind("/").or_else(-1)
    var out = String()
    var bytes = path.as_bytes()
    for i in range(at):
        out += chr(Int(bytes[i]))
    return out^


struct _Same(SameCheck, Copyable, Movable):
    """The check of a version that is on the host: notes the directory it is given, and refuses when told to."""

    var calls: Notes
    var says: Optional[String]

    def __init__(out self, says: Optional[String]):
        self.calls = Notes()
        self.says = says.copy()

    def check(self, dir: String) raises CallerError:
        self.calls.add(dir)
        if self.says:
            raise CallerError(self.says.value())


struct _Fill(FillTree, Copyable, Movable):
    """The fill of a stage: notes each stage it is called with (`calls`) and what it saw (`saw`)."""

    var calls: Notes
    var saw: Notes
    var how: Int
    var packages: String

    def __init__(out self, how: Int, packages: String):
        self.calls = Notes()
        self.saw = Notes()
        self.how = how
        self.packages = packages.copy()

    def fill(self, stage: String) raises CallerError:
        self.calls.add(stage)
        if self.how == PANIC:
            raise CallerError("filled a version that is there")
        try:
            if self.how == OBSERVE:
                self.saw.add("mode " + String(mode_of(stage)))
                self.saw.add("entries " + String(len(list_names(stage))))
                self.saw.add("inside " + String(stage.startswith(self.packages)))
            if self.how == LIST_PARENT:
                for name in list_names(_parent(stage)):
                    self.saw.add(name)
            _install_into(stage)
            if self.how == FIFO:
                mkfifo(join(stage, "tree/pipe"), 0o644)
            if self.how == LOCK_APT:
                chmod(join(stage, "apt"), 0o000)
        except e:
            raise CallerError(String(e))
        if self.how == FAILING:
            raise CallerError("dpkg-deb failed")


struct _Run(Movable):
    """What a call did: its result or its error, and how often `same` and `fill` ran."""

    var filled: Optional[Filled]
    var error: Optional[FillError]
    var same: Int
    var fill: Int
    var saw: List[String]

    def __init__(out self):
        self.filled = None
        self.error = None
        self.same = 0
        self.fill = 0
        self.saw = List[String]()


def _call_with[
    F: PackageFs
](fs: F, rig: VersionRig, version: String, package: Sha256Hex, same_says: Optional[String], how: Int) raises -> _Run:
    var order = FillOrder(ServiceName.parse(SERVICE), Version.parse(version), package.copy())
    var same = _Same(same_says)
    var fill = _Fill(how, rig.packages)
    var run = _Run()
    try:
        run.filled = stage_filled(order, fs, same, fill)
    except e:
        run.error = e.copy()
    run.same = len(same.calls.lines())
    run.fill = len(fill.calls.lines())
    run.saw = fill.saw.lines()
    return run^


def _call[F: PackageFs](fs: F, rig: VersionRig, version: String, package: Sha256Hex) raises -> _Run:
    return _call_with(fs, rig, version, package, None, INSTALL)


def _ok(run: _Run) raises -> Filled:
    if not run.filled:
        raise Error("the call failed: " + String(run.error.value()))
    return run.filled.value().copy()


def _unpack_error(run: _Run) raises -> UnpackError:
    if run.error and run.error.value().kind == FillError.UNPACK:
        return run.error.value().unpack.copy()
    raise Error("not a core failure")


def _published() -> String:
    return VERSION + "," + VERSION + ".seal"


def _step_matcher(step: Int) -> Matcher:
    """The call of the publish the step number `step` of the next test fails."""
    if step == 0:
        return Matcher.of(Call.SYNC_DIR).with_name_prefix(".stage-")
    if step == 1:
        return Matcher.of(Call.WRITE).with_path_suffix(".1.5.0.seal.tmp")
    if step == 2:
        return Matcher.of(Call.FILE_SYNC).with_path_suffix(".1.5.0.seal.tmp")
    if step == 3:
        return Matcher.of(Call.RENAME).with_path_suffix(".1.5.0.seal.tmp")
    if step == 4:
        return Matcher.of(Call.SYNC_DIR).with_path(SERVICE)
    return Matcher.of(Call.RENAME).with_to_suffix(VERSION)


def _step_name(step: Int) -> String:
    if step == 0:
        return "the fsync of the stage"
    if step == 1:
        return "the write of the temporary seal"
    if step == 2:
        return "the fsync of the temporary seal"
    if step == 3:
        return "the rename of the seal"
    if step == 4:
        return "the fsync after the seal's rename"
    return "the rename of the tree"


# Proves a failure at the fsync of the filled tree's top, the write and the fsync of the
# temporary seal, the rename of the seal, the fsync after it and the rename of the tree gives the
# reason of its error (ENOSPC is `no_space`, EIO is `io_error`) and leaves the service directory
# empty. Catches a failure at a step of the publish that leaves a stage, a temporary seal or a seal
# without its version.
def test_a_failure_at_each_step_of_the_publish_leaves_the_service_as_it_was() raises:
    for step in range(6):
        var rig = VersionRig.new(test_tmpdir(), "fill_publish_fails")
        var fake = faulty(rig.host())
        var errno = ENOSPC if step == 1 else EIO
        var reason = "no_space" if step == 1 else "io_error"
        fake.fail(_step_matcher(step), 0, errno)
        var err = _unpack_error(_call(fake, rig, VERSION, digest()))
        assert_equal(err.reason(), reason, _step_name(step))
        assert_equal(names_text(rig.listing()), "", _step_name(step))


# Proves a failed mode or fsync of the version after its rename leaves the version and its seal,
# closed (0700, as the stage was made; the error is `io_error`), and the next call finds it sealed and
# returns `fresh: false` after `same`, without filling. Catches a version published by a failed call
# being removed.
def test_a_version_whose_last_publish_step_failed_is_kept_closed_and_taken_by_the_next_call() raises:
    for what in range(2):
        var rig = VersionRig.new(test_tmpdir(), "fill_settle")
        if rig.place_is_open():
            return
        var fake = faulty(rig.host())
        if what == 0:
            fake.fail(Matcher.of(Call.SET_MODE).with_path_suffix(VERSION), 0, EIO)
        else:
            fake.fail(Matcher.of(Call.SYNC_DIR).with_path_suffix(VERSION), 0, EIO)
        var err = _unpack_error(_call(fake, rig, VERSION, digest()))
        assert_equal(err.reason(), "io_error", String(what))
        assert_equal(names_text(rig.listing()), _published(), String(what))
        var dir = join(rig.service(), VERSION)
        assert_equal(mode_of(dir), 0o700, String(what))
        var run = _call(rig.host(), rig, VERSION, digest())
        assert_equal(run.same, 1, String(what))
        assert_equal(run.fill, 0, String(what))
        assert_false(_ok(run).fresh)
        assert_equal(mode_of(dir), 0o700, String(what))
        Layout.package(rig.service()).check_tree(VERSION)


# Proves a version an earlier release published open to every user (its directory 0555, the service
# directory 0755) is closed when it is reused: the next call of the same order finds it sealed, makes the
# version 0700 and the service directory 0711 without filling, and the seal still holds (the mode of the
# version directory is not part of the tree digest). Catches a version staying open when it is reused.
def test_a_version_an_earlier_release_left_open_is_closed_by_the_next_call() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_close_open")
    if rig.place_is_open():
        return
    _ = _ok(_call(rig.host(), rig, VERSION, digest()))
    var dir = join(rig.service(), VERSION)
    var sealed = tree_digest(dir)
    chmod(dir, 0o555)
    chmod(rig.service(), 0o755)
    var run = _call(rig.host(), rig, VERSION, digest())
    assert_equal(run.same, 1)
    assert_equal(run.fill, 0)
    assert_false(_ok(run).fresh)
    assert_equal(mode_of(dir), 0o700)
    assert_equal(mode_of(rig.service()), 0o711)
    assert_equal(tree_digest(dir), sealed)
    Layout.package(rig.service()).check_tree(VERSION)


# Proves a crash at every call of the port, in turn, leaves nothing but orphans or a whole sealed version,
# and the next call on a healthy port ends with the version sealed, 0700, and passing the layout's check.
# Catches a crash that leaves a state the next call cannot finish.
def test_a_crash_at_any_call_is_finished_by_the_next_call() raises:
    var probe = VersionRig.new(test_tmpdir(), "fill_crash_probe")
    if probe.place_is_open():
        return
    var recorder = faulty(probe.host())
    _ = _ok(_call(recorder, probe, VERSION, digest()))
    var total = len(recorder.calls())
    assert_true(total > 10, String(total))
    for at in range(total):
        var rig = VersionRig.new(test_tmpdir(), "fill_crash")
        var fake = faulty(rig.host())
        fake.crash_at(at)
        var first = _call(fake, rig, VERSION, digest())
        assert_true(Bool(first.error), "call " + String(at))
        var next = _ok(_call(rig.host(), rig, VERSION, digest()))
        assert_equal(next.dir, join(rig.service(), VERSION), "call " + String(at))
        assert_equal(names_text(rig.listing()), _published(), "call " + String(at))
        assert_equal(mode_of(next.dir), 0o700, "call " + String(at))
        Layout.package(rig.service()).check_tree(VERSION)


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


# Proves a name the package directory keeps for itself (`current`, `previous`, a `.seal` and a `.tmp` name)
# is `ReservedVersion` (reason `reserved_version`), 246 and 255 bytes are `VersionTooLong` (reason
# `version_too_long`), and neither `fill` nor any call of the port is made. Catches a reserved name
# reaching the disk.
def test_a_reserved_or_too_long_version_is_refused_before_anything_is_made() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_names")
    var versions = List[String]()
    versions.append("current")
    versions.append("previous")
    versions.append("1.4.2.seal")
    versions.append("x.tmp")
    versions.append(_repeat("1", 246))
    versions.append(_repeat("1", 255))
    for version in versions:
        var fake = faulty(rig.host())
        var run = _call(fake, rig, version, digest())
        assert_equal(run.same, 0)
        assert_equal(run.fill, 0)
        var err = _unpack_error(run)
        if version.byte_length() > 100:
            assert_equal(err.reason(), "version_too_long")
            assert_true(err.kind == UnpackError.VERSION_TOO_LONG)
        else:
            assert_equal(err.reason(), "reserved_version")
            assert_true(err.kind == UnpackError.RESERVED_VERSION)
        assert_equal(len(fake.calls()), 0, version)
    assert_equal(len(list_names(rig.packages)), 0)


def _put(path: String, text: String) raises IoError:
    try:
        with open(path, "w") as f:
            f.write(text)
    except e:
        raise IoError.other(String(e))


# Proves orphans do not survive into a publish: a `.stage-*` directory with read-only contents, a
# `.<version>.seal.tmp` and a seal without its version are removed before the fill runs, while a note
# and another service's orphan are kept. Catches an orphan that outlives the next publish.
def test_orphans_of_the_service_are_removed_before_the_fill() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_orphans")
    var service = rig.service()
    mkdir_p(join(service, ".stage-old/bin"))
    _put(join(service, ".stage-old/bin/half"), "half")
    chmod(join(service, ".stage-old/bin"), 0o555)
    _put(join(service, "." + VERSION + ".seal.tmp"), "{")
    _put(join(service, "9.9.9.seal"), "{}")
    _put(join(service, "notes"), "kept")
    var other = join(rig.packages, "other")
    mkdir_p(join(other, ".stage-z"))
    var run = _call_with(rig.host(), rig, VERSION, digest(), None, LIST_PARENT)
    _ = _ok(run)
    assert_equal(len(run.saw), 2, names_text(run.saw))
    assert_true("notes" in run.saw)
    var other_stage = False
    for name in run.saw:
        if name.startswith(".stage-") and name != ".stage-old":
            other_stage = True
    assert_true(other_stage)
    var left = names_text(rig.listing())
    assert_equal(left, "1.5.0,1.5.0.seal,notes")
    assert_true(len(list_names(join(other, ".stage-z"))) == 0)


# Proves a service directory that cannot be made, locked or listed, and a stage that cannot be made, are
# each `Io` (reason `io_error`) and nothing is filled. Catches such a failure taken as success.
def test_a_service_or_stage_that_cannot_be_made_stops_the_work() raises:
    var kinds = List[Int]()
    kinds.append(Call.CREATE_SERVICE)
    kinds.append(Call.LOCK)
    kinds.append(Call.READ_DIR)
    kinds.append(Call.CREATE_STAGE)
    for kind in kinds:
        var rig = VersionRig.new(test_tmpdir(), "fill_start")
        var fake = faulty(rig.host())
        fake.fail(Matcher.of(kind), 0, EACCES)
        var run = _call(fake, rig, VERSION, digest())
        assert_equal(run.fill, 0)
        assert_equal(_unpack_error(run).reason(), "io_error")
        assert_equal(names_text(rig.listing()), "")


struct _ChmodApt(CallHook, Copyable, Movable):
    """At the fsync of the stage, takes every permission off the stage's `apt/`."""

    var packages: String

    def __init__(out self, packages: String):
        self.packages = packages.copy()

    def on_call(self, call: Call):
        try:
            chmod(join(join(self.packages, call.path), "apt"), 0o000)
        except e:
            pass


def _only_the_stage_remains(rig: VersionRig) raises:
    """A directory whose mode is 0 cannot be opened, so the port cannot remove it: the stage stays, for the orphan
    removal of a later call, and no seal or version does."""
    for name in rig.listing():
        assert_true(name.startswith(".stage-"), name)


# Proves a fifo in the filled tree is `Io` "cannot read the filled tree" naming what it is, a stage with a
# directory that cannot be read is `Io` at the fsync ("cannot make the filled tree durable"), and a directory that
# becomes unreadable between the fsync and the digest is `Io` at the digest; none leaves a seal or a version.
# Catches a tree the digest cannot cover being sealed.
def test_a_filled_tree_that_cannot_be_synced_or_digested_is_refused_and_cleaned_up() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_tree")
    var run = _call_with(rig.host(), rig, VERSION, digest(), None, FIFO)
    var err = _unpack_error(run)
    assert_true(err.kind == UnpackError.IO)
    assert_equal(err.what, "cannot read the filled tree")
    assert_true("neither a regular file nor a directory" in String(err.source))
    assert_equal(err.reason(), "io_error")
    assert_equal(names_text(rig.listing()), "")

    if geteuid() == 0:
        print("skipped: root reads a directory whose mode is 0, so none can be unreadable")
        return
    var locked = VersionRig.new(test_tmpdir(), "fill_tree_unreadable")
    var locked_err = _unpack_error(_call_with(locked.host(), locked, VERSION, digest(), None, LOCK_APT))
    assert_true(locked_err.kind == UnpackError.IO)
    assert_equal(locked_err.what, "cannot make the filled tree durable")
    _only_the_stage_remains(locked)

    var late = VersionRig.new(test_tmpdir(), "fill_tree_digest")
    var fake = faulty_hooked(
        late.host(),
        Matcher.of(Call.SYNC_DIR).with_name_prefix(".stage-"),
        _ChmodApt(late.packages),
    )
    var late_err = _unpack_error(_call(fake, late, VERSION, digest()))
    assert_true(late_err.kind == UnpackError.IO)
    assert_equal(late_err.what, "cannot read the filled tree")
    _only_the_stage_remains(late)


# Proves `FillError` says its cause in its own words, for either side: the caller's text for a fill, the core's
# text for an unpack. Catches a wrapper that adds words to the cause.
def test_a_fill_error_displays_the_error_of_either_side() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_display")
    var fill = FillError.of_caller(CallerError("no network"))
    assert_equal(String(fill), "no network")
    var fake = faulty(rig.host())
    fake.fail(Matcher.of(Call.CREATE_SERVICE), 0, EIO)
    var err = _unpack_error(_call(fake, rig, VERSION, digest()))
    assert_equal(String(FillError.of_unpack(err.copy())), String(err))


# Proves a seal that is a link, a fifo or a file over the bound, in place of the seal of a version on the host, is a
# seal that cannot be read (`SealUnreadable`, reason `io_error`), the call returns without blocking and touches
# nothing, and the real seal put back is taken as it was. Catches a seal read that follows a link, waits on a pipe or
# reads without a bound.
def test_a_seal_that_is_a_link_a_fifo_or_too_large_is_unreadable() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_odd_seal")
    if rig.place_is_open():
        return
    _ = _ok(_call(rig.host(), rig, VERSION, digest()))
    var seal = join(rig.service(), VERSION + ".seal")
    var sealed = read_file(seal)
    var outside = join(rig.root, "outside.seal")
    write_atomic(rig.root, "outside.seal", Span(sealed))
    for what in range(3):
        unlink(seal)
        if what == 0:
            symlink(outside, seal)
        elif what == 1:
            mkfifo(seal, 0o644)
        else:
            var spaces = _repeat(" ", 4097)
            write_atomic(rig.service(), VERSION + ".seal", spaces.as_bytes())
        var fake = faulty(rig.host())
        var run = _call(fake, rig, VERSION, digest())
        assert_equal(run.same, 0, String(what))
        assert_equal(run.fill, 0, String(what))
        var err = _unpack_error(run)
        assert_true(err.kind == UnpackError.SEAL_UNREADABLE, String(what))
        assert_equal(err.reason(), "io_error", String(what))
        for call in fake.calls():
            assert_false(call.writes(), String(what))
    unlink(seal)
    write_atomic(rig.service(), VERSION + ".seal", Span(sealed))
    assert_false(_ok(_call(rig.host(), rig, VERSION, digest())).fresh)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
