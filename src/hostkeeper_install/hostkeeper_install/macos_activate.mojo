# =============================================================================
# macos_activate.mojo -- `activate` (packages-repositories.md section 4.7): makes a staged version the installed one, and is
# also how a rollback goes back (the `activate` of the kept previous version, whose `.pkg` the core re-hashed before the step;
# its signature is not checked again). It fetches nothing, and a crash inside it resumes by running it again: `installer`
# installs the same bytes again, and the deletions and the enablement find nothing left to do.
#
# The jobs: each label the order's `run` names is enabled, and each label the replaced version's `run` named that this one's
# does not, and whose plist this version no longer ships, is disabled: a job whose plist is still in the new tree is never
# disabled, whatever the two `run` lists say. A job the replaced version's payload shipped but its `run` never named
# (hostkeeper's own package, whose manifest names no `run`) is left as it was, enabled or disabled; `enable` is how a caller
# clears an override on such a job.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/activate.rs.
#
# Deviations from the Rust: `activate` and its helpers are free functions over `MacosPorts`; `Activated.drift`, an
# `Option<Option<String>>`, is `drifted` and `drift_version`; `Replaced` owns its directory and labels; the sets of paths are
# `List[String]` sorted by bytes (`insert_sorted`); an `Optional[(dir, tree)]` reference is `reference_dir` and
# `reference_tree` with `has_reference`.
# =============================================================================

from hostkeeper_launchd.label import Label

from hostkeeper_install._path import contains, insert_sorted
from hostkeeper_install._sys import join
from hostkeeper_install._text import ascii_lower, trim
from hostkeeper_install.host import GID_ADMIN, Kind, Meta, file_digest, link_target, parents, walk
from hostkeeper_install.macos_order import INSTALLER_PKG, META, TREE, Order
from hostkeeper_install.macos_payload import plist_path
from hostkeeper_install.macos_ports import (
    MacosPorts,
    code_debug,
    host_delete_empty_dir,
    host_delete_file,
    host_meta,
    host_through_link,
    io_failure,
    load_record,
    owners,
    receipt,
    run,
    save_record,
    stderr_text,
    stdout_text,
)
from hostkeeper_install.macos_receipt import Receipt, files_args, parse_files
from hostkeeper_install.macos_record import PkgRecord, PkgRecords
from hostkeeper_install.macos_tree import Tree, meta_debug
from hostkeeper_install.outcome import Failure, Reason
from hostkeeper_install.lock import Held
from hostkeeper_install.tools import Tool, ToolOutput, Tools, last_line, may_be_cut

from hostkeeper_steps._sys import IoError


def BUSY() -> List[String]:
    """What `installer` prints when macOS's installer is busy with another install, in any case: the order is deferred,
    `package_manager_busy`."""
    return ["already in progress", "installer is busy"]


struct Replaced(Copyable, Movable):
    """The version an `activate` replaces, or rolls back from."""

    var dir: String
    """The version directory `current` names when it is not the one activated."""
    var run: List[Label]
    """The `run` labels of that version's sealed manifest: the jobs it ran."""

    def __init__(out self, dir: String, var run: List[Label]):
        self.dir = dir.copy()
        self.run = run^


struct Activated(Copyable, Equatable, Movable):
    """What an `activate` that succeeded found and corrected."""

    var drifted: Bool
    """Whether what was installed was not what the record said (`drift_repaired`)."""
    var drift_version: Optional[String]
    """The version the receipt showed when `drifted`; `None` when there was no receipt."""

    def __init__(out self, drifted: Bool, var drift_version: Optional[String]):
        self.drifted = drifted
        self.drift_version = drift_version^

    @staticmethod
    def none() -> Self:
        return Self(False, Optional[String]())

    def __eq__(self, other: Self) -> Bool:
        if self.drifted != other.drifted:
            return False
        if Bool(self.drift_version) != Bool(other.drift_version):
            return False
        if self.drift_version and self.drift_version.value() != other.drift_version.value():
            return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _Drift(Copyable, Movable):
    var drifted: Bool
    var version: Optional[String]

    def __init__(out self, drifted: Bool, var version: Optional[String]):
        self.drifted = drifted
        self.version = version^


