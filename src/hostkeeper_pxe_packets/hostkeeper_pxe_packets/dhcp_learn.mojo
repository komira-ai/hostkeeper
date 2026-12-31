# =============================================================================
# dhcp_learn.mojo -- router-mode learning: which client took which address, and its architecture.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/src/dhcp/learn.rs: `MAX_LEARNED`, `Lease`, `Bounded` (a map of at most
# `MAX_LEARNED` entries that drops the one inserted longest ago) and `Learner`.
#
# Where this differs from the Rust: `Bounded` is keyed by a number (a MAC's `key`, an address's `value`) and keeps its
# entries sorted by key beside the insertion number of each; the entry dropped is found by a walk over the at most 4096
# insertion numbers where Rust pops the first of a second tree. The entries dropped, and when, are the same.
# =============================================================================

from hostkeeper_pxe_packets.arch import ClientArch, same_arch
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.mac import Mac

comptime MAX_LEARNED: Int = 4096
"""The most MACs, and the most addresses, kept in one run. The farm LAN holds far fewer clients; past this, the entry
learned longest ago is dropped first, so a flood of made-up MACs or addresses costs memory up to this bound and no more,
and a client that boots after it is still learned."""


struct Lease(Copyable, Equatable, Movable, Writable):
    """What a REQUEST taught: the client `mac` takes `address`, and states `arch` (from the REQUEST's option 93, or else
    the last DISCOVER with its MAC), or no architecture at all."""

    var address: Ipv4
    """The address the router offered (the REQUEST's option 50)."""
    var mac: Mac
    """The client (`chaddr`)."""
    var arch: Optional[ClientArch]
    """Its architecture, when it stated one."""

    def __init__(out self, address: Ipv4, mac: Mac, arch: Optional[ClientArch]):
        self.address = address
        self.mac = mac
        self.arch = arch.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.address == other.address and self.mac == other.mac and same_arch(self.arch, other.arch)

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion: the address, the MAC and the architecture."""
        writer.write("Lease { address: ", self.address, ", mac: ", self.mac, ", arch: ")
        if self.arch:
            writer.write(self.arch.value().debug())
        else:
            writer.write("None")
        writer.write(" }")


struct Bounded[V: Copyable & Deinitable](Copyable, Movable, Sized):
    """A map from a number to `V` of at most `MAX_LEARNED` entries, which drops the entry inserted longest ago."""

    var _keys: List[Int]
    var _seqs: List[Int]
    var _values: List[Self.V]
    var _next: Int

    def __init__(out self):
        """An empty map."""
        self._keys = List[Int]()
        self._seqs = List[Int]()
        self._values = List[Self.V]()
        self._next = 0

    def __len__(self) -> Int:
        """How many entries."""
        return len(self._keys)

    def _lower_bound(self, key: Int) -> Int:
        """The first index whose key is not below `key`."""
        var low = 0
        var high = len(self._keys)
        while low < high:
            var mid = (low + high) // 2
            if self._keys[mid] < key:
                low = mid + 1
            else:
                high = mid
        return low

    def insert(mut self, key: Int, var value: Self.V):
        """Sets `key` to `value` as the newest entry (an old entry of `key` is replaced and counts as new), and drops
        the entry inserted longest ago when there are more than `MAX_LEARNED`."""
        var at = self._lower_bound(key)
        if at < len(self._keys) and self._keys[at] == key:
            _ = self._keys.pop(at)
            _ = self._seqs.pop(at)
            _ = self._values.pop(at)
        self._keys.insert(at, key)
        self._seqs.insert(at, self._next)
        self._values.insert(at, value^)
        self._next += 1
        if len(self._keys) > MAX_LEARNED:
            var oldest = 0
            for i in range(len(self._seqs)):
                if self._seqs[i] < self._seqs[oldest]:
                    oldest = i
            _ = self._keys.pop(oldest)
            _ = self._seqs.pop(oldest)
            _ = self._values.pop(oldest)

    def get(self, key: Int) -> Optional[Self.V]:
        """A copy of the value of `key`, if the map holds it."""
        var at = self._lower_bound(key)
        if at < len(self._keys) and self._keys[at] == key:
            return Optional[Self.V](self._values[at].copy())
        return Optional[Self.V]()


struct Learner(Copyable, Movable):
    """What router mode learned in this run."""

    var _discovered: Bounded[ClientArch]
    """The architecture of the last DISCOVER of each MAC that stated one."""
    var _leases: Bounded[Lease]
    """The last REQUEST that named each address."""

    def __init__(out self):
        """A learner that has learned nothing."""
        self._discovered = Bounded[ClientArch]()
        self._leases = Bounded[Lease]()

    def discover(mut self, mac: Mac, arch: Optional[ClientArch]):
        """A DISCOVER from `mac`: its architecture, when it states one, is kept."""
        if arch:
            self._discovered.insert(mac.key(), arch.value())

    def request(mut self, mac: Mac, address: Optional[Ipv4], arch: Optional[ClientArch]) -> Optional[Lease]:
        """A REQUEST from `mac` for `address` (its option 50) stating `arch`: the lease it teaches, or none when it
        names no address."""
        if not address:
            return Optional[Lease]()
        var resolved = arch.copy()
        if not resolved:
            resolved = self._discovered.get(mac.key())
        var lease = Lease(address.value(), mac, resolved)
        self._leases.insert(address.value().value(), lease.copy())
        return Optional[Lease](lease^)

    def lease(self, address: Ipv4) -> Optional[Lease]:
        """The lease learned last for `address`."""
        return self._leases.get(address.value())
