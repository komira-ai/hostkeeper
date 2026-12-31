# =============================================================================
# repository_push.mojo -- the repository sets the coordinator pushes (`repositories-v1`): written as the host's whole repository
# configuration and taken into use without a restart.
# =============================================================================
#
# The port of `RepositoryPush` of crates/hostkeeper-daemon/src/repository_push.rs (lines 190-438; `SharedRepositories`,
# `Managed`, `installers`, `Applied`, `clip`, `judge` and `verify` are `repository_shared`, the file helpers `repository_swap`).
# `RepositoryPush` is the `RepositorySink` the heartbeat loop gives a pushed set to. A Mac has no repository directory
# (`RepositoryPorts.managed` is none), so it has no `RepositoryPush`, announces no `repositories-v1` and writes nothing.
#
# **Applying a set.** The set is checked by the rules the coordinator checked it by and its digest is computed again
# (`judge`); the files it is written as are rendered for the live directory (`registry_files.render`). Then, holding the
# installer lock without waiting for it (a set that finds it held is tried again at the next heartbeat):
#
#   1. A live directory that holds exactly those file names with exactly those bytes, and that the loader takes, is adopted:
#      nothing is written. It is how the files the host's setup placed are taken over.
#   2. Otherwise the files are written (mode 0644, in a directory of mode 0755, owned by the daemon's owner) into a fresh
#      `STAGING` directory beside the live one and synced, the loader judges that directory as it will be seen at the live path,
#      and each entry is checked again against the keyring bytes the loader read (`verify`), so a keyring that is not the one that
#      was checked is refused. Then the staging directory takes the live one's place (`swap`), and the old one is removed.
#
# A set refused for its content leaves the live directory and the entries in use as they were, and the report says it as
# `refused`, with the set's generation and digest and the reason. A failure of the filesystem (or of the lock) is logged and not
# reported as a refusal: the coordinator sends the set again. An applied or adopted set is the one in force, and clears `refused`.
#
# Deviations from the Rust:
#   * `RepositoryPush` holds a copy of the `RepositoryPorts` (its entries are a shared handle, so a set applied here is seen by
#     the installer) and its state is plain fields: `RepositorySink.apply` takes `mut self`, so there is no `Mutex`.
#   * `RepositorySink.installers(base)` takes the announcement of the start as an argument, as the link seam's trait does; the
#     `base` given to the constructor is kept and not read.
#   * `apply_with` is the Rust one: it calls an edit with the staging directory once its files are written and before the loader
#     judges it (the tests use it); `apply_set` is `apply_with` of an edit that does nothing. An edit that raises is a failure of
#     the filesystem.
#   * `swap` is `repository_swap.swap`: where Rust exchanges the two directories in one `renameat2` step, the Mojo exchange is
#     two renames (no FFI here), so a window exists in which the live path is absent; see `repository_swap`.
# =============================================================================

from hostkeeper_install.announce import Announcement
from hostkeeper_install.repository_config import Loaded, Repositories, load_with_keyrings
from hostkeeper_install.repository_lock import Held
from hostkeeper_release.installer import Installer
from hostkeeper_release.registry_files import HostFile
from hostkeeper_steps._sys import IoError, chmod, join, list_names, mkdir, mkdir_p, read_file

from hostkeeper_daemon.alerts import Log
from hostkeeper_daemon.mirror_index import prune
from hostkeeper_daemon.link_seam import PushedSet, RepositoriesReport, RepositoryRefusal, RepositorySink
from hostkeeper_daemon.repository_ports import RepositoryPorts, beside, parent_path
from hostkeeper_daemon.repository_shared import (
    Applied,
    Managed,
    PUSH_DIR_MODE,
    PUSH_FILE_MODE,
    STAGING,
    clip,
    installers as shared_installers,
    judge,
    verify,
)
from hostkeeper_daemon.repository_swap import remove_path, swap, sync_dir, write_file


