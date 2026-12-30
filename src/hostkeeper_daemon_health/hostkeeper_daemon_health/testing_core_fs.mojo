# =============================================================================
# testing_core_fs.mojo -- a statvfs the tests of the filesystems say what it reads.
# =============================================================================
#
# Test support, not in the Rust: the `fake` closure of crates/hostkeeper-daemon/tests/filesystems.rs as a `StatVfs`.
# =============================================================================

from hostkeeper_steps._sys import join

from hostkeeper_daemon_health.filesystems import StatVfs, Usage


struct FakeStat(StatVfs, Copyable, Movable):
    """A `StatVfs` that knows the mount points it was given, each under the host's root, and nothing else."""

    var paths: List[String]
    """The paths it knows."""
    var usages: List[Usage]
    """What it says of each."""

    def __init__(out self):
        self.paths = List[String]()
        self.usages = List[Usage]()

    def know(mut self, root: String, mount: String, usage: Usage):
        """Teaches it the usage of the mount point `mount` of the host rooted at `root`."""
        var relative = String(mount.removeprefix("/"))
        self.paths.append(join(root, relative))
        self.usages.append(usage)

    def usage_of(self, path: String) -> Optional[Usage]:
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return Optional[Usage](self.usages[i])
        return None


def rw(size: UInt64, available: UInt64) -> Usage:
    """A read-write filesystem of `size` bytes with `available` of them free."""
    return Usage(size, available, False)