def files_of(tree: Tree) -> List[String]:
    """The logical paths of a tree's files and links, in byte order."""
    return tree.files()


def same(copy: String, installed: String, kind: Kind) raises IoError -> Bool:
    """Whether the installed entry at `installed` is the sealed `copy`: the same bytes for a file, the same target for a link."""
    if kind == Kind.LINK:
        var a = link_target(installed)
        var b = link_target(copy)
        if Bool(a) != Bool(b):
            return False
        if a and a.value() != b.value():
            return False
        return True
    var got = file_digest(installed)
    if not got:
        return False
    var want = file_digest(copy)
    return Bool(want) and want.value() == got.value()


def _below(tree_dir: String, path: String) -> String:
    return join(tree_dir, String(path[byte=1:]))


def activate[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], order: Order, dir: String, from_: Optional[Replaced]) raises Failure -> Activated:
    """Activates the version staged at `dir`. `from_` is the version `current` names when it is not `dir`: the version this
    one replaces, or rolls back from. `current` is switched only after `activate` returns, so an `activate` run again after a
    crash gets the same `from_`. The jobs the `run` of `from_` named and the order's `run` does not are disabled."""
    var deadline = order.bounds.activate
    var ids = ports.host.ids()
    var tree: Tree
    try:
        tree = Tree.from_walk(walk(join(dir, TREE), ids))
    except e:
        raise io_failure("the staged tree", e)
    var old_tree = Tree()
    if from_:
        try:
            old_tree = Tree.from_walk(walk(join(from_.value().dir, TREE), ids))
        except e:
            raise io_failure("the kept tree", e)
    var held: Held
    try:
        held = ports.lock.hold()
    except e:
        raise io_failure("the installer lock", e)
    var done = _locked(ports, order, dir, from_, tree, old_tree, deadline)
    _ = held^
    return done^


def _locked[
    T: Tools, R: PkgRecords
](
    ports: MacosPorts[T, R],
    order: Order,
    dir: String,
    from_: Optional[Replaced],
    tree: Tree,
    old_tree: Tree,
    deadline: UInt64,
) raises Failure -> Activated:
    var found = receipt(ports, order, deadline)
    var record = load_record(ports, order.service)
    var has_reference = False
    var reference_dir = String()
    var reference_tree = Tree()
    if from_:
        has_reference = True
        reference_dir = from_.value().dir.copy()
        reference_tree = old_tree.copy()
    elif record and record.value().version == order.version.as_str():
        has_reference = True
        reference_dir = dir.copy()
        reference_tree = tree.copy()
    var drift = _drift(ports, record, found, has_reference, reference_dir, reference_tree)
    # The files to delete once this version is installed: those of the version it replaces, and, when what is installed is not
    # what the record proves (drift, or an `activate` cut short after its `installer` ran), every file the receipt lists now.
    var cut_short = (
        Bool(record)
        and record.value().pending
        and Bool(found)
        and found.value().version != order.version.as_str()
    )
    var replaced = files_of(old_tree)
    if (drift.drifted or cut_short) and found:
        for path in _listed(ports, order, found.value(), deadline):
            insert_sorted(replaced, path)

    _check_parents(ports, tree)
    _check_owners(ports, order, tree, deadline)
    var pending = PkgRecord(order.identifier, order.version.as_str())
    if record:
        for created in record.value().created_dirs:
            pending.add_dir(created)
    for entry in tree.entries:
        var absent = not host_meta(ports, entry.path)
        if entry.meta.kind == Kind.DIR and absent:
            pending.add_dir(entry.path)
    pending.pending = True
    save_record(ports, order, pending)

    _install(ports, dir, deadline)
    _prove(ports, order, dir, tree, deadline)

    for path in replaced:
        if not tree.has(path):
            if not host_through_link(ports, path):
                host_delete_file(ports, path)
    var done = pending.copy()
    var at = len(pending.created_dirs)
    while at > 0:
        at -= 1
        var created = pending.created_dirs[at].copy()
        var gone = False
        if not tree.has(created):
            gone = host_delete_empty_dir(ports, created) or not host_meta(ports, created)
        if gone:
            done.remove_dir(created)
    var dropped = List[Label]()
    if from_:
        for label in from_.value().run:
            var shipped = tree.has(plist_path(label))
            var listed_already = False
            for one in dropped:
                if one == label:
                    listed_already = True
            if not order.runs(label) and not shipped and not listed_already:
                dropped.append(label.copy())
    for label in order.run:
        _launchctl(ports, "enable", label, deadline)
    for label in dropped:
        _launchctl(ports, "disable", label, deadline)
    done.pending = False
    save_record(ports, order, done)
    return Activated(drift.drifted, drift.version.copy())


