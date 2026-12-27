# =============================================================================
# moves.mojo -- the hosts that are moving into another host group: the read model.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/moving.rs: `Moves` and `Sequence`.
# A host moved into another host group is moving until its packages match the group: it is
# admitted to the packages' plans, its facts are sent, its uninstall intents run, then its installs
# and updates are ordered. The reads the decision makes (`is_moving`, `holds_moving`, `is_admitted`,
# `admitted_at`) are methods of `Fleet`, which holds a `Moves`; the changes (`begin_move`, `drop_move`,
# `sync_move`, `admit`, `await_facts`) are its methods, used as `fleet.moves.begin(id, group)`. The
# admission itself (`needs`, `admits`, `step_move`, `end_move`) is not here.
# =============================================================================

from hostkeeper_wire import HostId, Version

from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.settings import GroupName


struct Sequence(Copyable, Movable):
    """One host's move into a group."""

    var to: GroupName
    """The group the host moves into."""
    var admitted: Optional[SMap[Version]]
    """The packages and versions the host was admitted to, once it is."""
    var facts_pending: Bool
    """Whether the host's facts, which name the new group, are not reported yet."""

    def __init__(out self, var to: GroupName):
        """A move not yet admitted, with no facts pending."""
        self.to = to^
        self.admitted = Optional[SMap[Version]]()
        self.facts_pending = False


struct Moves(Copyable, Movable):
    """The moves under way, by host."""

    var moves: SMap[Sequence]
    """Keyed by the host's node id."""

    def __init__(out self):
        self.moves = SMap[Sequence]()

    def begin(mut self, id: HostId, var to: GroupName):
        """Starts the move of the host `id` into the group `to`, dropping any admission."""
        self.moves.put(id.as_str(), Sequence(to^))

    def drop(mut self, id: HostId):
        """Ends the move of the host `id`."""
        _ = self.moves.remove(id.as_str())

    def sync(mut self, id: HostId, group: Optional[GroupName], moving: Bool):
        """Makes the record of the move agree with the host's: none when it is in no group or not moving, a new move
        when its group is not the one it moves to."""
        if not group or not moving:
            _ = self.moves.remove(id.as_str())
            return
        var held = self.moves.get(id.as_str())
        if not held or held.value().to != group.value():
            self.begin(id, group.value().copy())

    def await_facts(mut self, id: HostId, pending: Bool):
        """Sets whether the move of the host `id` awaits its facts."""
        var at = self.moves.find(id.as_str())
        if at >= 0:
            var kept = self.moves.value_at(at)
            kept.facts_pending = pending
            self.moves.set_at(at, kept^)

    def admit(mut self, id: HostId, var packages: SMap[Version]):
        """Admits the host `id` to `packages` (package to version), if it is moving."""
        var at = self.moves.find(id.as_str())
        if at >= 0:
            var kept = self.moves.value_at(at)
            kept.admitted = Optional[SMap[Version]](packages^)
            self.moves.set_at(at, kept^)
