# =============================================================================
# test_version_fill.mojo -- `stage_filled`: a stage the caller fills, published sealed; a
# version that is on the host already; the seal and the tree it names.
# =============================================================================
#
# The port of the first ten tests of crates/hostkeeper-install/tests/version/fill.rs, under the
# names they have there (the other ten are in test_version_fill_publish.mojo). The Rust closures
# `same` and `fill` are the traits `SameCheck` and `FillTree` of `hostkeeper_install.version_fill`,
# and the caller's error `E` is `CallerError` (a text); a test's own `_Same` and `_Fill` note
# what they were asked in a `Notes` they share with the test, and `_Fill` plays what the Rust
# closures do (install, install and fail, look at the stage, list the service directory, refuse
# to be called). The port `PackageFs` is the real `HostFs` or the recording `Faulty` of
# `hostkeeper_install.fakes`.
#
# Where the tests run as root, the two assertions that need a directory nobody can read say so
# and stop, as the Rust tests do. A test that needs the sealed version to pass the layout's tree
# check stops, with the reason, in a place that check refuses by itself (`VersionRig.place_is_open`).
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_steps._sys import IoError, chmod, geteuid, join, list_names, mkdir, mkdir_p, read_file, read_text, unlink, write_atomic
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.seal import Seal, read_seal