def _drift[
    T: Tools, R: PkgRecords
](
    ports: MacosPorts[T, R],
    record: Optional[PkgRecord],
    found: Optional[Receipt],
    has_reference: Bool,
    reference_dir: String,
    reference_tree: Tree,
) raises Failure -> _Drift:
    """The drift the host shows against the record: a receipt at another version, a receipt with no record, a record with no
    receipt, or, at the recorded version, an installed file that differs from the recorded version's tree (the reference:
    the version `current` names, or the version being activated when the record names it). A pending record is an `activate`
    cut short, not drift."""
    var shown = Optional[String]()
    if found:
        shown = Optional[String](found.value().version.copy())
    if record and record.value().pending:
        return _Drift(False, Optional[String]())
    if not record and not found:
        return _Drift(False, Optional[String]())
    if not record or not found:
        return _Drift(True, shown^)
    if found.value().version != record.value().version:
        return _Drift(True, shown^)
    if has_reference and _differs(ports, join(reference_dir, TREE), reference_tree):
        return _Drift(True, shown^)
    return _Drift(False, Optional[String]())


def _differs[T: Tools, R: PkgRecords](ports: MacosPorts[T, R], tree_dir: String, tree: Tree) raises Failure -> Bool:
    """Whether an installed file or link differs from its copy in `tree_dir`."""
    for entry in tree.entries:
        if entry.meta.kind == Kind.DIR:
            continue
        var same_bytes: Bool
        try:
            same_bytes = same(_below(tree_dir, entry.path), ports.host.real(entry.path), entry.meta.kind)
        except e:
            raise io_failure(entry.path, e)
        if not same_bytes:
            return True
    return False


def _listed[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], order: Order, found: Receipt, deadline: UInt64) raises Failure -> List[String]:
    """The logical paths of the files the receipt lists."""
    var out = run(ports, Tool.PKGUTIL, files_args(order.identifier), deadline)
    if not out.code or out.code.value() != 0:
        raise Failure(Reason.IO_ERROR, "pkgutil --files exited " + code_debug(out.code))
    var files: List[String]
    try:
        files = parse_files(Span(out.stdout), may_be_cut(Span(out.stdout)))
    except e:
        raise Failure(Reason.IO_ERROR, "pkgutil --files " + String(e))
    var paths = List[String]()
    for file in files:
        insert_sorted(paths, found.path_of(file))
    return paths^


