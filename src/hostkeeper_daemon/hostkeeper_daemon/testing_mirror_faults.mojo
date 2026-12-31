# =============================================================================
# testing_mirror_faults.mojo -- a coordinator that, after it has answered one request, does something to the disk the mirror is
# filling: the faults a scripted answer cannot make.
# =============================================================================
#
# A harness with no Rust counterpart: the Rust mirror tests make a disk fail with a read-only directory or a file in a directory's
# place; the faults of the steps in between (a file that cannot be read back, a directory that cannot be made, a file that cannot
# be synced, a staged directory that is gone before the swap) need the disk to change while the mirror works, and the only code
# that runs then is the coordinator's `get`.
#
# `Tamper` is a `Fetch` over a `testing_mirror_push.Origin`: it answers as the origin does, and once it has answered the request
# of the path `on` it does one `Tamper.PLANT`, `Tamper.SWAP_FOR_DIRECTORY`, `Tamper.CLOSE` or `Tamper.REMOVE`.
#
# Deviations: `Tamper.CLOSE` finds the file the mirror is writing by the links of `/proc/self/fd`, which is Linux only (the
# daemon's tests run on Linux; the Mac is step H29). A failure of the act is the coordinator's `GetError.link()`.
# =============================================================================

from libc.owned_fd import OwnedFd

from hostkeeper_steps._sys import list_names, mkdir, mkdir_p, readlink, remove_tree, rename, write_private

from hostkeeper_daemon.fetch_seam import Answer, Bound, ByteSink, Fetch, GetError
from hostkeeper_daemon.testing_mirror_push import Origin


struct Tamper(Fetch, Copyable, Movable):
    """The origin `inner`, and one act on the disk after it has answered the request of `on`."""

    comptime PLANT: Int = 0
    """A file holding `x` is made at `target`, the directories above it made first."""
    comptime SWAP_FOR_DIRECTORY: Int = 1
    """The file at `target` is moved aside (to `target` and `.moved`) and a directory is made in its place."""
    comptime CLOSE: Int = 2
    """The file the process holds open whose path ends with `target` is closed behind the mirror's back."""
    comptime REMOVE: Int = 3
    """What is at `target` is removed, with everything below it."""

    var inner: Origin
    var on: String
    var kind: Int
    var target: String

    def __init__(out self, inner: Origin, on: String, kind: Int, target: String):
        self.inner = inner.copy()
        self.on = on.copy()
        self.kind = kind
        self.target = target.copy()

    def _act(self) raises:
        if self.kind == Self.PLANT:
            mkdir_p(String(self.target[byte = 0 : self.target.rfind("/").or_else(-1)]))
            write_private(self.target, "x".as_bytes())
        elif self.kind == Self.SWAP_FOR_DIRECTORY:
            rename(self.target, self.target + ".moved")
            mkdir(self.target)
        elif self.kind == Self.REMOVE:
            remove_tree(self.target)
        else:
            var fds = "/proc/self/fd"
            var found = False
            for name in list_names(fds):
                var linked = String()
                try:
                    linked = readlink(fds + "/" + name)
                except:
                    continue
                if linked.endswith(self.target):
                    var closer = OwnedFd(Int32(Int(name)))
                    _ = closer^
                    found = True
            if not found:
                raise Error("no open file ends with " + self.target)

    def get[S: ByteSink](self, path: String, bound: Bound, mut sink: S) raises GetError -> Answer:
        var answer = self.inner.get(path, bound, sink)
        if path == self.on:
            try:
                self._act()
            except e:
                raise GetError.link("the fault of the harness failed: " + String(e))
        return answer^
