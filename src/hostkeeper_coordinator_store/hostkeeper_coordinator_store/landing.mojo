# =============================================================================
# landing.mojo -- what a commit of unknown outcome that landed gives memory.
# =============================================================================
#
# The port of the `*_over` methods of `Landing` in crates/hostkeeper-coordinator/src/store/postgres/mod.rs (section 4.4 of
# docs/design/coordinator-multi-instance.md): a commit whose session was lost while it was in flight is settled at the revival
# by its row of `tx_ledger`; when it landed, the stores take its change into memory, each part of it laid over the memory the
# store holds now, row by row (`laid_over`): a row the change made takes the value it made, unless memory changed that row
# since the change's `before`, whose newer value stays.
#
# Each answers `none` when the change did not land, when it had no such part, or when a state cannot be read as rows or the
# rows laid over memory cannot be read as a state. `Landing` and `Owned` are data (`commit.mojo`); they are free functions
# here, over the row converters, as the Rust methods use them.
#
# The ring of the operations state takes the audit lines of the change that it does not hold, each once, in order, cut to
# `AUDIT_RING`.
# =============================================================================

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.audit import AUDIT_RING, AuditEntry
from hostkeeper_coordinator_store.commit import Landing
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.rows import Tables, laid_over
from hostkeeper_coordinator_store.rows_small import accounts_of, accounts_rows, layout_of, layout_rows
from hostkeeper_coordinator_store.state_desired import desired_of, desired_rows, verdicts_of, verdicts_rows
from hostkeeper_coordinator_store.state_ops_of import ops_of
from hostkeeper_coordinator_store.state_ops_rows import ops_rows
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld


def desired_over(landing: Landing, memory: DesiredHeld) -> Optional[DesiredHeld]:
    """`memory` with the desired state of the change laid over it, when it landed and had one."""
    var change = landing.landed_change()
    if not change or not change.value().desired:
        return Optional[DesiredHeld]()
    ref pair = change.value().desired.value()
    try:
        var over = laid_over(desired_rows(memory), desired_rows(pair.before), desired_rows(pair.after))
        return Optional[DesiredHeld](desired_of(over))
    except:
        return Optional[DesiredHeld]()


def _in_ring(ring: List[AuditEntry], seq: UInt64) -> Bool:
    for entry in ring:
        if entry.seq == seq:
            return True
    return False


def _sorted_ring(ring: List[AuditEntry]) -> List[AuditEntry]:
    """The ring by `seq`, a stable sort."""
    var out = List[AuditEntry]()
    for entry in ring:
        var at = len(out)
        while at > 0 and out[at - 1].seq > entry.seq:
            at -= 1
        out.insert(at, entry.copy())
    return out^


def ops_over(landing: Landing, memory: OpsState) -> Optional[OpsState]:
    """`memory` with the operations state of the change laid over it, its audit entries in the ring, when it landed and had
    one."""
    var change = landing.landed_change()
    if not change or not change.value().ops:
        return Optional[OpsState]()
    ref pair = change.value().ops.value()
    var over: Tables
    try:
        over = laid_over(ops_rows(memory), ops_rows(pair.before), ops_rows(pair.after))
    except:
        return Optional[OpsState]()
    var taken: OpsState
    try:
        taken = ops_of(over)
    except:
        return Optional[OpsState]()
    var ring = memory.audit.copy()
    for line in change.value().audit:
        if not _in_ring(ring, line.seq):
            ring.append(line.copy().into_logged().entry.copy())
    var sorted = _sorted_ring(ring)
    var cut = len(sorted) - AUDIT_RING
    var kept = List[AuditEntry]()
    for i in range(len(sorted)):
        if cut <= 0 or i >= cut:
            kept.append(sorted[i].copy())
    taken.audit = kept^
    return Optional[OpsState](taken^)


def verdicts_over(landing: Landing, memory: VerdictsHeld) -> Optional[VerdictsHeld]:
    """`memory` with the verdicts of the change laid over it, when it landed and had them."""
    var change = landing.landed_change()
    if not change or not change.value().verdicts:
        return Optional[VerdictsHeld]()
    ref pair = change.value().verdicts.value()
    var over = laid_over(verdicts_rows(memory), verdicts_rows(pair.before), verdicts_rows(pair.after))
    try:
        return Optional[VerdictsHeld](verdicts_of(over))
    except:
        return Optional[VerdictsHeld]()


def accounts_over(landing: Landing, memory: Accounts) -> Optional[Accounts]:
    """`memory` with the accounts of the change laid over it, when it landed and had them."""
    var change = landing.landed_change()
    if not change or not change.value().accounts:
        return Optional[Accounts]()
    ref pair = change.value().accounts.value()
    var over = laid_over(accounts_rows(memory), accounts_rows(pair.before), accounts_rows(pair.after))
    try:
        return Optional[Accounts](accounts_of(over))
    except:
        return Optional[Accounts]()


def layout_over(landing: Landing, memory: Layout) -> Optional[Layout]:
    """`memory` with the layout of the change laid over it, when it landed and had one."""
    var change = landing.landed_change()
    if not change or not change.value().layout:
        return Optional[Layout]()
    ref pair = change.value().layout.value()
    var over = laid_over(layout_rows(memory), layout_rows(pair.before), layout_rows(pair.after))
    try:
        return Optional[Layout](layout_of(over))
    except:
        return Optional[Layout]()
