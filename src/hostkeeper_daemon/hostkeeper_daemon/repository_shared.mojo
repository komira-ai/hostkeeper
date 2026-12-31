# =============================================================================
# repository_shared.mojo -- the shared types of the repository sets the coordinator pushes.
# =============================================================================
#
# The port of the types and the free functions of crates/hostkeeper-daemon/src/repository_push.rs that do not apply a set
# (lines 1-190 and 320-390): `SharedRepositories`, `Managed`, `installers`, `Applied`, `clip`, `judge`, `adoptable` and
# `verify`. `RepositoryPush` (`repository_push`) applies a set with them, and `RepositoryPorts` (`repository_ports`) holds a
# `SharedRepositories` and a `Managed`, so this module names neither (it sits below both).
#
# `SharedRepositories` is the entries the repository installer reads: each step of the installer takes a snapshot of it, and a
# set that was applied replaces it whole.
#
# Deviations from the Rust:
#   * `SharedRepositories` is a handle over an `ArcPointer` cell guarded by komira's `SpinMutex` (the Rust `Arc<RwLock<Arc<..>>>`);
#     `snapshot` is a copy of the value, so a later `replace` does not change it. A `SpinMutex` does not poison.
#   * `installers` takes the two fields of `RepositoryPorts` it reads (`repositories`, `managed`), not the ports.
#   * `judge` takes the live and mirror directories the files are rendered for, and answers the files; `verify` answers the
#     refusal text (the Rust `Fault::Refused`); both raise a `String`. The Rust `adoptable` is public here, since `RepositoryPush`
#     is a separate module.
#   * `Applied` is a struct with a kind and its text, with a constructor per variant.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_config import debug_str
from hostkeeper_install.announce import Announcement
from hostkeeper_install.repository_config import Loaded, Repositories, load_with_keyrings
from hostkeeper_proto.release import Repository as RepositoryEntry
from hostkeeper_release.installer import Installer
from hostkeeper_release.registry import check_repository_set, keyring_file
from hostkeeper_release.registry_files import HostFile, render, repositories_digest
from hostkeeper_steps._sys import join, list_names, read_file

from hostkeeper_daemon.link_seam import MAX_REFUSAL_REASON, PushedSet

comptime STAGING = ".repositories.next"
"""The directory a set is staged in, beside the live directory."""
comptime PUSH_FILE_MODE: Int = 0o644
"""The mode of a staged file: what apt, which runs as another user, needs to read a keyring."""
comptime PUSH_DIR_MODE: Int = 0o755
"""The mode of the staged directory."""


struct _Cell(Movable):
    """What `SharedRepositories` shares: the entries and the lock that guards them."""

    var mutex: SpinMutex
    var value: Repositories

    def __init__(out self, var value: Repositories):
        self.mutex = SpinMutex()
        self.value = value^


struct SharedRepositories(Copyable, Movable):
    """The entries the repository installer reads, replaced whole by an applied set. Copies share one value."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self):
        """The handle over no entry."""
        self._cell = ArcPointer[_Cell](_Cell(Repositories()))

    def __init__(out self, var initial: Repositories):
        """The handle over `initial`."""
        self._cell = ArcPointer[_Cell](_Cell(initial^))

    def snapshot(self) -> Repositories:
        """The entries now: the value a step works with from start to end, whatever is applied meanwhile."""
        self._cell[].mutex.lock()
        var copy = self._cell[].value.copy()
        self._cell[].mutex.unlock()
        return copy^

    def replace(self, var next: Repositories):
        """Makes `next` the entries from now on."""
        self._cell[].mutex.lock()
        self._cell[].value = next^
        self._cell[].mutex.unlock()


struct Managed(Copyable, Equatable, Movable):
    """What makes a host's repository directory the coordinator's to write."""

    var dir: String
    """The live directory (`/etc/hostkeeper/repositories`)."""
    var owner_uid: UInt32
    """The owner every file and the directory must have: the daemon's (root on a host)."""
    var native: Optional[Installer]
    """The native installer the host could run were it given an entry, as decided at the start (`repositories.capable`);
    announced once the entries in use are not none."""

    def __init__(out self, dir: String, owner_uid: UInt32, native: Optional[Installer]):
        self.dir = dir.copy()
        self.owner_uid = owner_uid
        self.native = native.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.dir == other.dir and self.owner_uid == other.owner_uid and self.native == other.native

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def installers(
    base: Announcement, repositories: SharedRepositories, managed: Optional[Managed]
) -> List[Installer]:
    """The installers the daemon announces now: those decided at its start (`base`), and the host's native one once it has an
    entry in use, which a set applied since the start may have given it."""
    var out = base.installers.copy()
    if not managed:
        return out^
    var native = managed.value().native.copy()
    if not native:
        return out^
    for installer in out:
        if installer == native.value():
            return out^
    if not repositories.snapshot().is_empty():
        out.append(native.value())
    return out^


