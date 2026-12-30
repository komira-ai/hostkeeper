# =============================================================================
# maintenance_driven.mojo -- the daemon's answer to the order of a turn that stopped where the sequencer left it.
# =============================================================================
#
# The port of `Driven::reply` of crates/hostkeeper-daemon/src/maintenance_run.rs lines 170-200 (the type `Driven` is
# `hostkeeper_daemon_maintenance.runs`, which cannot build a `Reply`): done is `Finished` succeeded with no reason, deferred
# `Finished` deferred with the reason, halted `Finished` halt with the reason, a wait for a reboot `Running`, a stopped turn
# `Interrupted` `store_failed` with the words of why. `resent` rides on a `Finished` answer.
# Deviations from the Rust: a free function over `Driven` in place of a method.
# =============================================================================

from hostkeeper_hook import Verdict
from hostkeeper_steps.maintenance_machine import Ending

from hostkeeper_daemon_maintenance.runs import Driven
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply


def driven_reply(driven: Driven, resent: Bool) -> Reply:
    """The answer to the order of a turn that stopped as `driven` says."""
    if driven.kind == Driven.ENDED:
        if driven.ending.kind == Ending.DONE:
            return Reply.finished(Verdict.succeeded(False), Optional[String](), resent)
        if driven.ending.kind == Ending.DEFERRED:
            return Reply.finished(
                Verdict.deferred(Optional[UInt64]()), Optional[String](driven.ending.reason.copy()), resent
            )
        return Reply.finished(Verdict.halt(), Optional[String](driven.ending.reason.copy()), resent)
    if driven.kind == Driven.WAITING:
        return Reply.running()
    return Reply.interrupted(Refusal.STORE_FAILED, driven.why)
