# =============================================================================
# hook_input.mojo -- where the maintenance hook's parameters come from: a file, or bytes a test gives.
# =============================================================================
#
# The Rust passes `&mut dyn Read` (a `File`, or standard input) to `MaintainParams::read`; here the same seam is the
# trait `ParamsInput`, whose one method gives at most `limit` bytes. `FileInput` is the file `--params` names;
# the process's standard input (`-`) is `StdinInput` of the daemon package (it reads fd 0, which this package never
# touches); `BytesInput` is what a test gives.
#
# Deviations from the Rust:
#   * `FileInput` reads the whole file and keeps the first `limit` bytes (Rust stops reading at the bound): the file is
#     the one the daemon's sequencer wrote beside the run record, root-owned, so reading it whole is not a hazard;
#   * every error of `FileInput` is written "{path}: {why}", where the Rust prefixes the path only to the failure of
#     `File::open` (a failure of a read of an opened file, a directory, is also prefixed here);
#   * the path "-" is not special here: the caller picks `FileInput` or `StdinInput` (`STDIN_PARAMS` names the word).
# =============================================================================

from hostkeeper_steps._sys import IoError, read_file

comptime STDIN_PARAMS = "-"
"""The `--params` word that names standard input."""


def _first(bytes: List[UInt8], limit: Int) -> List[UInt8]:
    """The first `limit` bytes of `bytes`, all of them when there are fewer."""
    var count = len(bytes)
    if limit < count:
        count = limit
    if count < 0:
        count = 0
    var out = List[UInt8]()
    for i in range(count):
        out.append(bytes[i])
    return out^


trait ParamsInput(Copyable, Deinitable, Movable):
    """A source of the parameters' bytes."""

    def read_at_most(self, limit: Int) raises IoError -> List[UInt8]:
        """At most `limit` bytes of the source (fewer when it holds fewer); `limit` is 0 or more."""
        ...


struct FileInput(ParamsInput, Copyable, Movable):
    """The parameters file `--params` names."""

    var path: String
    """The file."""

    def __init__(out self, path: String):
        """The file at `path`."""
        self.path = path.copy()

    def read_at_most(self, limit: Int) raises IoError -> List[UInt8]:
        """The first `limit` bytes of the file; an error is `IoError.other("{path}: {why}")`."""
        var bytes: List[UInt8]
        try:
            bytes = read_file(self.path)
        except e:
            raise IoError.other(String(self.path, ": ", e.message))
        return _first(bytes, limit)


struct BytesInput(ParamsInput, Copyable, Movable):
    """Parameters held in memory (tests, and a caller that has read them already)."""

    var bytes: List[UInt8]
    """What the source holds."""

    def __init__(out self, var bytes: List[UInt8]):
        self.bytes = bytes^

    @staticmethod
    def of_text(text: String) -> BytesInput:
        """The UTF-8 bytes of `text`."""
        var out = List[UInt8]()
        for b in text.as_bytes():
            out.append(b)
        return BytesInput(out^)

    def read_at_most(self, limit: Int) raises IoError -> List[UInt8]:
        """The first `limit` bytes."""
        return _first(self.bytes, limit)