struct Applied(Copyable, Equatable, Movable, Writable):
    """How applying a set ended."""

    comptime ADOPTED: Int = 0
    """The live directory already held the set's files: nothing was written."""
    comptime WRITTEN: Int = 1
    """The set's files replaced the live directory."""
    comptime REFUSED: Int = 2
    """The set is refused for its content, for the reason in `text`."""
    comptime BUSY: Int = 3
    """The installer lock was held: nothing was done."""
    comptime FAILED: Int = 4
    """The filesystem failed (`text`): nothing was recorded, and the live directory is as it was or holds the whole new set."""
    var kind: Int
    var text: String

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def adopted() -> Self:
        return Self(Self.ADOPTED, String())

    @staticmethod
    def written() -> Self:
        return Self(Self.WRITTEN, String())

    @staticmethod
    def refused(reason: String) -> Self:
        return Self(Self.REFUSED, reason)

    @staticmethod
    def busy() -> Self:
        return Self(Self.BUSY, String())

    @staticmethod
    def failed(error: String) -> Self:
        return Self(Self.FAILED, error)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Adopted`, `Refused("...")`, ..."""
        if self.kind == Self.ADOPTED:
            writer.write("Adopted")
        elif self.kind == Self.WRITTEN:
            writer.write("Written")
        elif self.kind == Self.REFUSED:
            writer.write("Refused(", debug_str(self.text), ")")
        elif self.kind == Self.BUSY:
            writer.write("Busy")
        else:
            writer.write("Failed(", debug_str(self.text), ")")


def clip(reason: String) -> String:
    """`reason` cut at a character boundary to `MAX_REFUSAL_REASON` bytes."""
    var bytes = reason.as_bytes()
    var end = len(bytes)
    if end > MAX_REFUSAL_REASON:
        end = MAX_REFUSAL_REASON
    # A byte of the form 10xxxxxx continues a character: the cut is not before one.
    while end > 0 and end < len(bytes) and (bytes[end] & 0xC0) == 0x80:
        end -= 1
    return String(unsafe_from_utf8=Span(bytes)[0:end])


def judge(set: PushedSet, live: String, mirror: String) raises String -> List[HostFile]:
    """The files of `set` as written for the directory `live`, when the set passes the coordinator's rules and its digest is the
    one of its entries; else why not."""
    if len(set.entries) == 0:
        raise String("the set holds no repository")
    try:
        check_repository_set(set.entries)
    except e:
        raise String(e)
    var found = repositories_digest(set.entries)
    if found != set.digest:
        raise "the set's digest " + debug_str(set.digest) + " is not " + found + ", the digest of its entries"
    return render(set.entries, live, mirror)


def adoptable(live: String, files: List[HostFile], owner: UInt32) -> Optional[Loaded]:
    """What the loader takes of `live` when it holds exactly `files`, byte for byte; none when it holds anything else, or the
    loader refuses it."""
    var held: List[String]
    try:
        held = list_names(live)
    except:
        return None
    if len(held) != len(files):
        return None
    for file in files:
        var present = False
        for name in held:
            if name == file.name:
                present = True
                break
        if not present:
            return None
    for file in files:
        try:
            if read_file(join(live, file.name)) != file.bytes:
                return None
        except:
            return None
    try:
        return Optional[Loaded](load_with_keyrings(live, live, owner))
    except:
        return None


def verify(entries: List[RepositoryEntry], loaded: Loaded, live: String) raises String:
    """Checks each of `entries` again against the keyring bytes the loader read of its file, so a keyring that is not the one the
    rules judged is refused."""
    for entry in entries:
        var path = join(live, keyring_file(entry.name))
        var read = entry.copy()
        read.keyring = List[UInt8]()
        for keyring in loaded.keyrings:
            if keyring.path == path:
                read.keyring = keyring.bytes.copy()
                break
        var one = List[RepositoryEntry]()
        one.append(read^)
        try:
            check_repository_set(one)
        except e:
            raise "the keyring of " + debug_str(entry.name) + " as written is refused: " + String(e)
