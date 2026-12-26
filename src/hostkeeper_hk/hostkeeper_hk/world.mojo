# =============================================================================
# world.mojo -- what a command line reads and writes, and why it stops.
# =============================================================================
#
# The port of `World` and `Stop` of crates/hostkeeper-hk/src/lib.rs. The world
# holds everything a command line reads and writes besides its arguments: the
# command table, the version, the three streams, the home directory and the
# user's id, and the runner's token request. The streams are file descriptors
# and a path to read standard input from, so a test runs `hk` on files of its
# own scratch directory, and the program on 0, 1 and 2 (`/dev/stdin`).
# =============================================================================

from libc.fd_write_all import write_all_fd

from hostkeeper_hk.command import Command


comptime PROGRAM = "hk"
"""The program's name: the diagnostic prefix, and what `--version` starts
with, whatever file the program is run as."""


struct Stop(Copyable, Movable, Writable):
    """Why a command line stopped before its answer: a usage error (exit 2), a
    failure (exit 1), or an exit whose output is already written."""

    var kind: Int
    var message: String
    var code: Int

    comptime USAGE = 0
    comptime FAIL = 1
    comptime EXIT = 2

    def __init__(out self, kind: Int, var message: String, code: Int):
        self.kind = kind
        self.message = message^
        self.code = code

    @staticmethod
    def usage(var message: String) -> Stop:
        """A usage error saying `message`: exit 2."""
        return Stop(Stop.USAGE, message^, 2)

    @staticmethod
    def fail(var message: String) -> Stop:
        """A failure saying `message`: exit 1."""
        return Stop(Stop.FAIL, message^, 1)

    @staticmethod
    def exit(code: Int) -> Stop:
        """An exit with `code`, its output already written."""
        return Stop(Stop.EXIT, String(), code)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


struct World(Movable):
    """Everything a command line reads and writes besides its arguments."""

    var table: List[Command]
    """The command table: one entry per method."""
    var stamp: String
    """The version, as `--version` prints it after the name."""
    var stdin_path: String
    """Where standard input is read from: `/dev/stdin` for the program."""
    var out_fd: Int32
    """Standard output."""
    var err_fd: Int32
    """Standard error."""
    var home: String
    """The operator's home directory; empty when `$HOME` is not set."""
    var uid: UInt32
    """The user id `hk` runs as: the owner `~/.hostkeeper` must have."""
    var oidc_url: String
    """The URL of the GitHub Actions runner's token request; empty when the
    runner set none."""
    var oidc_token: String
    """The bearer token of that request; empty when the runner set none."""
    var web_trust: String
    """The PEM roots the runner's token request is trusted by; empty for
    komira's bundled public roots."""

    def __init__(
        out self,
        var table: List[Command],
        var stamp: String,
        var stdin_path: String,
        out_fd: Int32,
        err_fd: Int32,
        var home: String,
        uid: UInt32,
        var oidc_url: String,
        var oidc_token: String,
        var web_trust: String,
    ):
        self.table = table^
        self.stamp = stamp^
        self.stdin_path = stdin_path^
        self.out_fd = out_fd
        self.err_fd = err_fd
        self.home = home^
        self.uid = uid
        self.oidc_url = oidc_url^
        self.oidc_token = oidc_token^
        self.web_trust = web_trust^

    def out(self, text: String):
        """Writes `text` to stdout; an output that cannot be written to is
        the caller's to see."""
        try:
            _ = write_all_fd(self.out_fd, text.as_bytes(), "stdout")
        except:
            pass

    def err(self, text: String):
        """Writes `text` to stderr; a stderr that cannot be written to leaves
        nothing to say it with."""
        try:
            _ = write_all_fd(self.err_fd, text.as_bytes(), "stderr")
        except:
            pass

    def read_stdin(self) -> List[UInt8]:
        """All of stdin; a stdin that fails to read is as much as it gave,
        which is nothing."""
        try:
            with open(self.stdin_path, "r") as f:
                return f.read_bytes()
        except:
            return List[UInt8]()
