# =============================================================================
# mac_files.mojo -- the stores file and the signers file a Mac's managed preferences make.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac_files.rs. The managed preferences of `dev.hostkeeper.stores` become the stores file
# (`hostkeeper_package.stores`) and those of `dev.hostkeeper.macos-pkg` the signers file of the macOS installer
# (`hostkeeper_install.macos_signers`). Unlike the config, each is written again at every start: a managed file that is not there
# changes nothing (`Rendered.ABSENT`), one that is must be a file `trusted_uid` owns that only it can write, must render to TOML that
# the file's own parser accepts, and the file made of the header and the TOML must fit the file's cap; then `mac_write.replace`
# makes the target (mode 0644, untouched when it is that already).
#
# Deviations from the Rust:
#   * `MacFilesError` is one struct with a kind; the reasons a file is refused, a text is not TOML of the right shape and a stores
#     or signers file is not valid are the words of komira's trusted open and of the parsers of hostkeeper_package and
#     hostkeeper_install.
# Not ported: nothing.
# =============================================================================

from hostkeeper_install.macos_signers import MAX_SIGNERS_BYTES
from hostkeeper_install.macos_signers import parse as parse_signers
from hostkeeper_package.stores import MAX_STORES_BYTES
from hostkeeper_package.stores import parse as parse_stores

from hostkeeper_daemon_mac.mac_config import read_managed
from hostkeeper_daemon_mac.mac_render import RenderError, render
from hostkeeper_daemon_mac.mac_write import Rendered, ReplaceError, replace

comptime STORES_DOMAIN = "dev.hostkeeper.stores"
comptime MACOS_PKG_DOMAIN = "dev.hostkeeper.macos-pkg"
comptime TEMPORARY = "hostkeeper-mac-files"


struct MacFilesError(Copyable, Equatable, Movable, Writable):
    """Why a file was not made from managed preferences."""

    comptime REFUSED: Int = 0
    comptime RENDER: Int = 1
    comptime STORES: Int = 2
    comptime SIGNERS: Int = 3
    comptime TOO_LARGE: Int = 4
    comptime NOT_A_FILE: Int = 5
    comptime IO: Int = 6

    var kind: Int
    var domain: String
    var path: String
    var what: String
    """Why: the source's words, or for `TOO_LARGE` the size."""
    var cap: UInt64

    def __init__(out self, kind: Int, domain: String, path: String, what: String = "", cap: UInt64 = 0):
        self.kind = kind
        self.domain = domain.copy()
        self.path = path.copy()
        self.what = what.copy()
        self.cap = cap

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.domain == other.domain
            and self.path == other.path
            and self.what == other.what
            and self.cap == other.cap
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.REFUSED or self.kind == Self.RENDER:
            writer.write("the managed preferences ", self.path, " of ", self.domain, " are refused: ", self.what)
        elif self.kind == Self.STORES:
            writer.write(
                "the managed preferences ", self.path, " of dev.hostkeeper.stores do not make a stores file: ", self.what
            )
        elif self.kind == Self.SIGNERS:
            writer.write(
                "the managed preferences ",
                self.path,
                " of dev.hostkeeper.macos-pkg do not make a signers file: ",
                self.what,
            )
        elif self.kind == Self.TOO_LARGE:
            writer.write(
                "the managed preferences ",
                self.path,
                " of ",
                self.domain,
                " render to ",
                self.what,
                " bytes, over the ",
                self.cap,
                " its file may hold",
            )
        elif self.kind == Self.NOT_A_FILE:
            writer.write(self.path, " is there but is not a regular file; it is not replaced")
        else:
            writer.write(self.path, ": ", self.what)


def _render_to(
    managed: String, target: String, trusted_uid: UInt32, domain: String, cap: UInt64, is_stores: Bool
) raises MacFilesError -> Rendered:
    """The managed preferences `managed` of `domain` as the file `target`, which holds at most `cap` bytes."""
    if not _is_there(managed):
        return Rendered.ABSENT
    var bytes: List[UInt8]
    try:
        bytes = read_managed(managed, trusted_uid)
    except e:
        raise MacFilesError(MacFilesError.REFUSED, domain, managed, e.why)
    var text: String
    try:
        text = render(bytes)
    except e:
        raise MacFilesError(MacFilesError.RENDER, domain, managed, String(e))
    if is_stores:
        try:
            _ = parse_stores(List[UInt8](text.as_bytes()), trusted_uid)
        except e:
            raise MacFilesError(MacFilesError.STORES, domain, managed, String(e))
    else:
        try:
            _ = parse_signers(text.as_bytes())
        except e:
            raise MacFilesError(MacFilesError.SIGNERS, domain, managed, String(e))
    var file = "# Written by hostkeeper from the managed preferences of " + domain + ".\n" + text
    if UInt64(file.byte_length()) > cap:
        raise MacFilesError(MacFilesError.TOO_LARGE, domain, managed, String(file.byte_length()), cap)
    try:
        return replace(target, file.as_bytes(), trusted_uid, TEMPORARY)
    except e:
        if e.not_a_file:
            raise MacFilesError(MacFilesError.NOT_A_FILE, domain, target)
        raise MacFilesError(MacFilesError.IO, domain, target, String(e))


def _is_there(path: String) -> Bool:
    """Whether anything is at `path`, a link or a file that cannot be read included; an error other than absence counts as there."""
    from hostkeeper_install._sys import lstat

    try:
        return Bool(lstat(path))
    except:
        return True


def stores(managed: String, target: String, trusted_uid: UInt32) raises MacFilesError -> Rendered:
    """The stores file `target` from the managed preferences of `dev.hostkeeper.stores`."""
    return _render_to(managed, target, trusted_uid, STORES_DOMAIN, MAX_STORES_BYTES, True)


def macos_pkg(managed: String, target: String, trusted_uid: UInt32) raises MacFilesError -> Rendered:
    """The signers file `target` from the managed preferences of `dev.hostkeeper.macos-pkg`."""
    return _render_to(managed, target, trusted_uid, MACOS_PKG_DOMAIN, MAX_SIGNERS_BYTES, False)
