# =============================================================================
# testing_files.mojo -- what the tests of this package share: a scratch directory of each test's own, and a file in it.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/testutil.rs (`scratch` and `put`). The directory is `name` below komira's
# `runtime_paths.test_tmpdir()` (the directory private to the running test, never a literal `/tmp`: rule T12), and what an
# earlier run left under that name is removed first. Mojo destroys a value after its last use, not at the end of its scope: the
# directory is removed after the last use of the `Scratch`, and a failure to remove is dropped.
# =============================================================================

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import IoError, chmod, join, remove_tree, write_atomic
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

    def put(self, name: String, bytes: Span[UInt8, _], mode: Int) raises IoError -> String:
        """The file `name` in the directory holding `bytes`, of mode `mode`; its path."""
        write_atomic(self.path, name, bytes)
        var path = join(self.path, name)
        chmod(path, mode)
        return path^

    def put_text(self, name: String, text: String, mode: Int) raises IoError -> String:
        """The file `name` in the directory holding the text `text`, of mode `mode`; its path."""
        return self.put(name, text.as_bytes(), mode)

    def __deinit__(deinit self):
        """Removes the directory; an error is dropped."""
        try:
            remove_tree(self.path)
        except:
            pass