from hostkeeper_install.fakes import (
    EIO,
    Call,
    Matcher,
    SERVICE,
    VERSION,
    VersionRig,
    faulty,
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


# Proves a fill is published sealed with the given package digest and the digest of the tree as
# walked: the version is `fresh`, its directory is the real path of `packages/<service>/<version>`
# at mode 0700 in a service directory at mode 0711, the seal (mode 0400) records the digests, the
# layout's check of the version passes, and the stage is gone. Catches a fill published without its
# seal, open to other users, or in a service directory its service's user cannot pass through.
def test_a_fill_is_published_sealed_with_the_given_package_digest_and_the_walked_tree_digest() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_publish")
    if rig.place_is_open():
        return
    var run = _call(rig.host(), rig, VERSION, digest())
    assert_equal(run.fill, 1)
    assert_equal(run.same, 0)
    var filled = _ok(run)
    assert_true(filled.fresh)
    var dir = join(rig.service(), VERSION)
    assert_equal(filled.dir, dir)
    assert_equal(mode_of(dir), 0o700)
    assert_equal(mode_of(rig.service()), 0o711)
    assert_equal(names_text(rig.listing()), _published())
    var layout = Layout.package(rig.service())
    var bytes = read_seal(layout.seal_path(VERSION))
    var seal = Seal.parse(Span(bytes))
    assert_equal(seal.package_digest(), digest().as_str())
    assert_equal(seal.tree_digest(), tree_digest(dir))
    assert_equal(mode_of(join(rig.service(), VERSION + ".seal")), 0o400)
    layout.check_tree(VERSION)
    assert_equal(len(read_file(join(dir, "tree/usr/bin/tool"))), 7)
    assert_equal(len(read_file(join(dir, "target.json"))), 3)


# Proves a second call with the same digest calls `same` with the version directory, not `fill`,
# writes nothing through the port, and returns `fresh: false`. Catches a second call that fills
# again.
def test_a_second_call_with_the_same_digest_checks_the_version_and_does_not_fill() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_again")
    if rig.place_is_open():
        return
    var first = _ok(_call(rig.host(), rig, VERSION, digest()))
    var fake = faulty(rig.host())
    var again = _call_with(fake, rig, VERSION, digest(), None, PANIC)
    var filled = _ok(again)
    assert_false(filled.fresh)
    assert_equal(filled.dir, first.dir)
    assert_equal(again.same, 1)
    assert_equal(again.fill, 0)
    for call in fake.calls():
        assert_false(call.writes(), "wrote: " + call.path)
    assert_equal(names_text(rig.listing()), _published())


# Proves a refusing `same` is the caller's error, unchanged, and the version, its seal and their
# modes are as they were. Catches a refusal taken for success, or one that changes the version.
def test_a_same_check_that_refuses_is_the_callers_error_and_changes_nothing() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_same_refuses")
    if rig.place_is_open():
        return
    _ = _ok(_call(rig.host(), rig, VERSION, digest()))
    var dir = join(rig.service(), VERSION)
    var before = tree_digest(dir)
    var run = _call_with(rig.host(), rig, VERSION, digest(), Optional[String]("the files differ"), INSTALL)
    assert_equal(run.same, 1)
    assert_equal(run.fill, 0)
    assert_true(run.error.value().kind == FillError.FILL)
    assert_equal(run.error.value().caller.why, "the files differ")
    assert_equal(tree_digest(dir), before)
    assert_equal(mode_of(dir), 0o700)
    assert_equal(names_text(rig.listing()), _published())


# Proves a version sealed for another package digest is `ArtifactChanged` naming both digests
# (reason `artifact_changed`), `same` and `fill` are not called, and the version is untouched.
# Catches a version sealed for one package taken for another.
def test_a_version_sealed_for_another_digest_is_refused_and_not_checked() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_other_digest")
    if rig.place_is_open():
        return
    _ = _ok(_call(rig.host(), rig, VERSION, digest()))
    var run = _call(rig.host(), rig, VERSION, other_digest())
    assert_equal(run.same, 0)
    assert_equal(run.fill, 0)
    var err = _unpack_error(run)
    assert_true(err.kind == UnpackError.ARTIFACT_CHANGED)
    assert_equal(err.version, VERSION)
    assert_equal(
        err.why,
        "was sealed for the package " + digest().as_str() + ", not " + other_digest().as_str(),
    )
    assert_equal(err.reason(), "artifact_changed")
    assert_equal(names_text(rig.listing()), _published())


# Proves a version with no seal is `ArtifactChanged` "has no seal", `same` and `fill` are not called,
# and the directory is left alone. Catches a version with no seal taken as installed.
def test_a_version_without_a_seal_is_refused() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_no_seal")
    if rig.place_is_open():
        return
    mkdir_p(join(rig.service(), VERSION))
    var run = _call(rig.host(), rig, VERSION, digest())
    assert_equal(run.same, 0)
    assert_equal(run.fill, 0)
    var err = _unpack_error(run)
    assert_true(err.kind == UnpackError.ARTIFACT_CHANGED)
    assert_equal(err.why, "has no seal")
    assert_equal(names_text(rig.listing()), VERSION)


# Proves a seal that is not JSON is `SealUnreadable` (reason `io_error`), one of a newer schema is
# `SealSchema` (reason `daemon_too_old`), and `same` is not called for either. Catches an unreadable
# or foreign seal taken as a match.
def test_a_seal_that_cannot_be_read_or_is_of_a_newer_schema_is_refused() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_bad_seal")
    if rig.place_is_open():
        return
    mkdir_p(join(rig.service(), VERSION))
    var texts = List[String]()
    texts.append("{")
    texts.append('{"schema":99}')
    var reasons = List[String]()
    reasons.append("io_error")
    reasons.append("daemon_too_old")
    for i in range(2):
        write_atomic(rig.service(), VERSION + ".seal", texts[i].as_bytes())
        var run = _call(rig.host(), rig, VERSION, digest())
        assert_equal(run.same, 0, texts[i])
        assert_equal(run.fill, 0, texts[i])
        var err = _unpack_error(run)
        assert_equal(err.reason(), reasons[i])
        unlink(join(rig.service(), VERSION + ".seal"))
        mkdir_p(join(rig.service(), VERSION))


# Proves a tree edited after its seal is `ArtifactChanged` (reason `artifact_changed`), `same` is not
# called, and the edit is left in place. Catches a tree that changed taken as the sealed one.
def test_a_tree_changed_after_its_seal_is_refused() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_changed")
    if rig.place_is_open():
        return
    _ = _ok(_call(rig.host(), rig, VERSION, digest()))
    var file = join(join(rig.service(), VERSION), "target.json")
    chmod(file, 0o644)
    with open(file, "w") as f:
        f.write('{"edited":true}\n')
    var run = _call(rig.host(), rig, VERSION, digest())
    assert_equal(run.same, 0)
    assert_equal(run.fill, 0)
    assert_true(_unpack_error(run).kind == UnpackError.ARTIFACT_CHANGED)
    assert_equal(read_text(file), '{"edited":true}\n')


# Proves a failing look at the version, and a tree with a directory nobody can read, are `Io`
# (reason `io_error`), the second named "cannot read the version". Catches a version that cannot be
# looked at taken as absent, or a tree that cannot be read taken as changed.
def test_a_version_that_cannot_be_looked_at_or_read_is_an_io_error() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_look")
    if rig.place_is_open():
        return
    _ = _ok(_call(rig.host(), rig, VERSION, digest()))
    var fake = faulty(rig.host())
    fake.fail(Matcher.of(Call.EXISTS).with_path_suffix(VERSION), 0, EIO)
    var err = _unpack_error(_call(fake, rig, VERSION, digest()))
    assert_equal(err.reason(), "io_error")
    if geteuid() == 0:
        print("skipped: root reads a directory whose mode is 0, so none can be unreadable")
        return
    var tools = join(join(rig.service(), VERSION), "tree/usr")
    chmod(tools, 0o000)
    var run = _call(rig.host(), rig, VERSION, digest())
    assert_equal(run.same, 0)
    assert_equal(run.fill, 0)
    var unreadable = _unpack_error(run)
    assert_true(unreadable.kind == UnpackError.IO)
    assert_equal(unreadable.what, "cannot read the version")
    chmod(tools, 0o755)


# Proves a fill that fails after it wrote leaves no stage, no seal and no version: its error comes
# back as the caller's, and the service directory is as it was. Catches a failed fill that leaves its
# work for the next one.
def test_a_fill_that_fails_leaves_no_stage_no_seal_and_no_version() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_fails")
    var run = _call_with(rig.host(), rig, VERSION, digest(), None, FAILING)
    assert_equal(run.same, 0)
    assert_equal(run.fill, 1)
    assert_true(run.error.value().kind == FillError.FILL)
    assert_equal(run.error.value().caller.why, "dpkg-deb failed")
    assert_equal(names_text(rig.listing()), "")


# Proves the stage handed to the fill is an empty directory below the packages directory that its
# owner alone can use (mode 0700). Catches a stage that is open to other users, or not empty.
def test_the_stage_handed_to_the_fill_is_empty_and_private() raises:
    var rig = VersionRig.new(test_tmpdir(), "fill_stage")
    var run = _call_with(rig.host(), rig, VERSION, digest(), None, OBSERVE)
    _ = _ok(run)
    assert_equal(len(run.saw), 3)
    assert_equal(run.saw[0], "mode " + String(0o700))
    assert_equal(run.saw[1], "entries 0")
    assert_equal(run.saw[2], "inside True")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
