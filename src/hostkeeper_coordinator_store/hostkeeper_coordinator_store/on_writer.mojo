# =============================================================================
# on_writer.mojo -- a job on a writer of the pool, unless the store is lost.
# =============================================================================
#
# The port of `on_writer` and the two texts `LOST` and `STOPPED` of crates/hostkeeper-coordinator/src/store/postgres/mod.rs:
# what a write is run with (a transaction in `instance.beat`, a heartbeat's one statement in `fleet_rows.keep`).
#
# Differences from the Rust code: the job is a struct that keeps its answer, and what failed, in its fields
# (`WriterJob`), so `on_writer` raises only what it decides itself: the store is lost or stopped at once, or the pool is
# stopped. A job's own failure is the job's field, which its caller raises.
# =============================================================================

from hostkeeper_coordinator_store.link import Link, State
from hostkeeper_coordinator_store.pool import Pool, WriterJob
from hostkeeper_coordinator_store.writer_types import LOST_TEXT, WriteFail

comptime STOPPED_TEXT: StaticString = "the writing session stopped"
"""What a write is refused with once the writers are stopped; `LOST_TEXT` of `writer_types.mojo` is what it is refused
with while a writing session is lost."""


def check_up(link: Link) raises WriteFail:
    """Refuses at once while `link` says the store is lost, reviving or stopped.

    Raises `WriteFail`: `LOST` with `LOST_TEXT` (a session is lost or being revived) or with `STOPPED_TEXT`."""
    var state = link.state()
    if state == State.UP:
        return
    if state == State.STOPPED:
        raise WriteFail.lost(String(STOPPED_TEXT))
    raise WriteFail.lost(String(LOST_TEXT))


def on_writer[J: WriterJob](pool: Pool, link: Link, mut job: J) raises WriteFail:
    """Runs `job` on a writer of `pool`, unless `link` says the store is lost.

    Raises `WriteFail`: `LOST` at once while the store is lost, or when the pool is stopped (which also stops the
    link: the store is lost for good)."""
    check_up(link)
    if not pool.call(job):
        link.stop()
        raise WriteFail.lost(String(STOPPED_TEXT))
