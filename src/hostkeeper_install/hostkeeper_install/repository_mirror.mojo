# =============================================================================
# repository_mirror.mojo -- the mirror of a private repository (design: docs/design/hostgroups.md, 6.6).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/mirror.rs. The host reads such a repository from a local copy,
# `file:<mirror root>/<name>`, that the daemon fills from the coordinator. This package knows the copy only through the
# `Mirror` port; `stage` calls it before the package manager reads the index (`Mirror.index`) and before it downloads the
# package (`Mirror.pool`). The repository they are given is the entry apt reads, whose URI ends in the registry name of the
# private repository (`mirrored_name`); the entry's own name is its channel, `<registry name>-<suite>`.
#
# Deviations from the Rust: `MirrorError` is one struct with a kind that writes the message it was made with; `Mirror` is a
# trait of handles and a port is a type parameter; `mirrored_name` takes the mirror's root as a `String` and answers an
# `Optional[String]`.
# =============================================================================

from hostkeeper_release import mirror_uri

from hostkeeper_install.repository_config import Repository
from hostkeeper_install.repository_outcome import Failure, Reason


struct MirrorError(Copyable, Equatable, Movable, Writable):
    """Why the mirror could not be filled."""

    comptime NOT_PUBLISHED: Int = 0
    """The repository has not published what the host needs (the group's suite)."""
    comptime UNREACHABLE: Int = 1
    """The coordinator, or the origin behind it, could not be read, or what it gave is not what its index says."""
    comptime DIGEST: Int = 2
    """The package file is not the one the order pins."""
    comptime IO: Int = 3
    """The mirror's files could not be written."""
    var kind: Int
    """Which."""
    var message: String
    """What went wrong."""

    def __init__(out self, kind: Int, message: String):
        self.kind = kind
        self.message = message.copy()

    @staticmethod
    def not_published(message: String) -> Self:
        return Self(Self.NOT_PUBLISHED, message)

    @staticmethod
    def unreachable(message: String) -> Self:
        return Self(Self.UNREACHABLE, message)

    @staticmethod
    def digest(message: String) -> Self:
        return Self(Self.DIGEST, message)

    @staticmethod
    def io(message: String) -> Self:
        return Self(Self.IO, message)

    def failure(self) -> Failure:
        """The failure of the step that met it."""
        var reason = Reason.IO_ERROR
        if self.kind == Self.NOT_PUBLISHED:
            reason = Reason.NOT_IN_REPOSITORY
        elif self.kind == Self.UNREACHABLE:
            reason = Reason.FETCH_FAILED
        elif self.kind == Self.DIGEST:
            reason = Reason.STORE_DIGEST_MISMATCH
        return Failure(reason, "the mirror: " + self.message)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait Mirror(Copyable, Deinitable, Movable):
    """The local copy of the private repositories."""

    def index(self, repository: Repository, architecture: String) raises MirrorError:
        """Makes the copy of `repository` hold the index files of its suite for `architecture` that its `InRelease` lists,
        replacing what it held."""
        ...

    def pool(self, repository: Repository, filename: String, sha256: String, size: UInt64) raises MirrorError:
        """Makes the copy hold the package file `filename` (the index's `Filename`), whose size and SHA-256 are `size` and
        `sha256`."""
        ...


def mirrored_name(repository: Repository, root: String) -> Optional[String]:
    """The registry name of the private repository `repository` is read from, when its URI is a directory of the mirror under
    `root` (`mirror_uri`): the one path component after the root. The entry's own name is its channel,
    `<registry name>-<suite>`."""
    var prefix = mirror_uri(root, "")
    if not repository.uri.startswith(prefix):
        return None
    var name = String(repository.uri[byte = prefix.byte_length() :])
    if name.byte_length() == 0 or "/" in name:
        return None
    return Optional[String](name^)
