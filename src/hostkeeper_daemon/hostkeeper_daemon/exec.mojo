# =============================================================================
# exec.mojo -- the process's own exec.
# =============================================================================
#
# The port of `exec` of crates/hostkeeper-daemon/src/packaged.rs (and the `ProcessExec` of
# handover.rs, which is `exec_program` with the arguments after the program name): `path` run
# with `args` in place of this process, which keeps its id and its environment. It returns only
# when the exec failed.
#
# Deviations from the Rust: komira's `execv` takes the whole argv, so `[path] + args` is what
# `Command::new(path).args(args).exec()` runs; it returns only by raising, and that error is
# the `IoError` this returns. The Rust `Exec` trait of packaged.rs (and handover.rs) is
# `PackagedExec`, declared here, with `RealExec` as `packaged::exec`, so that `packaged` and
# `handover` import both from this leaf.
# =============================================================================

from libc.process_calls import execv
from libc.sys_error import SysError

from hostkeeper_steps._sys import IoError


def exec_program(path: String, args: List[String]) -> IoError:
    """Runs `path` with `args` in place of this process (`execv(path, [path] + args)`): it returns only when the exec failed, and
    then it is the error: `IoError.os(errno)`, `NOT_FOUND` for a program that is not there."""
    var argv = List[String]()
    argv.append(path)
    argv.extend(args.copy())
    var failure = IoError.other("execv returned")
    try:
        execv(path, argv)
    except e:
        failure = IoError.os(Int(e.code))
    return failure^


trait PackagedExec(Movable, Deinitable):
    """What the packaged start execs through: `exec` runs `path` with `args`, and returns only when it failed."""

    def exec(self, path: String, args: List[String]) -> IoError:
        """Runs `path` with `args` in place of this process; the error is why it did not."""
        ...


struct RealExec(PackagedExec, Copyable, Movable):
    """The process's own exec (`packaged::exec`)."""

    def __init__(out self):
        pass

    def exec(self, path: String, args: List[String]) -> IoError:
        return exec_program(path, args)
