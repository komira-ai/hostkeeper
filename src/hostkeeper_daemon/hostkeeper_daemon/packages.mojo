# =============================================================================
# packages.mojo -- the package port: what the daemon asks of whatever fetches the artifact of a `macos-pkg` entry.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/packages.rs. A `macos-pkg` entry carries no attestation: the `.pkg` is fetched by the
# entry's pin alone (`Packages.pinned`) from the host's stores, and the installer's `stage` checks the package's signature. The
# port answers with the staging file, or with one error of a closed set; the daemon reports the error as its token
# (`PackageError.refusal`). No other installer fetches through it: the package manager of a repository entry downloads for
# itself.
#
# Deviations from the Rust:
#   * `PackageError` is one struct with a `kind` and one constructor per variant; its `text` is the text of the variant (for
#     `REFUSED`, the Display of its `PackageRefusal`, `{detail} ({token})`).
#   * `Pinned` holds what keeps the file alive as the `TempFile` of `hostkeeper_package.stage` (a handle: the file is removed
#     when the last copy is dropped), where Rust holds a `Box<dyn Any + Send>`. Its field is `_path` because `path()` is the
#     method.
#   * `Packages` is a handle trait: its copies share what the source holds.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Class, Outcome
from hostkeeper_package.stage import TempFile
from hostkeeper_proto.release import Target

from hostkeeper_daemon.refusal import Refusal


struct PackageRefusal(Copyable, Equatable, Movable, Writable):
    """A refusal of the real package store: the token, the outcome and the class of the failure (`Deferred` with `Environment`
    when nothing changed on the host and the order may be tried again, `Failure` with `Release` when the package is bad) and a
    text for the log."""

    var refusal: Refusal
    var outcome: Outcome
    var class_: Class
    var detail: String

    def __init__(out self, refusal: Refusal, outcome: Outcome, class_: Class, detail: String):
        self.refusal = refusal
        self.outcome = outcome
        self.class_ = class_
        self.detail = detail.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.refusal == other.refusal
            and self.outcome == other.outcome
            and self.class_ == other.class_
            and self.detail == other.detail
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.detail, " (", self.refusal.token(), ")")


struct PackageError(Copyable, Equatable, Movable, Writable):
    """Why a package could not be had. Each carries a text for the log; the daemon reports the variant as its token
    (`refusal`) and writes no step record."""

    comptime NOT_FOUND: Int = 0
    """The store has no package of that service and version."""
    comptime DIGEST_MISMATCH: Int = 1
    """The package's bytes are not the digest the order names."""
    comptime NO_SPACE: Int = 2
    """The disk is full; nothing was staged."""
    comptime OTHER: Int = 3
    """Any other failure to fetch."""
    comptime REFUSED: Int = 4
    """A failure with its own token, outcome and class, as the real store reports them."""

    var kind: Int
    var text: String
    """The text of the variant; for `REFUSED` the Display of the refusal."""
    var refusal_: Optional[PackageRefusal]
    """`REFUSED` only."""

    def __init__(out self, kind: Int, text: String, var refusal_: Optional[PackageRefusal]):
        self.kind = kind
        self.text = text.copy()
        self.refusal_ = refusal_^

    @staticmethod
    def not_found(why: String) -> Self:
        """The store has no such package."""
        return Self(Self.NOT_FOUND, why, Optional[PackageRefusal]())

    @staticmethod
    def digest_mismatch(why: String) -> Self:
        """The package's bytes are not the digest the order names."""
        return Self(Self.DIGEST_MISMATCH, why, Optional[PackageRefusal]())

    @staticmethod
    def no_space(why: String) -> Self:
        """There is no space to stage the package."""
        return Self(Self.NO_SPACE, why, Optional[PackageRefusal]())

    @staticmethod
    def other(why: String) -> Self:
        """The package could not be had, for another reason."""
        return Self(Self.OTHER, why, Optional[PackageRefusal]())

    @staticmethod
    def refused(var r: PackageRefusal) -> Self:
        """A refusal of the real store, with its own token, outcome and class."""
        var text = String(r)
        return Self(Self.REFUSED, text, Optional[PackageRefusal](r^))

    def refusal(self) -> Refusal:
        """The token the daemon reports."""
        if self.kind == Self.NOT_FOUND:
            return Refusal.PACKAGE_NOT_FOUND
        if self.kind == Self.DIGEST_MISMATCH:
            return Refusal.DIGEST_MISMATCH
        if self.kind == Self.NO_SPACE:
            return Refusal.NO_SPACE
        if self.kind == Self.OTHER:
            return Refusal.PACKAGE_FAILED
        return self.refusal_.value().refusal

    def outcome(self) -> Outcome:
        """`Failure` for a package that is bad, `Deferred` for what the host must fix or wait out."""
        if self.kind == Self.NOT_FOUND or self.kind == Self.DIGEST_MISMATCH:
            return Outcome.FAILURE
        if self.kind == Self.NO_SPACE or self.kind == Self.OTHER:
            return Outcome.DEFERRED
        return self.refusal_.value().outcome

    def class_(self) -> Class:
        """Whom the error is blamed on: the package for one the store does not have or whose bytes are not the digest, the host
        for the rest."""
        if self.kind == Self.NOT_FOUND or self.kind == Self.DIGEST_MISMATCH:
            return Class.RELEASE
        if self.kind == Self.NO_SPACE or self.kind == Self.OTHER:
            return Class.ENVIRONMENT
        return self.refusal_.value().class_

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.text != other.text:
            return False
        if Bool(self.refusal_) != Bool(other.refusal_):
            return False
        if self.refusal_:
            return self.refusal_.value() == other.refusal_.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_FOUND:
            writer.write("the package is not in the store: ", self.text)
        elif self.kind == Self.DIGEST_MISMATCH:
            writer.write("the package is not the digest the order names: ", self.text)
        elif self.kind == Self.NO_SPACE:
            writer.write("there is no space to stage the package: ", self.text)
        elif self.kind == Self.OTHER:
            writer.write("the package could not be had: ", self.text)
        else:
            writer.write(self.text)


struct Pinned(Copyable, Movable):
    """The file of an entry's artifact fetched by its pin alone (`Packages.pinned`), whose size and SHA-256 are the entry's: what
    it holds (a staging file the store removes when the last copy of the handle is dropped) lives as long as it does."""

    var _path: String
    var held: Optional[TempFile]
    """What keeps the file: `None` for a file the fake source made and owns."""

    def __init__(out self, path: String):
        """The file at `path`, kept by nothing."""
        self._path = path.copy()
        self.held = None

    def __init__(out self, path: String, var held: TempFile):
        """The file at `path`, kept as long as `held` lives."""
        self._path = path.copy()
        self.held = Optional[TempFile](held^)

    def path(self) -> String:
        """The file."""
        return self._path.copy()


trait Packages(Copyable, Deinitable, Movable):
    """Fetches the artifact of an entry by its pin. A handle: copies share what the source holds."""

    def pinned(self, service: ServiceName, entry: Target) raises PackageError -> Pinned:
        """The artifact of `entry` for `service` fetched by its pin alone, with no attestation and nothing unpacked: the `.pkg` of
        a `macos-pkg` entry, which carries none (its pin and the package's signature, checked by the installer's `stage`, are the
        whole check)."""
        ...


struct NoPackages(Packages, Copyable, Movable):
    """The source of a host that fetches no package this way: every fetch is refused."""

    def __init__(out self):
        pass

    def pinned(self, service: ServiceName, entry: Target) raises PackageError -> Pinned:
        raise PackageError.other("no package source")
