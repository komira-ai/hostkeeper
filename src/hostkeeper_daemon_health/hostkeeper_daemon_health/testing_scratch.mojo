# =============================================================================
# testing_scratch.mojo -- a scratch directory a test owns, removed when the test is done with it.
# =============================================================================
#
# The port of the `Scratch` of crates/hostkeeper-daemon/tests/support (a `TempDir` in Rust: made at `new`, removed on drop).
#
# Deviations from the Rust:
#   * The directory is `name` below komira's `runtime_paths.test_tmpdir()` (the directory private to the running test, never
#     a literal `/tmp`: rule T12), and what an earlier run left under that name is removed first (`hostkeeper_steps.fakes.scratch`).
#     So the names of two tests of one program differ; a test names its directory after itself.
#   * Mojo destroys a value after its last use, not at the end of its scope: the directory is removed after the last use of the
#     `Scratch`, which is the end of the test for a value the test keeps using (a path taken from it is a `String` copy and
#     outlives it, as long as the test does not touch the directory afterwards). A failure to remove is dropped.
# =============================================================================

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import IoError, join, remove_tree
from hostkeeper_steps.fakes import scratch


struct Scratch(Movable):
    """A scratch directory the test owns: empty at `new`, removed with everything below it when the `Scratch` is dropped."""

    var path: String
    """The directory."""

    def __init__(out self, var path: String):
        self.path = path^

    @staticmethod
    def new(name: String) raises IoError -> Self:
        """A new empty directory `name` below the test's temporary directory."""
        var base: String
        try:
            base = test_tmpdir()
        except e:
            raise IoError.own(IoError.OTHER, String(e))
        return Self(scratch(base, name))

    def join(self, name: String) -> String:
        """The path `name` below the directory."""
        return join(self.path, name)

    def __deinit__(deinit self):
        """Removes the directory; an error is dropped."""
        try:
            remove_tree(self.path)
        except:
            pass
