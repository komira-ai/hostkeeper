# =============================================================================
# baseline.mojo -- what the coordinator keeps of one host's capacity: its high-water marks, its last report, its boot and the
# assertions not yet ended.
# =============================================================================
#
# Ports the data of crates/hostkeeper-coordinator/src/baseline.rs (docs/design/host-health-alerts.md, section 4.3): `Slot`, `Disk`,
# `Nic`, `Capacity` (and `Capacity::of`), `Open` and `HostBaseline`, with the JSON document a baseline is kept as (the text of
# the database's column `host_baselines.doc`).
#
# The document is `serde_json::json!(baseline).to_string()`, that is a `serde_json::Value`, whose objects are kept with their keys in
# order (the Rust crate builds serde_json without `preserve_order`): every level is written with its keys sorted, compact, a number
# as its digits. A document is read with every field optional (`#[serde(default)]`): a key it lacks reads as the default and a key
# this release does not know is ignored, so a field a later release adds is additive (B8).
#
# Differences from the Rust:
# - A baseline is written and read by hand over komira's JSON (`ObjectWriter(True)` for the sorted keys), not by serde's derive; the
#   words of a refusal to read a document are komira's and the store's (`JsonError`), not serde's.
# - The store of baselines, the calls over it and the judge are `baseline_store.mojo` and `baseline_judge.mojo`.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    bool_or,
    json_array,
    member,
    parse_document,
    read_array,
    string_or,
    struct_object,
    u32_or,
    u64_or,
    write_text,
)

from hostkeeper_proto.host_health import Baseline


struct Slot(Copyable, Equatable, Movable, Writable):
    """One populated memory slot."""

    var locator: String
    """The slot, as the SMBIOS table names it (`DIMM D1`)."""
    var size_bytes: UInt64
    """The module's size."""

    def __init__(out self, locator: String = String(), size_bytes: UInt64 = 0):
        self.locator = locator.copy()
        self.size_bytes = size_bytes

    def __eq__(self, other: Self) -> Bool:
        return self.locator == other.locator and self.size_bytes == other.size_bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Slot { ", self.locator, ", ", self.size_bytes, " }")

    def to_value(self) -> JsonValue:
        """The slot as a JSON object, its keys sorted."""
        var w = ObjectWriter(True)
        w.put_string("locator", self.locator)
        w.put_u64("size_bytes", self.size_bytes)
        return w^.build()

    @staticmethod
    def of_value(value: JsonValue) raises JsonError -> Slot:
        """The slot a JSON value holds; a key it lacks reads as the default."""
        var obj = struct_object(value, "struct Slot", "locator? size_bytes?", True)
        return Slot(string_or(obj, "locator", String(), True), u64_or(obj, "size_bytes", 0, True))


struct Disk(Copyable, Equatable, Movable, Writable):
    """One physical disk."""

    var name: String
    """Its block device name."""
    var size_bytes: UInt64
    """Its size."""
    var serial_digest: UInt64
    """The first 8 bytes of the SHA-256 of its serial; 0 when it reports none."""

    def __init__(out self, name: String = String(), size_bytes: UInt64 = 0, serial_digest: UInt64 = 0):
        self.name = name.copy()
        self.size_bytes = size_bytes
        self.serial_digest = serial_digest

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.size_bytes == other.size_bytes
            and self.serial_digest == other.serial_digest
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Disk { ", self.name, ", ", self.size_bytes, ", ", self.serial_digest, " }")

    def to_value(self) -> JsonValue:
        """The disk as a JSON object, its keys sorted."""
        var w = ObjectWriter(True)
        w.put_string("name", self.name)
        w.put_u64("size_bytes", self.size_bytes)
        w.put_u64("serial_digest", self.serial_digest)
        return w^.build()

    @staticmethod
    def of_value(value: JsonValue) raises JsonError -> Disk:
        """The disk a JSON value holds; a key it lacks reads as the default."""
        var obj = struct_object(value, "struct Disk", "name? size_bytes? serial_digest?", True)
        return Disk(
            string_or(obj, "name", String(), True),
            u64_or(obj, "size_bytes", 0, True),
            u64_or(obj, "serial_digest", 0, True),
        )


