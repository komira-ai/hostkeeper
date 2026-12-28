# =============================================================================
# version_fill.mojo -- `stage_filled`: a staging directory the caller filled, sealed and published as a version directory
# (docs/design/packages-lifecycle.md section 6.1).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/version/fill.rs. A repository installer makes its version directory itself: the
# core creates the staging directory, the caller writes into its real path, and the core makes the tree durable, seals it (the
# `.seal` file, with the tree digest of what was written and the package digest the order names), renames it in and keeps it
# 0700. Prune, the boot reseal and the step runner's checks then treat it like any version. No manifest is read: what the tree
# holds is the caller's.
#
# Deviations from the Rust:
#
#   * The closures `same` and `fill` are the traits `SameCheck` and `FillTree`, and the caller's error `E` is `CallerError`, a
#     text (the Rust bound `Debug + Display`).
#   * `FillError` is one struct with a kind (`UNPACK` or `FILL`) and the field of each, and writes its cause's own words.
#   * `FillOrder` and `Filled` own their values where Rust borrows (the order) or holds a `PathBuf`.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.artifact import ArtifactError, read_tree
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.seal import Seal

from hostkeeper_install._sys import fsync_path, join, list_entries
from hostkeeper_install.version_error import UnpackError
from hostkeeper_install.version_fs import PackageFs, ServiceLock
from hostkeeper_install.version_publish import publish
from hostkeeper_install.version_service import begin, check_name, clean_up, make_seal, sealed, settle_if_open


struct CallerError(Copyable, Equatable, Movable, Writable):
    """The caller's own refusal: its fill, or its check of a version already there."""

    var why: String

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


trait SameCheck(Copyable, Deinitable, Movable):
    """The check of a version that is on the host already."""

    def check(self, dir: String) raises CallerError:
        """Looks at the real path `dir` of the version; refuses with the caller's error."""
        ...


trait FillTree(Copyable, Deinitable, Movable):
    """The fill of a staging directory."""

    def fill(self, stage: String) raises CallerError:
        """Writes the version into the real path `stage` (mode 0700, empty); refuses with the caller's error."""
        ...


@fieldwise_init
struct FillOrder(Copyable, Movable):
    """What a filled stage is for."""

    var service: ServiceName
    var version: Version
    var package_digest: Sha256Hex
    """The digest the seal records as `package_digest`."""


@fieldwise_init
struct Filled(Copyable, Equatable, Movable):
    """A version directory published from a filled stage, or found sealed for the same digest."""

    var dir: String
    """The real path of `packages/<service>/<version>`."""
    var fresh: Bool
    """`False` when the version was on the host already, sealed for the same digest."""

    def __eq__(self, other: Self) -> Bool:
        return self.dir == other.dir and self.fresh == other.fresh

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct FillError(Copyable, Equatable, Movable, Writable):
    """Why there is no version directory."""

    comptime UNPACK: Int = 0
    """The core's own failure (`unpack`)."""
    comptime FILL: Int = 1
    """The caller's fill, or its check of a version already there, refused (`caller`)."""
    var kind: Int
    var unpack: UnpackError
    var caller: CallerError

    def __init__(out self, kind: Int, unpack: UnpackError, caller: CallerError):
        self.kind = kind
        self.unpack = unpack.copy()
        self.caller = caller.copy()

    @staticmethod
    def of_unpack(unpack: UnpackError) -> Self:
        return Self(Self.UNPACK, unpack, CallerError(String()))

    @staticmethod
    def of_caller(caller: CallerError) -> Self:
        return Self(Self.FILL, UnpackError.io(String(), IoError.other(String())), caller)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.unpack == other.unpack and self.caller == other.caller

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNPACK:
            writer.write(self.unpack)
        else:
            writer.write(self.caller)


