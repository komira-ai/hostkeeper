# =============================================================================
# macos_ports.mojo -- the host's ports the steps of the `macos-pkg` installer run over (the tools, the file system, the records,
# the lock and the signers), and the helpers every step shares: a tool run as `io_error`, the receipt of an order's identifier,
# the receipts that list a file.
# =============================================================================
#
# The port of the struct `MacosPkg` and its private methods `run`, `receipt` and `owners` of crates/hostkeeper-install/src/
# macos_pkg/mod.rs, with `arg` and `io`.
#
# Deviations from the Rust: the struct holds its ports by value (the tools and the records are handles whose copies share
# what they keep) and the steps are free functions over it, in `macos_stage`, `macos_activate`, `macos_remove` and
# `macos_drift` (Mojo cannot split a struct's methods across files, and a module cannot import the module that imports it);
# `MacosInstaller` of `macos_pkg` is the struct with the Rust's methods; a deadline is whole seconds.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_steps._sys import IoError

from hostkeeper_install._text import trim, utf8_lossy
from hostkeeper_install.host import Host, Meta
from hostkeeper_install.lock import InstallerLock
from hostkeeper_install.macos_order import Order
from hostkeeper_install.macos_receipt import (
    NO_RECEIPT,
    Receipt,
    file_info_args,
    parse_file_info,
    parse_pkg_info,
    pkg_info_args,
)
from hostkeeper_install.macos_record import PkgRecord, PkgRecords
from hostkeeper_install.macos_signers import Signers
from hostkeeper_install.outcome import Failure, Reason
from hostkeeper_install.tools import Tool, ToolOutput, Tools


struct MacosPorts[T: Tools, R: PkgRecords](Copyable, Movable):
    """The installer's ports: the host's tools, file system, records, lock and signers."""

    var tools: Self.T
    var host: Host
    var records: Self.R
    var lock: InstallerLock
    var signers: Signers

    def __init__(out self, var tools: Self.T, var host: Host, var records: Self.R, var lock: InstallerLock, var signers: Signers):
        self.tools = tools^
        self.host = host^
        self.records = records^
        self.lock = lock^
        self.signers = signers^


def stderr_text(output: ToolOutput) -> String:
    """The tool's standard error as text, not UTF-8 bytes replaced."""
    return utf8_lossy(Span(output.stderr))


def stdout_text(output: ToolOutput) -> String:
    """The tool's standard output as text, not UTF-8 bytes replaced."""
    return utf8_lossy(Span(output.stdout))


def code_debug(code: Optional[Int]) -> String:
    """The Rust `Debug` text of an exit code: `Some(1)`, `None`."""
    if code:
        return "Some(" + String(code.value()) + ")"
    return "None"


def io_failure(what: String, e: IoError) -> Failure:
    """An I/O error of `what` as `io_error`."""
    return Failure(Reason.IO_ERROR, what + ": " + String(e))


def run[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], tool: Tool, args: List[String], deadline: UInt64) raises Failure -> ToolOutput:
    """Runs `tool` with `args`, at most `deadline` seconds; a tool that cannot be run is `io_error`."""
    try:
        return ports.tools.run(tool, args, deadline)
    except e:
        raise Failure(Reason.IO_ERROR, tool.path() + ": " + String(e))


def receipt[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], order: Order, deadline: UInt64) raises Failure -> Optional[Receipt]:
    """The receipt of the order's identifier, `None` when macOS has none."""
    var out = run(ports, Tool.PKGUTIL, pkg_info_args(order.identifier), deadline)
    if not out.code or out.code.value() != 0:
        var said = stderr_text(out) + stdout_text(out)
        if said.find(NO_RECEIPT).or_else(-1) >= 0:
            return None
        raise Failure(
            Reason.IO_ERROR,
            "pkgutil --pkg-info-plist exited " + code_debug(out.code) + ": " + trim(said),
        )
    try:
        return Optional[Receipt](parse_pkg_info(Span(out.stdout)))
    except e:
        raise Failure(Reason.IO_ERROR, "pkgutil --pkg-info-plist " + String(e))


def owners[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], path: String, deadline: UInt64) raises Failure -> List[String]:
    """The identifiers of the receipts that list the file at the logical `path`."""
    var out = run(ports, Tool.PKGUTIL, file_info_args(path), deadline)
    if not out.code or out.code.value() != 0:
        raise Failure(
            Reason.IO_ERROR,
            "pkgutil --file-info-plist " + path + " exited " + code_debug(out.code),
        )
    try:
        return parse_file_info(Span(out.stdout))
    except e:
        raise Failure(Reason.IO_ERROR, "pkgutil --file-info-plist " + String(e))


def host_meta[T: Tools, R: PkgRecords](ports: MacosPorts[T, R], path: String) raises Failure -> Optional[Meta]:
    """The metadata of `path` on the host, a link not followed; an error is `io_error` naming the path."""
    try:
        return ports.host.meta(path)
    except e:
        raise io_failure(path, e)


def host_through_link[T: Tools, R: PkgRecords](ports: MacosPorts[T, R], path: String) raises Failure -> Bool:
    """Whether a directory above `path` on the host is a link or no directory."""
    try:
        return ports.host.through_link(path)
    except e:
        raise io_failure(path, e)


def host_delete_file[T: Tools, R: PkgRecords](ports: MacosPorts[T, R], path: String) raises Failure:
    """Deletes the file or link at `path` on the host; nothing there, or a directory, is left."""
    try:
        _ = ports.host.delete_file(path)
    except e:
        raise io_failure(path, e)


def host_delete_empty_dir[T: Tools, R: PkgRecords](ports: MacosPorts[T, R], path: String) raises Failure -> Bool:
    """Deletes the directory at `path` on the host when it is empty."""
    try:
        return ports.host.delete_empty_dir(path)
    except e:
        raise io_failure(path, e)


def load_record[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], service: ServiceName) raises Failure -> Optional[PkgRecord]:
    """`service`'s record; a store that fails is `io_error`."""
    try:
        return ports.records.load(service)
    except e:
        raise Failure(Reason.IO_ERROR, String(e))


def save_record[
    T: Tools, R: PkgRecords
](ports: MacosPorts[T, R], order: Order, record: PkgRecord) raises Failure:
    """Saves `record` as the order's service's; a store that fails is `io_error`."""
    try:
        ports.records.save(order.service, record)
    except e:
        raise Failure(Reason.IO_ERROR, String(e))