struct Nic(Copyable, Equatable, Movable, Writable):
    """One network interface that has a carrier."""

    var name: String
    """Its name."""
    var speed_mbps: UInt32
    """Its link speed, megabits per second."""

    def __init__(out self, name: String = String(), speed_mbps: UInt32 = 0):
        self.name = name.copy()
        self.speed_mbps = speed_mbps

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.speed_mbps == other.speed_mbps

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Nic { ", self.name, ", ", self.speed_mbps, " }")

    def to_value(self) -> JsonValue:
        """The interface as a JSON object, its keys sorted."""
        var w = ObjectWriter(True)
        w.put_string("name", self.name)
        w.put_u32("speed_mbps", self.speed_mbps)
        return w^.build()

    @staticmethod
    def of_value(value: JsonValue) raises JsonError -> Nic:
        """The interface a JSON value holds; a key it lacks reads as the default."""
        var obj = struct_object(value, "struct Nic", "name? speed_mbps?", True)
        return Nic(string_or(obj, "name", String(), True), u32_or(obj, "speed_mbps", 0, True))


struct Capacity(Copyable, Equatable, Movable, Writable):
    """A host's capacity as one report gave it, or as the baseline holds it (its high-water marks)."""

    var mem_total_kib: UInt64
    """The kernel's `MemTotal`, KiB; 0: not read."""
    var memory_devices: List[Slot]
    """The memory slots with a module."""
    var cpus_present: UInt32
    """The CPUs present."""
    var disks: List[Disk]
    """The physical disks."""
    var nics: List[Nic]
    """The interfaces that have a carrier."""

    def __init__(out self):
        """No capacity: nothing read (the Rust's `Default`)."""
        self.mem_total_kib = 0
        self.memory_devices = List[Slot]()
        self.cpus_present = 0
        self.disks = List[Disk]()
        self.nics = List[Nic]()

    @staticmethod
    def of(said: Baseline) -> Capacity:
        """The capacity `said` reports: its populated memory slots, its disks, and its interfaces that have a carrier."""
        var out = Capacity()
        out.mem_total_kib = said.mem_total_kib
        for i in range(len(said.memory_devices)):
            if said.memory_devices[i].size_bytes > 0:
                out.memory_devices.append(Slot(said.memory_devices[i].locator, said.memory_devices[i].size_bytes))
        out.cpus_present = said.cpus_present
        for i in range(len(said.disks)):
            out.disks.append(Disk(said.disks[i].name, said.disks[i].size_bytes, said.disks[i].serial_digest))
        for i in range(len(said.nics)):
            if said.nics[i].speed_mbps > 0:
                out.nics.append(Nic(said.nics[i].name, said.nics[i].speed_mbps))
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.mem_total_kib == other.mem_total_kib
            and self.memory_devices == other.memory_devices
            and self.cpus_present == other.cpus_present
            and self.disks == other.disks
            and self.nics == other.nics
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Capacity { mem_total_kib: ", self.mem_total_kib, ", cpus_present: ", self.cpus_present, " }")

    def to_value(self) -> JsonValue:
        """The capacity as a JSON object, its keys sorted."""
        var w = ObjectWriter(True)
        w.put_u64("mem_total_kib", self.mem_total_kib)
        var slots = List[JsonValue]()
        for i in range(len(self.memory_devices)):
            slots.append(self.memory_devices[i].to_value())
        w.put("memory_devices", json_array(slots^))
        w.put_u32("cpus_present", self.cpus_present)
        var disks = List[JsonValue]()
        for i in range(len(self.disks)):
            disks.append(self.disks[i].to_value())
        w.put("disks", json_array(disks^))
        var nics = List[JsonValue]()
        for i in range(len(self.nics)):
            nics.append(self.nics[i].to_value())
        w.put("nics", json_array(nics^))
        return w^.build()

    @staticmethod
    def of_value(value: JsonValue) raises JsonError -> Capacity:
        """The capacity a JSON value holds; a key it lacks reads as the default."""
        var obj = struct_object(
            value, "struct Capacity", "mem_total_kib? memory_devices? cpus_present? disks? nics?", True
        )
        var out = Capacity()
        out.mem_total_kib = u64_or(obj, "mem_total_kib", 0, True)
        var slots = member(obj, "memory_devices", True)
        if slots:
            var elements = read_array(slots.value())
            for i in range(len(elements)):
                out.memory_devices.append(Slot.of_value(elements[i]))
        out.cpus_present = u32_or(obj, "cpus_present", 0, True)
        var disks = member(obj, "disks", True)
        if disks:
            var elements = read_array(disks.value())
            for i in range(len(elements)):
                out.disks.append(Disk.of_value(elements[i]))
        var nics = member(obj, "nics", True)
        if nics:
            var elements = read_array(nics.value())
            for i in range(len(elements)):
                out.nics.append(Nic.of_value(elements[i]))
        return out^


