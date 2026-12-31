# =============================================================================
# look_plist.mojo -- the plist port of a Mac's maintenance collectors: the dictionary at the top of a host's property list.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_plist.rs. The dictionary at the top of a property list, XML or binary, read
# from a host's file: an Xcode's `Contents/version.plist`, the files of `/Library/Managed Preferences` and the software-update
# declarations' state are read through it, so each collector's own logic is about keys and values alone.
#
# A file that is not there is none, never an error: the caller says what its absence means. A file that is there and cannot be
# read, is larger than `MAX_PLIST_BYTES`, is not a property list, or is one whose top is not a dictionary, is an error naming the
# host's path and never holding a byte of the file: such a file is reported unreadable, never read as one with no keys.
#
# Deviations from the Rust:
#   * The values are komira's `plist.PlistValue`, not the `plist` crate's `Dictionary`/`Value`; `dict_get` and `is_on` are the
#     two operations the collectors make of one (`Dictionary::get`, and the rule of `maintenance_mdm::is_on`, kept here with the
#     value they judge).
#   * A path that is a directory is read as `Is a directory (os error 21)`, as the Rust read of an opened directory fails: the
#     descriptor's `fstat` says so before a read, since komira's read text for it is not Rust's.
#   * The io error texts are `IoError`'s; a property list komira refuses is `<path> is not a property list` whatever the refusal.
#
# Not ported: nothing of the file.
# =============================================================================

from libc.at_calls import OpenFlags
from libc.path_calls import FileKind
from plist import PlistKind, PlistValue, read_plist

from hostkeeper_install._sys import fstat_fd, open_path, read_up_to
from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_maintenance.collect_root import HostRoot

comptime MAX_PLIST_BYTES: Int = 1024 * 1024
"""The largest property list read."""


trait Plists(Copyable, Deinitable, Movable):
    """Where a collector reads property lists."""

    def dictionary(self, path: String) raises String -> Optional[PlistValue]:
        """The dictionary at the top of the host's property list `path`, or none when there is no file there; why a file that is
        there gives no dictionary, naming the host's path."""
        ...


struct HostPlists(Plists, Copyable, Movable):
    """The property lists of the files under a `HostRoot`."""

    var root: HostRoot

    def __init__(out self, var root: HostRoot):
        self.root = root^

    def dictionary(self, path: String) raises String -> Optional[PlistValue]:
        var bytes = List[UInt8]()
        try:
            var fd = open_path(self.root.path(path), OpenFlags.READ_ONLY)
            if fstat_fd(fd).kind == FileKind.DIRECTORY:
                raise IoError.os(21)
            bytes = read_up_to(fd, UInt64(MAX_PLIST_BYTES + 1))
        except e:
            if e.kind == IoError.NOT_FOUND:
                return None
            raise path + " could not be read: " + e.message
        if len(bytes) > MAX_PLIST_BYTES:
            raise path + " is larger than " + String(MAX_PLIST_BYTES) + " bytes"
        var value = PlistValue(PlistKind.DICTIONARY)
        try:
            value = read_plist(Span(bytes))
        except:
            raise path + " is not a property list"
        if value.kind() != PlistKind.DICTIONARY:
            raise path + " is not a dictionary"
        return Optional[PlistValue](value^)


def dict_get(dictionary: PlistValue, key: String) -> Optional[PlistValue]:
    """The value of `key` in `dictionary`, or none when it holds no such key."""
    if not dictionary.has(key):
        return None
    try:
        return Optional[PlistValue](dictionary.get(key).copy())
    except:
        return None


def is_on(value: PlistValue) -> Bool:
    """Whether a key holding `value` is on: a boolean when true, an integer when not 0, any other value whenever the key is
    there."""
    var kind = value.kind()
    if kind == PlistKind.BOOLEAN:
        return value == PlistValue(boolean=True)
    if kind == PlistKind.INTEGER:
        return value != PlistValue(integer=0)
    return True


def keys_of(dictionary: PlistValue) -> List[String]:
    """The keys of `dictionary`, in order; none for a value that is not a dictionary."""
    try:
        return dictionary.keys()
    except:
        return List[String]()


def element_of(array: PlistValue, index: Int) -> Optional[PlistValue]:
    """Element `index` of `array`, or none when it is not an array or holds no such element."""
    try:
        return Optional[PlistValue](array.at(index).copy())
    except:
        return None


def string_of(dictionary: PlistValue, key: String) -> Optional[String]:
    """The string `dictionary` holds at `key`, or none when it holds none there or holds another kind of value."""
    var value = dict_get(dictionary, key)
    if not value or value.value().kind() != PlistKind.STRING:
        return None
    try:
        return Optional[String](value.value().as_string())
    except:
        return None
