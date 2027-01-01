# =============================================================================
# macos_remove.mojo -- `remove` and `retire` (packages-repositories.md section 4.7). `remove` takes the whole service off the
# host, on uninstall or when a first install fails: closed-world removal, as `dpkg --purge`. Every file and link (no
# directory) that the receipt or the `Bom` of a kept version lists is deleted whatever its content now, but one a receipt of
# another identifier also lists, and never through a link in a parent; then each directory hostkeeper's installs created, left
# empty, deepest first; then the receipt is forgotten. Files the receipt does not list (what the package's scripts made, the
# service's data) stay. `retire` deletes a version directory that is neither `current` nor `previous`, and never runs a tool.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/remove.rs.
#
# Deviations from the Rust: free functions over `MacosPorts`; the kept directories are a `List[String]`.
# =============================================================================

from hostkeeper_install._path import insert_sorted
from hostkeeper_install._sys import join
from hostkeeper_install._text import trim
from hostkeeper_install.host import Kind, remove_tree, walk
from hostkeeper_install.macos_activate import files_of
from hostkeeper_install.macos_order import TREE, Order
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
    stderr_text,
)
from hostkeeper_install.macos_receipt import files_args, forget_args, parse_files
from hostkeeper_install.macos_record import PkgRecords
from hostkeeper_install.macos_tree import Tree
from hostkeeper_install.outcome import Failure, Reason
from hostkeeper_install.tools import Tool, Tools, may_be_cut

from hostkeeper_install.lock import Held


def remove[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], order: Order, kept: List[String]) raises Failure:
    """Removes `order`'s service; `kept` are the version directories still on the host (`current` and `previous`). Run again,
    it finds nothing left to do."""
    var deadline = order.bounds.remove
    var ids = ports.host.ids()
    var paths = List[String]()
    for dir in kept:
        var tree: Tree
        try:
            tree = Tree.from_walk(walk(join(dir, TREE), ids))
        except e:
            raise io_failure("a kept tree", e)
        for path in files_of(tree):
            insert_sorted(paths, path)
    var held: Held
    try:
        held = ports.lock.hold()
    except e:
        raise io_failure("the installer lock", e)
    _removed(ports, order, paths, deadline)
    _ = held^


def _removed[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], order: Order, mut paths: List[String], deadline: UInt64) raises Failure:
    var found = receipt(ports, order, deadline)
    if found:
        var out = run(ports, Tool.PKGUTIL, files_args(order.identifier), deadline)
        if not out.code or out.code.value() != 0:
            raise Failure(Reason.IO_ERROR, "pkgutil --files exited " + code_debug(out.code))
        var files: List[String]
        try:
            files = parse_files(Span(out.stdout), may_be_cut(Span(out.stdout)))
        except e:
            raise Failure(Reason.IO_ERROR, "pkgutil --files " + String(e))
        for file in files:
            insert_sorted(paths, found.value().path_of(file))
    for path in paths:
        var meta = host_meta(ports, path)
        if not meta:
            continue
        if meta.value().kind == Kind.DIR or host_through_link(ports, path):
            continue
        var shared = False
        for owner in owners(ports, path, deadline):
            if owner != order.identifier:
                shared = True
        if not shared:
            host_delete_file(ports, path)
    var record = load_record(ports, order.service)
    if record:
        var at = len(record.value().created_dirs)
        while at > 0:
            at -= 1
            var dir = record.value().created_dirs[at].copy()
            if not host_through_link(ports, dir):
                _ = host_delete_empty_dir(ports, dir)
    if found:
        var out = run(ports, Tool.PKGUTIL, forget_args(order.identifier), deadline)
        if not out.code or out.code.value() != 0:
            raise Failure(
                Reason.IO_ERROR,
                "pkgutil --forget exited " + code_debug(out.code) + ": " + trim(stderr_text(out)),
            )


def retire(dir: String) raises Failure:
    """Deletes the version directory `dir` and its seal (`<dir>.seal` beside it). No tool runs."""
    try:
        remove_tree(dir)
    except e:
        raise io_failure("the version directory", e)
    try:
        remove_tree(dir + ".seal")
    except e:
        raise io_failure("the version's seal", e)