struct Open(Copyable, Equatable, Movable, Writable):
    """A `capacity_short` assertion not yet ended."""

    var finding: String
    """What is short: the record's subject (`DIMM D1`, `CPUs`, `nvme1n1`)."""
    var component: String
    """The record's component."""
    var event_id: String
    """The `event_id` of the assertion."""

    def __init__(out self, finding: String = String(), component: String = String(), event_id: String = String()):
        self.finding = finding.copy()
        self.component = component.copy()
        self.event_id = event_id.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.finding == other.finding
            and self.component == other.component
            and self.event_id == other.event_id
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Open { ", self.finding, ", ", self.component, ", ", self.event_id, " }")

    def to_value(self) -> JsonValue:
        """The assertion as a JSON object, its keys sorted."""
        var w = ObjectWriter(True)
        w.put_string("finding", self.finding)
        w.put_string("component", self.component)
        w.put_string("event_id", self.event_id)
        return w^.build()

    @staticmethod
    def of_value(value: JsonValue) raises JsonError -> Open:
        """The assertion a JSON value holds; a key it lacks reads as the default."""
        var obj = struct_object(value, "struct Open", "finding? component? event_id?", True)
        return Open(
            string_or(obj, "finding", String(), True),
            string_or(obj, "component", String(), True),
            string_or(obj, "event_id", String(), True),
        )


struct HostBaseline(Copyable, Equatable, Movable, Writable):
    """What the coordinator keeps of one host (every field reads as its default when a document lacks it: the document is
    additive)."""

    var installed_memory_bytes: UInt64
    """The installed memory the host's inventory record names, bytes; 0: none."""
    var memory_modules: UInt32
    """The populated memory slots the inventory names; 0: none."""
    var confirmed: Bool
    """Whether an operator rebaselined the host."""
    var high: Capacity
    """The high-water marks since the last rebaseline."""
    var last: Capacity
    """The last report judged (or kept, while the baseline is not judged)."""
    var boot_id: String
    """The boot of the last report."""
    var boot_first_unix: UInt64
    """When the coordinator first had a report of that boot, by its own clock."""
    var open: List[Open]
    """The `capacity_short` assertions not yet ended."""

    def __init__(out self):
        """A host with nothing kept (the Rust's `Default`)."""
        self.installed_memory_bytes = 0
        self.memory_modules = 0
        self.confirmed = False
        self.high = Capacity()
        self.last = Capacity()
        self.boot_id = String()
        self.boot_first_unix = 0
        self.open = List[Open]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.installed_memory_bytes == other.installed_memory_bytes
            and self.memory_modules == other.memory_modules
            and self.confirmed == other.confirmed
            and self.high == other.high
            and self.last == other.last
            and self.boot_id == other.boot_id
            and self.boot_first_unix == other.boot_first_unix
            and self.open == other.open
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("HostBaseline ", self.to_json())

    def to_json(self) -> String:
        """The document a baseline is kept as: compact JSON, every object's keys sorted, as `serde_json::json!(baseline)` writes
        it."""
        var w = ObjectWriter(True)
        w.put_u64("installed_memory_bytes", self.installed_memory_bytes)
        w.put_u32("memory_modules", self.memory_modules)
        w.put_bool("confirmed", self.confirmed)
        w.put("high", self.high.to_value())
        w.put("last", self.last.to_value())
        w.put_string("boot_id", self.boot_id)
        w.put_u64("boot_first_unix", self.boot_first_unix)
        var open = List[JsonValue]()
        for i in range(len(self.open)):
            open.append(self.open[i].to_value())
        w.put("open", json_array(open^))
        return write_text(w^.build())

    @staticmethod
    def from_json(text: String) raises JsonError -> HostBaseline:
        """The baseline a document holds: every field is optional and reads as its default when the document lacks it, and a
        key this release does not know is ignored."""
        var fields = String(
            "installed_memory_bytes? memory_modules? confirmed? high? last? boot_id? boot_first_unix? open?"
        )
        var obj = struct_object(parse_document(text), "struct HostBaseline", fields, True)
        var out = HostBaseline()
        out.installed_memory_bytes = u64_or(obj, "installed_memory_bytes", 0, True)
        out.memory_modules = u32_or(obj, "memory_modules", 0, True)
        out.confirmed = bool_or(obj, "confirmed", False, True)
        var high = member(obj, "high", True)
        if high:
            out.high = Capacity.of_value(high.value())
        var last = member(obj, "last", True)
        if last:
            out.last = Capacity.of_value(last.value())
        out.boot_id = string_or(obj, "boot_id", String(), True)
        out.boot_first_unix = u64_or(obj, "boot_first_unix", 0, True)
        var open = member(obj, "open", True)
        if open:
            var elements = read_array(open.value())
            for i in range(len(elements)):
                out.open.append(Open.of_value(elements[i]))
        return out^