struct _Fault(Copyable, Movable, Writable):
    """What stopped a set short: a refusal for its content, or the filesystem."""

    comptime REFUSED: Int = 0
    comptime IO: Int = 1

    var kind: Int
    var text: String

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def refused(text: String) -> Self:
        return Self(Self.REFUSED, text)

    @staticmethod
    def io(error: IoError) -> Self:
        return Self(Self.IO, String(error))

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct _Put(Copyable, Movable):
    """The entries of the live directory once it holds a set's files, and whether it was written."""

    var repositories: Repositories
    var written: Bool

    def __init__(out self, var repositories: Repositories, written: Bool):
        self.repositories = repositories^
        self.written = written


struct _State(Copyable, Movable):
    """What the report says."""

    var generation: UInt64
    var digest: String
    var refused: Optional[RepositoryRefusal]

    def __init__(out self):
        self.generation = 0
        self.digest = String()
        self.refused = Optional[RepositoryRefusal]()

    def __init__(out self, generation: UInt64, digest: String, var refused: Optional[RepositoryRefusal]):
        self.generation = generation
        self.digest = digest.copy()
        self.refused = refused^


def _holds(names: List[String], name: String) -> Bool:
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


def _adoptable(live: String, files: List[HostFile], owner: UInt32) -> Optional[Loaded]:
    """What the loader takes of `live` when it holds exactly `files`, byte for byte; none when it holds anything else, or the
    loader refuses it."""
    var held = List[String]()
    try:
        held = list_names(live)
    except:
        return None
    var wanted = List[String]()
    for i in range(len(files)):
        wanted.append(files[i].name.copy())
    for i in range(len(wanted)):
        if not _holds(held, wanted[i]):
            return None
    for i in range(len(held)):
        if not _holds(wanted, held[i]):
            return None
    for i in range(len(files)):
        var bytes = List[UInt8]()
        try:
            bytes = read_file(join(live, files[i].name))
        except:
            return None
        if bytes != files[i].bytes:
            return None
    try:
        return Optional[Loaded](load_with_keyrings(live, live, owner))
    except:
        return None


def _no_edit(staged: String) raises:
    """The edit `apply_set` makes to the staging directory: none."""
    return


