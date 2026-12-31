# =============================================================================
# local_renew.mojo -- `hostkeeper renew`: the renewal asked of the daemon.
# =============================================================================
#
# The port of `renew` and `renew_refused` of crates/hostkeeper-daemon/src/local.rs (lines 400 to 429).
#
# Deviations from the Rust:
#   * This is the seam of step H20. The Rust `renew` asks the daemon through `hostkeeper_enroll`'s `PkiDir.ask_renewal`, which
#     the enrollment's port (step H18) brings; until it merges `renew` answers `not_implemented` and writes nothing, and this
#     module imports neither `hostkeeper_enroll` nor `local` (which imports this module). H18 replaces the body of `renew` and
#     keeps its signature.
#   * `EXIT_REFUSED` of `local` is the exit status `EXIT_FAILED` of `settings` (both are 1); `local` cannot be imported here.
# =============================================================================

from hostkeeper_daemon.local_args import RenewArgs
from hostkeeper_daemon.settings import EXIT_FAILED
from hostkeeper_daemon.streams import Stream

comptime NOT_IMPLEMENTED = "not_implemented"
"""The token of a verb this build does not run yet."""


def renew(args: RenewArgs, sout: Stream, err: Stream) -> UInt8:
    """`hostkeeper renew`: this build cannot ask the daemon to renew, so it says so on `err` and exits with the refusal's status."""
    return renew_refused(err, String(NOT_IMPLEMENTED), "this build cannot ask the daemon to renew")


def renew_refused(err: Stream, token: String, why: String) -> UInt8:
    """Says on `err` that `renew` was refused for `token`, and gives the exit status."""
    err.put("hostkeeper renew: refused: " + token + ": " + why + "\n")
    return UInt8(EXIT_FAILED)
