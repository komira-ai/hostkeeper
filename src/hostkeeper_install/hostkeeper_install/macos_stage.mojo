# =============================================================================
# macos_stage.mojo -- `stage` (packages-repositories.md section 4.7, steps 2 to 7): from the verified `.pkg` to a staging
# directory the core then walks, checks and seals:
#
#     <staging>/artifact               the verified .pkg, 0400, kept for rollback
#     <staging>/tree/                  the component's payload, standing for /
#     <staging>/macos-pkg/             0700
#     <staging>/macos-pkg/PackageInfo  the component's two files, as the expansion gave them, 0400
#     <staging>/macos-pkg/Bom
#     <staging>/macos-pkg/artifact.pkg the kept .pkg again (a hard link), the name installer takes
#
# Each file and directory `stage` makes is root's alone from its creation: a package may carry a secret (a file it installs
# 0600), and its `.pkg` is that file in a plain gzip. The payload keeps the modes its `Bom` gives it, which `macos_payload.check`
# compares; the version directory around it is 0700, so no other user reaches it either.
#
# The hook program the order names, if any, is checked in the payload (`program.check`).
#
# No package script runs at `stage` and no tool fetches (`installer` runs a package's scripts at `activate`, not here):
# `pkgutil` only reads the file, and `lsbom` the `Bom`. The signature is checked before anything is expanded.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/stage.rs.
#
# Deviations from the Rust: `stage` is a free function over `MacosPorts` (see `macos_ports`); the staging steps that raise
# `io_error` name what failed as the Rust does and add the system's text of the error.
# =============================================================================

from hostkeeper_steps._sys import IoError, copy_new_file, rename
from libc.path_calls import LinkAnswer, link_create_only

from hostkeeper_install._sys import chmod_path, join, mkdir_mode
from hostkeeper_config.names import ServiceName
from hostkeeper_install.host import WalkEntry, remove_tree, walk
from hostkeeper_install.macos_order import ARTIFACT, INSTALLER_PKG, META, TREE, Order
from hostkeeper_install.macos_payload import LSBOM_ARGS, check as check_payload, check_jobs, parse_bom
from hostkeeper_install.macos_ports import MacosPorts, code_debug, io_failure, run, stderr_text, stdout_text
from hostkeeper_install.macos_shape import Component, check as check_shape
from hostkeeper_install.macos_signature import check as check_signature
from hostkeeper_install.macos_record import PkgRecords
from hostkeeper_install.macos_tree import Tree
from hostkeeper_install._text import trim
from hostkeeper_install.outcome import Failure, Reason
from hostkeeper_install.program import check as check_program
from hostkeeper_install.tools import Tool, Tools, may_be_cut

comptime EXPANDED = "expanded"
"""The expansion's directory in the staging directory, removed once `stage` has taken from it."""
comptime _DIR_MODE: Int = 0o700
comptime _FILE_MODE: Int = 0o400


def stage[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], order: Order, artifact: String, staging: String) raises Failure:
    """Stages `order`'s verified package at `artifact` into `staging`, an empty directory of the version's. On a failure, what is
    in `staging` is the core's to remove."""
    var deadline = order.bounds.stage
    var holder: Optional[ServiceName]
    try:
        holder = ports.records.holder(order.identifier, order.service)
    except e:
        raise Failure(Reason.IO_ERROR, String(e))
    if holder:
        raise Failure(
            Reason.PACKAGE_CONFLICT,
            "the service " + String(holder.value()) + " records the package " + order.identifier,
        )
    var checked = run(ports, Tool.PKGUTIL, _args2("--check-signature", artifact), deadline)
    try:
        _ = check_signature(checked.code, stdout_text(checked), ports.signers)
    except e:
        raise Failure(Reason.SIGNATURE, String(e))

    var expanded = join(staging, EXPANDED)
    var args = List[String]()
    args.append("--expand-full")
    args.append(artifact)
    args.append(expanded)
    var out = run(ports, Tool.PKGUTIL, args, deadline)
    if not out.code or out.code.value() != 0:
        raise Failure(
            Reason.MANIFEST_INVALID,
            "pkgutil --expand-full exited " + code_debug(out.code) + ": " + trim(stderr_text(out)),
        )
    var component: Component
    try:
        component = check_shape(expanded, order.identifier, order.version.as_str())
    except e:
        raise Failure(Reason.MANIFEST_INVALID, String(e))

    var lsbom = LSBOM_ARGS()
    lsbom.append(component.bom())
    var listed = run(ports, Tool.LSBOM, lsbom, deadline)
    if not listed.code or listed.code.value() != 0 or may_be_cut(Span(listed.stdout)):
        raise Failure(
            Reason.MANIFEST_INVALID,
            "lsbom of the Bom exited " + code_debug(listed.code) + " or printed more than it may",
        )
    var bom: Tree
    try:
        bom = parse_bom(stdout_text(listed))
    except e:
        raise Failure(Reason.MANIFEST_INVALID, String(e))
    var walked: List[WalkEntry]
    try:
        walked = walk(component.payload(), ports.host.ids())
    except e:
        raise io_failure("the expanded payload", e)
    try:
        check_payload(bom, Tree.from_walk(walked^))
        check_jobs(component.payload(), bom, order.run)
    except e:
        raise Failure(Reason.MANIFEST_INVALID, String(e))
    if order.hook:
        try:
            _ = check_program(component.payload(), order.hook.value())
        except e:
            raise Failure(Reason.MANIFEST_INVALID, String(e))

    var meta = join(staging, META)
    try:
        if not mkdir_mode(meta, _DIR_MODE):
            raise IoError.other("File exists (os error 17)")
        chmod_path(meta, _DIR_MODE)
    except e:
        raise io_failure("the staging directory", e)
    var names: List[String] = ["PackageInfo", "Bom"]
    for name in names:
        try:
            copy_new_file(join(component.dir, name), join(meta, name), _FILE_MODE)
        except e:
            raise io_failure(name, e)
    try:
        rename(component.payload(), join(staging, TREE))
    except e:
        raise io_failure("the payload", e)
    var kept = join(staging, ARTIFACT)
    try:
        copy_new_file(artifact, kept, _FILE_MODE)
    except e:
        raise io_failure("the artifact", e)
    var linked: LinkAnswer
    try:
        linked = link_create_only(kept, join(meta, INSTALLER_PKG))
    except e:
        raise Failure(Reason.IO_ERROR, "the artifact's .pkg name: " + String(e))
    if linked == LinkAnswer.EXISTS:
        raise Failure(Reason.IO_ERROR, "the artifact's .pkg name: File exists (os error 17)")
    try:
        remove_tree(expanded)
    except e:
        raise io_failure("the expansion", e)


def _args2(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^