struct RepositoryPush[L: Log & Deinitable](RepositorySink, Movable):
    """The daemon's `RepositorySink`: writes the pushed sets into the live directory, and swaps the entries the repository
    installer reads."""

    var ports: RepositoryPorts
    var managed: Managed
    var base: Announcement
    """The installers decided at the start."""
    var log: Self.L
    var state: _State

    def __init__(out self, ports: RepositoryPorts, managed: Managed, base: Announcement, var log: Self.L):
        """The sink over `ports`, which holds the live directory `managed` names. `base` is what the daemon announced at its
        start."""
        self.ports = ports.copy()
        self.managed = managed.copy()
        self.base = base.copy()
        self.log = log^
        self.state = _State()

    @staticmethod
    def new(ports: RepositoryPorts, base: Announcement, var log: Self.L) -> Optional[Self]:
        """The sink over `ports`, which holds the live directory; none when the host has none (`ports.managed` is none: a
        Mac)."""
        if not ports.managed:
            return None
        return Optional[Self](Self(ports, ports.managed.value().copy(), base, log^))

    def apply_set(mut self, set: PushedSet) -> Applied:
        """Applies `set` and says how it ended."""
        return self.apply_with(set, _no_edit)

    def apply_with(mut self, set: PushedSet, edit: def(String) raises thin -> None) -> Applied:
        """`apply_set`, calling `edit` with the staging directory once its files are written and before the loader judges it."""
        var files = List[HostFile]()
        try:
            files = judge(set, self.managed.dir, self.ports.dirs.mirror)
        except reason:
            return Applied.refused(reason)
        var held = Optional[Held]()
        try:
            held = self.ports.lock.try_hold()
        except error:
            return Applied.failed("the installer lock: " + String(error))
        if not held:
            return Applied.busy()
        var applied = self._apply_held(set, files, edit)
        _ = held^
        return applied^

    def _apply_held(mut self, set: PushedSet, files: List[HostFile], edit: def(String) raises thin -> None) -> Applied:
        """`apply_set`, once the installer lock is held."""
        var put: _Put
        try:
            put = self._put(set, files, edit)
        except fault:
            if fault.kind == _Fault.REFUSED:
                return Applied.refused(fault.text)
            return Applied.failed(fault.text)
        self.ports.repositories.replace(put.repositories.copy())
        try:
            prune(self.ports.dirs.mirror, set.entries)
        except error:
            self.log.line("error: a mirror the set does not keep is not removed: " + String(error))
        if put.written:
            return Applied.written()
        return Applied.adopted()

    def _verified(self, set: PushedSet, loaded: Loaded, live: String) raises _Fault:
        """Checks each entry of `set` again against the keyring bytes the loader read of its file."""
        try:
            verify(set.entries, loaded, live)
        except text:
            raise _Fault.refused(text)

    def _put(self, set: PushedSet, files: List[HostFile], edit: def(String) raises thin -> None) raises _Fault -> _Put:
        """The entries of the live directory once it holds `files`, and whether it was written."""
        var live = self.managed.dir.copy()
        var owner = self.managed.owner_uid
        var adopted = _adoptable(live, files, owner)
        if adopted:
            var taken = adopted.take()
            self._verified(set, taken, live)
            return _Put(taken.repositories.copy(), False)
        var parent = parent_path(live)
        var staged = beside(parent, STAGING)
        try:
            if parent.byte_length() > 0:
                mkdir_p(parent)
            # What cannot be removed is the error of the make that follows.
            try:
                remove_path(staged)
            except:
                pass
            mkdir(staged)
            chmod(staged, PUSH_DIR_MODE)
            for i in range(len(files)):
                write_file(join(staged, files[i].name), Span(files[i].bytes), PUSH_FILE_MODE)
            sync_dir(staged)
        except error:
            raise _Fault.io(error)
        try:
            edit(staged)
        except error:
            raise _Fault(_Fault.IO, String(error))
        var loaded: Loaded
        try:
            loaded = load_with_keyrings(staged, live, owner)
        except refused:
            raise _Fault.refused(String(refused))
        self._verified(set, loaded, live)
        try:
            swap(staged, live)
        except error:
            raise _Fault.io(error)
        return _Put(loaded.repositories.copy(), True)

    def report(self) -> RepositoriesReport:
        """What the heartbeat says of the sets: the generation and digest in force, and the refusal of the last set refused
        since."""
        return RepositoriesReport(self.state.generation, self.state.digest, self.state.refused.copy())

    def apply(mut self, set: PushedSet):
        """Applies `set`, says how it ended in the log, and keeps what the report says."""
        var applied = self.apply_set(set)
        var named = "repositories generation " + String(set.generation)
        if applied.kind == Applied.ADOPTED or applied.kind == Applied.WRITTEN:
            var what = "written and in force"
            if applied.kind == Applied.ADOPTED:
                what = "the files already in place are in force"
            self.log.line(named + ": " + what)
            self.state = _State(set.generation, set.digest, Optional[RepositoryRefusal]())
        elif applied.kind == Applied.REFUSED:
            self.log.line("error: " + named + " is refused: " + applied.text)
            self.state.refused = Optional[RepositoryRefusal](
                RepositoryRefusal(set.generation, set.digest, clip(applied.text))
            )
        elif applied.kind == Applied.BUSY:
            self.log.line(named + ": the installer lock is held; it is tried again at the next heartbeat")
        else:
            self.log.line("error: " + named + " is not written: " + applied.text)

    def installers(self, base: Announcement) -> List[Installer]:
        """The installers the daemon announces now: those decided at its start (`base`), and the host's native one once it has
        an entry in use."""
        return shared_installers(base, self.ports.repositories, self.ports.managed)
