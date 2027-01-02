# =============================================================================
# start.mojo -- from flags to serving: the two calls of the program, `build` and `run`.
# =============================================================================
#
# The port of `start`, `build_on`, `run_as` and `start_on` of crates/hostkeeper-coordinator/src/config.rs and config_clocked.rs. The work is in two files, which this one names
# for the program (cli.mojo):
#   start_build.mojo   `build(flags, io)`: the checks that need no database, then the store, the stores over it, the coordinator, the login, the SSH signing, the
#                      console and the enrollment, as one `Parts`; `StartIo`, where the start writes and what time and stop it reads.
#   start_run.mojo     `run(parts, io)`: the listeners bound (health first), the lanes, the start line, serving, the periodic threads, the stop and the drain.
#   start_enroll.mojo  the CA, the server certificate file and its renewal, and the request expiry of the enrollment.
#
# Differences from the Rust, stated:
#   * `StartIo` (a value the program and a test each make) stands for the Rust's `start_on(flags, bind, ready, clock, stop)` arguments: where the start line is written,
#     the stop, and the coordinator's clock.
# =============================================================================

from hostkeeper_coordinator.flags import ServeFlags
from hostkeeper_coordinator.start_build import Parts, StartIo as _StartIo, build as _build
from hostkeeper_coordinator.start_error import StartError
from hostkeeper_coordinator.start_run import run as _run

comptime StartIo = _StartIo
"""Where the start writes, and the stop and the clock it reads (`StartIo.program()`, `StartIo.test(time, stop)`)."""


def build(flags: ServeFlags, io: StartIo) raises StartError -> Parts:
    """The parts the coordinator runs on (start_build.mojo `build`)."""
    return _build(flags, io)


def run(var parts: Parts, io: StartIo) raises StartError -> Int:
    """Serves until the stop, drains, and returns 0 (start_run.mojo `run`)."""
    return _run(parts^, io)
