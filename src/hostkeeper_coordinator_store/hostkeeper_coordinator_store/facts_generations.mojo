# =============================================================================
# facts_generations.mojo -- the generation of each host's facts, as the operations store keeps it in memory.
# =============================================================================
#
# The port of `Generations` of crates/hostkeeper-coordinator/src/facts.rs. A host's generation is the audit number of
# the newest change that raised it (`set_labels`, `enroll_approve`, `enroll_replace`, `enrollment.auto_approved`,
# `host_move`, each for the entry's node, `facts_raises`); a host none raised is at `base`, the number of the last audit
# entry when the store was opened. Over a backend that keeps the generations (`enrollment_hosts.facts_generation`) they
# are `kept`: base 0, and what was read.
#
# Differences from the Rust code: the `Mutex<BTreeMap>` is komira's `SpinMutex` behind an `ArcPointer` (a copy of a
# `Generations` is another handle to the same map), unlocked on every path. `facts_raises` is the Postgres edit's
# (pg_edit.mojo), which the Rust `raises` is.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.edit import Facts
from hostkeeper_coordinator_store.pg_edit import facts_raises


struct _Raised(Movable):
    var mutex: SpinMutex
    var facts: Facts

    def __init__(out self, var facts: Facts):
        self.mutex = SpinMutex()
        self.facts = facts^


struct Generations(Copyable, Movable):
    """The generation of each host's facts, under a lock of its own that holds nothing else."""

    var _base: UInt64
    """The audit number of the last entry when the store was opened: every host's generation until a change raises it."""
    var _raised: ArcPointer[_Raised]

    def __init__(out self, base: UInt64, var facts: Facts):
        self._base = base
        self._raised = ArcPointer[_Raised](_Raised(facts^))

    @staticmethod
    def starting_at(base: UInt64) -> Self:
        """Generations that start at `base` for every host."""
        return Self(base, Facts())

    @staticmethod
    def kept(var facts: Facts) -> Self:
        """The generations a backend keeps, as read with the labels they go with: `facts`, and 0 for every other host."""
        return Self(0, facts^)

    def replace(self, var facts: Facts):
        """Replaces the generations with `facts`, read again with the labels they go with."""
        self._raised[].mutex.lock()
        self._raised[].facts = facts^
        self._raised[].mutex.unlock()

    def copied(self) -> Facts:
        """The generations raised, as `replace` takes them back."""
        self._raised[].mutex.lock()
        var out = self._raised[].facts.copy()
        self._raised[].mutex.unlock()
        return out^

    def raise_for(self, entries: List[AuditEntry]):
        """Notes the committed entries: each that changes what a host's facts say raises that host's generation to its
        number."""
        self._raised[].mutex.lock()
        for entry in entries:
            if not facts_raises(entry.action):
                continue
            if not entry.node_id:
                continue
            var node = entry.node_id.value().copy()
            var at = UInt64(0)
            var held = self._raised[].facts.get(node)
            if held:
                at = held.value()
            if entry.seq > at:
                at = entry.seq
            _ = self._raised[].facts.insert(node, at)
        self._raised[].mutex.unlock()

    def of(self, node_id: String) -> UInt64:
        """The generation of the facts of the host `node_id`."""
        self._raised[].mutex.lock()
        var at = UInt64(0)
        var held = self._raised[].facts.get(node_id)
        self._raised[].mutex.unlock()
        if held:
            at = held.value()
        if self._base > at:
            return self._base
        return at
