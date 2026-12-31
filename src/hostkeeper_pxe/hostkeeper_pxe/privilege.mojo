# =============================================================================
# privilege.mojo -- the privilege drop of `pxe serve` (docs/design/network-install.md, section 3, "Where it runs, and as
# whom"). The port of crates/hostkeeper-pxe/src/privilege.rs: it starts as root only to bind its ports, then becomes the
# unprivileged user `--user-id` and `--group-id` name before it reads the token file (opened before the drop and kept as a
# descriptor) or parses a packet.
#
# The drop sets the thread's supplementary groups (to the one group, when the thread is root), then its real, effective and
# saved group, then its real, effective and saved user, and then checks the result: the thread is that user and group, and
# taking root back is refused. Linux keeps credentials per thread and a thread inherits them from the one that makes it, so
# the drop is made on the one thread there is, before any other is made.
#
# The ids are numbers, not names: a name would need the account database.
#
# Deviation from the Rust: komira's `libc` has `geteuid` and `getegid` and no `getuid` and `getgid`, so the check after the
# drop reads the effective ids; the real and saved ids were set to the same value by the same calls, and the refusal to
# take root back is what proves the saved id.
# =============================================================================

from libc.process_calls import getegid, geteuid, setgid, setgroups, setuid

from hostkeeper_steps._sys import IoError


struct DropTo(Copyable, Equatable, Movable, Writable):
    """The user and group to drop to."""

    var uid: UInt32
    """`--user-id`."""
    var gid: UInt32
    """`--group-id`."""

    def __init__(out self, uid: UInt32, gid: UInt32):
        self.uid = uid
        self.gid = gid

    def __eq__(self, other: Self) -> Bool:
        return self.uid == other.uid and self.gid == other.gid

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("DropTo { uid: ", self.uid, ", gid: ", self.gid, " }")


struct PrivilegeError(Copyable, Equatable, Movable, Writable):
    """Why the drop failed. Nothing is served after it."""

    comptime ROOT: Int = 0
    """`--user-id 0` or `--group-id 0`: root is not a user to drop to."""
    comptime SET: Int = 1
    """A system call refused."""
    comptime NOT_DROPPED: Int = 2
    """The thread is not the user and group it dropped to."""
    comptime REGAINED: Int = 3
    """Root could be taken back."""
    var kind: Int
    var what: String
    """For `SET`: what was set: the groups, the group or the user."""
    var id: UInt32
    """For `SET`: the id it was set to; for `REGAINED`: the user dropped to."""
    var errno: String
    """For `SET`: what the system answered."""
    var uid: UInt32
    """For `NOT_DROPPED`: the user the process is."""
    var gid: UInt32
    """For `NOT_DROPPED`: the group the process is."""
    var want_uid: UInt32
    var want_gid: UInt32

    def __init__(
        out self,
        kind: Int,
        what: String,
        id: UInt32,
        errno: String,
        uid: UInt32,
        gid: UInt32,
        want_uid: UInt32,
        want_gid: UInt32,
    ):
        self.kind = kind
        self.what = what.copy()
        self.id = id
        self.errno = errno.copy()
        self.uid = uid
        self.gid = gid
        self.want_uid = want_uid
        self.want_gid = want_gid

    @staticmethod
    def root() -> Self:
        return Self(Self.ROOT, String(), 0, String(), 0, 0, 0, 0)

    @staticmethod
    def set(what: String, id: UInt32, errno: String) -> Self:
        return Self(Self.SET, what, id, errno, 0, 0, 0, 0)

    @staticmethod
    def not_dropped(uid: UInt32, gid: UInt32, want_uid: UInt32, want_gid: UInt32) -> Self:
        return Self(Self.NOT_DROPPED, String(), 0, String(), uid, gid, want_uid, want_gid)

    @staticmethod
    def regained(uid: UInt32) -> Self:
        return Self(Self.REGAINED, String(), uid, String(), 0, 0, 0, 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.what == other.what
            and self.id == other.id
            and self.errno == other.errno
            and self.uid == other.uid
            and self.gid == other.gid
            and self.want_uid == other.want_uid
            and self.want_gid == other.want_gid
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ROOT:
            writer.write("--user-id and --group-id must name an unprivileged user and group, not root (0)")
        elif self.kind == Self.SET:
            writer.write("cannot set the ", self.what, " to ", self.id, ": ", self.errno)
        elif self.kind == Self.NOT_DROPPED:
            writer.write(
                "after the drop the process is uid ", self.uid, " gid ", self.gid, ", not uid ", self.want_uid,
                " gid ", self.want_gid,
            )
        else:
            writer.write("after the drop to uid ", self.id, " the process could become root again")


def _refused(what: String, id: UInt32, code: Int32) -> PrivilegeError:
    return PrivilegeError.set(what, id, String(IoError.os(Int(code))))


def drop_to(to: DropTo) raises PrivilegeError:
    """Drops the calling thread to `to`, as the header says. Raises `PrivilegeError`: `to` is root, a call refused, or the
    result is not the drop asked for."""
    if to.uid == 0 or to.gid == 0:
        raise PrivilegeError.root()
    # Only root may set the supplementary groups; an unprivileged start has nothing to drop there, and cannot change them,
    # so its refusal there is no error.
    var root = geteuid() == 0
    var groups = List[UInt32]()
    groups.append(to.gid)
    try:
        setgroups(Span(groups))
    except e:
        if root:
            raise _refused("groups", to.gid, e.code)
    try:
        setgid(to.gid)
    except e:
        raise _refused("group", to.gid, e.code)
    try:
        setuid(to.uid)
    except e:
        raise _refused("user", to.uid, e.code)
    var uid = geteuid()
    var gid = getegid()
    if uid != to.uid or gid != to.gid:
        raise PrivilegeError.not_dropped(uid, gid, to.uid, to.gid)
    var regained = True
    try:
        setuid(0)
    except:
        regained = False
    if regained:
        raise PrivilegeError.regained(to.uid)