def stage_filled[
    F: PackageFs, S: SameCheck, T: FillTree
](order: FillOrder, fs: F, same: S, fill: T) raises FillError -> Filled:
    """Publishes `<service>/<version>` from a stage the caller fills, through `fs`.

    In order: the version-name check, the service directory, its lock and its orphans. When the version is on the host, its seal
    must be there, must be for `order.package_digest`, and the tree must have the seal's digest (`UnpackError.ARTIFACT_CHANGED`
    otherwise); then `same` is called with the real path of the version (its error is `FillError.FILL`, and nothing is changed),
    the directory is made 0700 if an earlier release left it open (0555), and the result is `fresh: False`. Otherwise a staging
    directory is made and `fill` is called with its real path (mode 0700, empty); its error is `FillError.FILL`. The filled tree
    is made durable (every regular file and directory synced, links neither followed nor synced), its tree digest is read, and
    the seal and the tree are published (see `hostkeeper_install.version`). On any error after the stage was made, the staging
    directory, the temporary seal and a seal without its version are removed.
    """
    var service = order.service.as_str()
    var version = order.version.as_str()
    var layout = Layout.package(fs.real_path(service))
    try:
        check_name(layout, version)
    except e:
        raise FillError.of_unpack(e)
    var guard: ServiceLock
    try:
        guard = begin(service, fs)
    except e:
        raise FillError.of_unpack(e)
    var filled = Filled(String(), False)
    try:
        filled = _locked(order, layout, fs, same, fill)
    except e:
        _ = guard^
        raise e^
    _ = guard^
    return filled^


def _locked[
    F: PackageFs, S: SameCheck, T: FillTree
](order: FillOrder, layout: Layout, fs: F, same: S, fill: T) raises FillError -> Filled:
    """`stage_filled` from the lookup of the version, under the service's lock."""
    var service = order.service.as_str()
    var version = order.version.as_str()
    var dir = layout.version_path(version)
    var found: Optional[Seal]
    try:
        found = sealed(layout, service, version, order.package_digest, fs)
    except e:
        raise FillError.of_unpack(e)
    if found:
        try:
            same.check(dir)
        except e:
            raise FillError.of_caller(e)
        try:
            settle_if_open(fs, service, version, dir)
        except e:
            raise FillError.of_unpack(e)
        return Filled(dir^, False)
    var stage: String
    try:
        stage = fs.create_stage(service)
    except e:
        raise FillError.of_unpack(UnpackError.of_io("cannot create the staging directory", e))
    try:
        _fill_and_publish(order, fs, fill, stage)
    except e:
        clean_up(fs, service, version, stage)
        raise e^
    return Filled(dir^, True)


def _fill_and_publish[
    F: PackageFs, T: FillTree
](order: FillOrder, fs: F, fill: T, stage: String) raises FillError:
    """The fill, the durability of what it wrote, the seal and the publish, of the stage `stage`."""
    var real = fs.real_path(stage)
    try:
        fill.fill(real)
    except e:
        raise FillError.of_caller(e)
    var durable = "cannot make the filled tree durable"
    try:
        _sync_tree(real)
        fs.sync_dir(stage)
    except e:
        raise FillError.of_unpack(UnpackError.of_io(durable, e))
    var digest: String
    try:
        digest = read_tree(real).digest.copy()
    except e:
        if e.kind == ArtifactError.IO:
            raise FillError.of_unpack(UnpackError.of_io("cannot read the filled tree", e.io))
        raise FillError.of_unpack(UnpackError.io("cannot read the filled tree", IoError.other(String(e))))
    var service = order.service.as_str()
    try:
        var seal = make_seal(digest, order.package_digest)
        publish(fs, service, stage, order.version.as_str(), seal)
    except e:
        raise FillError.of_unpack(e)


def _sync_tree(dir: String) raises IoError:
    """Syncs every regular file and every directory at and below `dir`, contents first. Links are not followed and not synced;
    nor is anything that is neither a file nor a directory."""
    for entry in list_entries(dir):
        var path = join(dir, entry.path)
        if entry.stat.kind == FileKind.DIRECTORY:
            _sync_tree(path)
        elif entry.stat.kind == FileKind.REGULAR:
            fsync_path(path)
    fsync_path(dir)