def _check_parents[T: Tools, R: PkgRecords](ports: MacosPorts[T, R], tree: Tree) raises Failure:
    """Each parent directory of a payload path that is on the host is a directory of root's that no other account can write
    but the group `admin` (`unsafe_directory`)."""
    var dirs = List[String]()
    for entry in tree.entries:
        for parent in parents(entry.path):
            insert_sorted(dirs, parent)
    for dir in dirs:
        var meta = host_meta(ports, dir)
        if not meta:
            continue
        var found = meta.value()
        var group_writes = found.mode & 0o020 != 0 and Int(found.gid) != GID_ADMIN
        if found.kind != Kind.DIR or found.uid != 0 or found.mode & 0o002 != 0 or group_writes:
            raise Failure(
                Reason.UNSAFE_DIRECTORY,
                dir + " is " + meta_debug(found) + ": not a directory only root (and admin) can write",
            )


def _check_owners[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], order: Order, tree: Tree, deadline: UInt64) raises Failure:
    """No payload file already on the host is listed by the receipt of another identifier (`package_conflict`); one no receipt
    lists is replaced, and is the package's from then."""
    for path in files_of(tree):
        if not host_meta(ports, path):
            continue
        for owner in owners(ports, path, deadline):
            if owner != order.identifier:
                raise Failure(Reason.PACKAGE_CONFLICT, path + " is a file of the package " + owner)


def _install[T: Tools, R: PkgRecords](ports: MacosPorts[T, R], dir: String, deadline: UInt64) raises Failure:
    """`installer -allowUntrusted -pkg <dir>/macos-pkg/artifact.pkg -target /`: the kept package under the name `installer`
    takes; hostkeeper made the trust decision at `stage`, and the bytes are the sealed ones."""
    var args = List[String]()
    args.append("-allowUntrusted")
    args.append("-pkg")
    args.append(join(join(dir, META), INSTALLER_PKG))
    args.append("-target")
    args.append("/")
    var out: ToolOutput
    try:
        out = ports.tools.run(Tool.INSTALLER, args, deadline)
    except e:
        raise Failure(Reason.INSTALLER_ERROR, Tool.INSTALLER.path() + ": " + String(e))
    if out.code and out.code.value() == 0:
        return
    var said = ascii_lower(stdout_text(out) + "\n" + stderr_text(out))
    var reason = Reason.INSTALLER_ERROR
    for busy in BUSY():
        if said.find(busy).or_else(-1) >= 0:
            reason = Reason.PACKAGE_MANAGER_BUSY
    raise Failure(reason, "installer exited " + code_debug(out.code) + ": " + last_line(out))


def _prove[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], order: Order, dir: String, tree: Tree, deadline: UInt64) raises Failure:
    """The receipt shows the order's version, and every payload file and link at its install path is its copy in `tree/`
    (`installer_error`)."""
    var seen = receipt(ports, order, deadline)
    var shown = Optional[String]()
    if seen:
        shown = Optional[String](seen.value().version.copy())
    if not shown or shown.value() != order.version.as_str():
        var text = String("None")
        if shown:
            text = 'Some("' + shown.value() + '")'
        raise Failure(
            Reason.INSTALLER_ERROR,
            "pkgutil shows " + text + " after installer, not " + order.version.as_str(),
        )
    if _differs(ports, join(dir, TREE), tree):
        raise Failure(Reason.INSTALLER_ERROR, "an installed file differs from its copy in tree/")


def enable[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], label: Label, deadline: UInt64) raises Failure:
    """`launchctl enable system/<label>`, at most `deadline`: clears a `disable` override on a job whose package's manifest
    does not name it in `run` (hostkeeper's own job), as a failing `launchctl` fails an `activate` (`installer_error`)."""
    _launchctl(ports, "enable", label, deadline)


def _launchctl[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], verb: String, label: Label, deadline: UInt64) raises Failure:
    var args = List[String]()
    args.append(verb)
    args.append("system/" + label.as_str())
    var out = run(ports, Tool.LAUNCHCTL, args, deadline)
    if out.code and out.code.value() == 0:
        return
    raise Failure(
        Reason.INSTALLER_ERROR,
        "launchctl "
        + verb
        + " system/"
        + label.as_str()
        + " exited "
        + code_debug(out.code)
        + ": "
        + trim(stderr_text(out)),
    )
