# =============================================================================
# host_facts.mojo -- the host's own values the coordinator sends for its facts file.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/host_facts.rs: `HeartbeatResponse.facts`
# of `hostkeeper.agent.v1` (docs/design/hostgroups.md, section 6.4), as plain data
# for the loop. The loop judges none of it: the daemon's `FactsSink` writes the
# file and says which generation it holds.
#
# Deviation from the Rust: the labels, a `BTreeMap`, are a list of `Label` in the
# byte order of their keys, which is the order a `BTreeMap` iterates in.
# =============================================================================


struct Label(Copyable, Equatable, Movable, Writable):
    """One label an operator set on a host."""

    var key: String
    var value: String

    def __init__(out self, key: String, value: String):
        self.key = key.copy()
        self.value = value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.key, "=", self.value)


struct PushedFacts(Copyable, Equatable, Movable):
    """The host's facts, whole, as the coordinator sent them. The daemon adds its platform when it writes them."""

    var generation: UInt64
    """Raised by the coordinator at each change of the facts; the daemon reports the one it wrote
    (`HeartbeatRequest.facts_generation`), and the coordinator sends the facts until it does."""
    var host_id: String
    """The host id it was enrolled as."""
    var host_group: String
    """The host group it is in."""
    var labels: List[Label]
    """The labels an operator set on it, in the byte order of their keys."""

    def __init__(out self):
        self.generation = 0
        self.host_id = String()
        self.host_group = String()
        self.labels = List[Label]()

    def __init__(
        out self, generation: UInt64, host_id: String, host_group: String, var labels: List[Label]
    ):
        self.generation = generation
        self.host_id = host_id.copy()
        self.host_group = host_group.copy()
        self.labels = labels^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.generation == other.generation
            and self.host_id == other.host_id
            and self.host_group == other.host_group
            and self.labels == other.labels
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
