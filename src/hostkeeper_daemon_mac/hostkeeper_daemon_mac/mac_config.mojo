# =============================================================================
# mac_config.mojo -- the daemon config a Mac's managed preferences make, written once.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac_config.rs. On a Mac an MDM profile's managed preferences of the domain
# `dev.hostkeeper.config` are a property list at a managed path. At the daemon's start `mac_config` makes the config file from it,
# but only when the file is absent: a file that is there as a regular file is kept as it is (a reinstall never changes a Mac's trust
# root), and anything else there is refused and left. The managed file is read as a file `trusted_uid` owns that only it can write;
# the text it renders to must make a daemon config (`DaemonConfig.parse`) before a byte is written, and the file is written with
# `mac_write.write_new`, so a daemon that starts twice at once writes it once.
#
# The kind of host is the caller's: the daemon's `mac_start` calls this on a Mac only (the Rust checked `PlatformKind` here).
#
# Deviations from the Rust:
#   * `MacConfigError` is one struct with a kind; each case's text is the Rust's, but the reason a file is refused (`TrustError`),
#     a text is not a property list and a config is not a daemon config is komira's and hostkeeper_config's own words.
#   * The `between` hook is `mac_write.Between`.
# Not ported: nothing.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from libc.sys_error import Errno
from libc.trusted_open import TrustRefusal, TrustRule, open_trusted

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_install._sys import lstat, read_up_to

from hostkeeper_daemon_mac.mac_render import RenderError, render
from hostkeeper_daemon_mac.mac_write import Between, Configured, NoBetween, write_new

comptime HEADER = "# Written by hostkeeper mac-config from the managed preferences of dev.hostkeeper.config.\n"
"""The first line of the config file, which says where it came from."""

comptime MAX_MANAGED_BYTES: UInt64 = 1024 * 1024
"""The most a managed file may hold: the Rust read to the end; a property list of a config is far below this."""


struct MacConfigError(Copyable, Equatable, Movable, Writable):
    """Why the config file was not made."""

    comptime NEITHER: Int = 0
    """Neither a managed config nor a config is there; `path` is the managed one, `other` the config."""
    comptime NOT_A_FILE: Int = 1
    """`path` is there but is not a regular file."""
    comptime REFUSED: Int = 2
    """The managed config `path` was refused as a trusted file; `what` is why."""
    comptime RENDER: Int = 3
    """The managed config is not a property list, or holds what a TOML file cannot; `what` is the end of the sentence."""
    comptime INVALID: Int = 4
    """The managed config does not make a daemon config; `what` is why."""
    comptime IO: Int = 5
    """`path` could not be written; `what` is why."""

    var kind: Int
    var path: String
    var other: String
    var what: String

    def __init__(out self, kind: Int, path: String, other: String = "", what: String = ""):
        self.kind = kind
        self.path = path.copy()
        self.other = other.copy()
        self.what = what.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind and self.path == other.path and self.other == other.other and self.what == other.what
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NEITHER:
            writer.write("neither a managed config (", self.path, ") nor a config (", self.other, ") is there")
        elif self.kind == Self.NOT_A_FILE:
            writer.write(self.path, " is there but is not a regular file; it is not replaced")
        elif self.kind == Self.REFUSED:
            writer.write("the managed config ", self.path, " is refused: ", self.what)
        elif self.kind == Self.RENDER:
            writer.write("the managed config", self.what)
        elif self.kind == Self.INVALID:
            writer.write("the managed config does not make a daemon config: ", self.what)
        else:
            writer.write(self.path, ": ", self.what)


comptime NOTHING = 0
comptime A_FILE = 1
comptime NOT_A_FILE = 2


def existing(config: String) -> Int:
    """What is at `config`: `NOTHING`, `A_FILE` for a regular file, `NOT_A_FILE` for anything else (a link included)."""
    try:
        var found = lstat(config)
        if not found:
            return NOTHING
        if found.value().kind == FileKind.REGULAR:
            return A_FILE
        return NOT_A_FILE
    except:
        return NOTHING


def read_managed(path: String, trusted_uid: UInt32) raises TrustedReadError -> List[UInt8]:
    """The bytes of the managed file `path`, a regular file `trusted_uid` owns that no one else can write."""
    var fd: OwnedFd
    try:
        fd = open_trusted(path, TrustRule(owner=trusted_uid, forbidden=0o022))
    except e:
        var missing = e.refusal == TrustRefusal.SYSTEM and e.system and e.system.value().errno == Errno.ENOENT
        raise TrustedReadError(missing, String(e))
    try:
        return read_up_to(fd, MAX_MANAGED_BYTES)
    except e:
        raise TrustedReadError(False, String(e))


struct TrustedReadError(Copyable, Movable):
    """A managed file that could not be read: whether it is missing, and why."""

    var missing: Bool
    var why: String

    def __init__(out self, missing: Bool, why: String):
        self.missing = missing
        self.why = why.copy()


def mac_config[
    B: Between
](managed: String, config: String, trusted_uid: UInt32, between: B) raises MacConfigError -> Configured:
    """Makes the daemon config `config` from the managed preferences `managed` unless a regular file is there; `Configured.KEPT`
    when it was there or appeared meanwhile."""
    var there = existing(config)
    if there == A_FILE:
        return Configured.KEPT
    if there == NOT_A_FILE:
        raise MacConfigError(MacConfigError.NOT_A_FILE, config)
    var bytes: List[UInt8]
    try:
        bytes = read_managed(managed, trusted_uid)
    except e:
        if e.missing:
            raise MacConfigError(MacConfigError.NEITHER, managed, config)
        raise MacConfigError(MacConfigError.REFUSED, managed, what=e.why)
    var text: String
    try:
        text = render(bytes)
    except e:
        raise MacConfigError(MacConfigError.RENDER, managed, what=_render_words(managed, e))
    try:
        _ = DaemonConfig.parse(text)
    except e:
        raise MacConfigError(MacConfigError.INVALID, managed, what=String(e))
    var written: Configured
    try:
        written = write_new(config, HEADER + text, between)
    except e:
        raise MacConfigError(MacConfigError.IO, config, what=String(e))
    if written == Configured.WRITTEN:
        return Configured.WRITTEN
    if existing(config) == NOT_A_FILE:
        raise MacConfigError(MacConfigError.NOT_A_FILE, config)
    return Configured.KEPT


def _render_words(path: String, error: RenderError) -> String:
    """What follows "the managed config" in the text of a render refusal."""
    if error.kind == RenderError.NOT_PLIST:
        return " " + path + " is not a property list: " + error.what
    if error.kind == RenderError.NOT_DICTIONARY:
        return " " + path + " is not a dictionary at its top level"
    if error.kind == RenderError.UNSUPPORTED:
        return "'s " + error.key + " is " + error.what + ", which the daemon config cannot hold"
    return "'s " + error.key + " does not fit a signed 64-bit integer"


def at_start(managed: String, config: String, trusted_uid: UInt32) raises MacConfigError:
    """The Mac's boot step: `mac_config`, its result dropped."""
    _ = mac_config(managed, config, trusted_uid, NoBetween())
