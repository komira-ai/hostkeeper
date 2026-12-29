# =============================================================================
# repository_policy.mojo -- the policy file hostkeeper holds in place while the package manager runs a package's maintainer
# scripts (packages-native.md section 10.2).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/policy.rs. `usr/sbin/policy-rc.d` under the host's root answers 101
# ("action not allowed") to every `invoke-rc.d` and `deb-systemd-invoke` call, so a script that starts or stops a unit
# through them (as debhelper's do) does nothing; hostkeeper does that itself, in the order of the update. A script that calls
# `systemctl` itself is not held back.
#
# A `Guard` writes the file before a run and takes it away when it is destroyed (`_ = hold^` ends it, as `drop(guard)` does in Rust).
# A file already there that is not byte-equal to `TEXT` is an operator's own: it is left as it is, the host's own policy
# applies, and nothing is removed afterwards. A file byte-equal to `TEXT` is one an earlier run left (it was killed): it is
# reused and removed at the end. `clear_stale` takes such a file away.
# =============================================================================

from libc.at_calls import OpenFlags
from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError

from hostkeeper_install._sys import chmod_fd, join, lstat, mkdir_p, open_path, read_file, unlink, write_fd

comptime POLICY_RC_D = "usr/sbin/policy-rc.d"
"""The policy file's path, relative to the host's root."""

comptime TEXT = "#!/bin/sh\n# Written by hostkeeper while it runs the package manager; removed when it ends.\nexit 101\n"
"""The policy file's text."""


def _is_ours(path: String) raises IoError -> Optional[Bool]:
    """Whether the entry at `path` is a regular file of exactly `TEXT`; `None`: nothing there."""
    var found = lstat(path)
    if not found:
        return None
    if found.value().kind == FileKind.REGULAR:
        var bytes = read_file(path)
        var wanted = String(TEXT)
        var want = wanted.as_bytes()
        var same = len(bytes) == len(want)
        if same:
            for i in range(len(bytes)):
                if bytes[i] != want[i]:
                    same = False
                    break
        return Optional[Bool](same)
    return Optional[Bool](False)


struct Guard(Movable):
    """The policy file in place; destroying it takes the file away if it is hostkeeper's."""

    var _path: String
    var _ours: Bool

    def __init__(out self, path: String, ours: Bool):
        self._path = path.copy()
        self._ours = ours

    @staticmethod
    def hold(root: String) raises IoError -> Guard:
        """Puts the policy file in place under `root`, unless an operator's own is there."""
        var path = join(root, POLICY_RC_D)
        var found = _is_ours(path)
        if found:
            return Guard(path, found.value())
        var cut = path.rfind("/").or_else(-1)
        if cut > 0:
            mkdir_p(String(path[byte=:cut]))
        var file = open_path(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, 0o755)
        write_fd(file, TEXT.as_bytes(), path)
        chmod_fd(file, 0o755)
        return Guard(path, True)

    def __deinit__(deinit self):
        """Removed only while it is still ours: a package the run installed may have put its own policy file there, which
        stays. A file that cannot be removed is found again by `clear_stale` at the next start."""
        if self._ours:
            try:
                var still = _is_ours(self._path)
                if still:
                    if still.value():
                        unlink(self._path)
            except:
                pass


def clear_stale(root: String) raises IoError -> Bool:
    """Removes the policy file under `root` if it is byte-equal to `TEXT`, and nothing else; answers whether it removed
    one."""
    var path = join(root, POLICY_RC_D)
    var found = _is_ours(path)
    if found:
        if found.value():
            unlink(path)
            return True
    return False
