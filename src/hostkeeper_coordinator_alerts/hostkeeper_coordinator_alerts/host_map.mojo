# =============================================================================
# host_map.mojo -- a map from a host to what the coordinator last heard of it, kept in the order of the hosts' ids.
# =============================================================================
#
# The `BTreeMap<HostId, T>` the Rust keeps its per-host reports in (`HealthReports`, `SerialConsoleReports`, `Reported`, `Probes`),
# for a value that is not comparable (the generated messages): the hosts' ids are kept sorted by their bytes, as a `BTreeMap` of
# `HostId` orders them, and a host is found by a binary search.
#
# Differences from the Rust: none of the Rust's `Mutex`: no thread reads the map beside the one that writes it here.
# =============================================================================

from hostkeeper_coordinator_store.ordered import key_less


struct HostMap[V: Copyable & Deinitable](Copyable, Movable, Sized):
    """What was last heard of each host, by the host's id."""

    var _hosts: List[String]
    var _values: List[Self.V]

    def __init__(out self):
        self._hosts = List[String]()
        self._values = List[Self.V]()

    def __len__(self) -> Int:
        return len(self._hosts)

    def _lower(self, host: String) -> Int:
        """The index of the first host that does not sort before `host`."""
        var low = 0
        var high = len(self._hosts)
        while low < high:
            var middle = (low + high) // 2
            if key_less(self._hosts[middle], host):
                low = middle + 1
            else:
                high = middle
        return low

    def get(self, host: String) -> Optional[Self.V]:
        """What was last heard of `host`; none when nothing was."""
        var at = self._lower(host)
        if at < len(self._hosts) and self._hosts[at] == host:
            return Optional[Self.V](self._values[at].copy())
        return Optional[Self.V]()

    def put(mut self, host: String, var value: Self.V):
        """Keeps `value` as what was last heard of `host`, in place of the one held."""
        var at = self._lower(host)
        if at < len(self._hosts) and self._hosts[at] == host:
            self._values[at] = value^
            return
        self._hosts.insert(at, host.copy())
        self._values.insert(at, value^)

    def forget(mut self, host: String) -> Bool:
        """Drops what was heard of `host`; whether anything was held."""
        var at = self._lower(host)
        if at < len(self._hosts) and self._hosts[at] == host:
            _ = self._hosts.pop(at)
            _ = self._values.pop(at)
            return True
        return False

    def hosts(self) -> List[String]:
        """The hosts heard of, in the order of their ids."""
        return self._hosts.copy()
