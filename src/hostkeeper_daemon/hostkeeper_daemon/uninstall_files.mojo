# =============================================================================
# uninstall_files.mojo -- step 6 of an uninstall: the files of a service removed, in the order the design gives.
# =============================================================================
#
# The port of the file helpers of crates/hostkeeper-daemon/src/uninstall.rs (lines 461 to 531): the names in a directory, the
# removal of a tree, of a service's package directory and of its state directory, each through a `Fs`.
#
# Step 6 in the package directory of a service is `current`, `previous`, the seals, the version directories, what else is there,
# the directory itself, then an fsync of its parent. Step 6 in the state directory is everything in it, a held-halt file of no
# halt too (an uninstall of a halted service is refused at step 1), then the directory itself, then an fsync of its parent.
#
# Deviations from the Rust:
#   * An error is the `IoError` of `hostkeeper_placed` (the type the `Fs` port raises), not the one of `hostkeeper_steps`.
#   * `remove_tree` of the Rust is named `remove_placed_tree` (there is a `remove_tree` of the file layer that goes by another
#     name and works on real paths).
#   * The `&dyn Fs` is a type parameter `F: Fs`.
# =============================================================================

from hostkeeper_config.names import ServiceName, is_version
from hostkeeper_placed._sys import IoError
from hostkeeper_placed.fs import FileKind, Fs
from hostkeeper_steps.record import PARAMS_FILE, RECORD_FILE

from hostkeeper_daemon.installed import CURRENT, PREVIOUS


def names[F: Fs](fs: F, dir: String) raises IoError -> List[String]:
    """The names in `dir`, as the filesystem lists them (sorted); none when it is gone."""
    try:
        return fs.list(dir)
    except e:
        if e.kind == IoError.NOT_FOUND:
            return List[String]()
        raise e^


def remove_placed_tree[F: Fs](fs: F, path: String) raises IoError:
    """Removes what is at `path`, a directory with everything in it; nothing there is no error."""
    var kind = fs.kind(path)
    if not kind:
        return
    if kind.value() == FileKind.DIR:
        for name in names(fs, path):
            remove_placed_tree(fs, path + "/" + name)
        fs.remove_dir(path)
    else:
        fs.remove_file(path)


def remove_package[F: Fs](fs: F, packages: String, service: ServiceName) raises IoError:
    """Step 6 in the package directory of `service`: `current`, `previous`, the seals, the version directories, what else is
    there, the directory itself; then an fsync of its parent."""
    var dir = packages + "/" + service.as_str()
    remove_placed_tree(fs, dir + "/" + CURRENT)
    remove_placed_tree(fs, dir + "/" + PREVIOUS)
    var listed = names(fs, dir)
    for name in listed:
        if name.endswith(".seal"):
            remove_placed_tree(fs, dir + "/" + name)
    for name in listed:
        if is_version(name):
            remove_placed_tree(fs, dir + "/" + name)
    remove_placed_tree(fs, dir)
    sync_if_there(fs, packages)


def sync_if_there[F: Fs](fs: F, dir: String) raises IoError:
    """An fsync of the directory `dir`, when there is one."""
    if fs.kind(dir):
        fs.sync_dir(dir)


def remove_records[F: Fs](fs: F, state: String, service: ServiceName) raises IoError:
    """Step 6 in the state directory of `service`: everything in it, a held-halt file of no halt too (an uninstall of a halted
    service is refused at step 1), then the directory itself; then an fsync of its parent."""
    var dir = state + "/" + service.as_str()
    remove_placed_tree(fs, dir + "/" + RECORD_FILE)
    remove_placed_tree(fs, dir + "/" + PARAMS_FILE)
    for name in names(fs, dir):
        remove_placed_tree(fs, dir + "/" + name)
    var empty = len(names(fs, dir)) == 0
    var there = Bool(fs.kind(dir))
    if empty and there:
        fs.remove_dir(dir)
    sync_if_there(fs, state)
