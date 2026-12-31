# =============================================================================
# inventory.mojo -- the host inventory's record and the approval that used it.
# =============================================================================
#
# The port of the data and the serde form of crates/hostkeeper-coordinator/src/inventory.rs (`InventoryRecord`) and of
# crates/hostkeeper-coordinator/src/inventory_window.rs (`RecordUse`, the approval that used a record). Both deny unknown
# fields. A record's `platform` is `#[serde(skip)]`: never written to JSON and never read from it (the Postgres store
# keeps it in a column of its own), so `from_json` leaves it none and `to_json` leaves it out.
#
# Not ported, because the store does not call them: the limits `MAX_RECORDS`, `MAX_DATA_MACS`, `MAX_PAGE` and the
# window defaults, `RecordWindow` and `WindowAboveMax` (the coordinator's flags), `InventoryRecord::group`, `macs`,
# `matches`, `matches_exactly`, `describe` and `state_at`, `InventoryMatch`, `match_claims`, `contests`, `RecordIndex`,
# `mark_used`, and the operator calls (`AddRecord`, `UpdateRecord`, `OpenRecord`, `RemoveRecord`, `ListRecords`): all
# service logic over enrollment claims.
# =============================================================================

from json import JsonValue

from hostkeeper_config.platform import Platform

from hostkeeper_coordinator_store._debug import debug_list, debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    field_names,
    json_strings,
    member,
    present,
    read_string_list,
    req_string,
    req_u64,
    string_or,
    struct_object,
    u64_or,
)


struct RecordUse(Copyable, Equatable, Movable, Writable):
    """The approval that used a record, as the ops state keeps it."""

    var request_id: String
    """The request the coordinator approved by the record: its id, 64 hex digits."""
    var at_unix: UInt64
    """When it approved it, in unix seconds."""

    def __init__(out self, var request_id: String, at_unix: UInt64):
        self.request_id = request_id^
        self.at_unix = at_unix

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The use `value` spells: both fields required, an unknown member refused."""
        var fields = String("request_id at_unix")
        var obj = struct_object(value, "struct RecordUse", fields, strict)
        deny_unknown(obj, field_names(fields))
        var request_id = req_string(obj, "request_id", strict)
        var at_unix = req_u64(obj, "at_unix", strict)
        return Self(request_id^, at_unix)

    def to_json(self) -> JsonValue:
        """The use as serde writes it."""
        var w = ObjectWriter(False)
        w.put_string("request_id", self.request_id)
        w.put_u64("at_unix", self.at_unix)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.request_id == other.request_id and self.at_unix == other.at_unix

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("RecordUse { request_id: ", debug_str(self.request_id), ", at_unix: ", self.at_unix, " }")


struct InventoryRecord(Copyable, Equatable, Movable, Writable):
    """One server the operator recorded, as the ops state keeps it. An empty text is "none"."""

    var host_id: String
    """The host id the server is meant to enroll as."""
    var role: String
    """The role it is meant for; from a coordinator that holds host groups, its group's name."""
    var host_group: String
    """The host group it is meant for; empty when it names none."""
    var data_macs: List[String]
    """The MACs of its data interfaces."""
    var bmc_mac: String
    """The MAC of its BMC."""
    var serial: String
    """Its serial number."""
    var notes: String
    """Free text."""
    var by: String
    """The name of the operator token that added it."""
    var at_unix: UInt64
    """When it was added, in unix seconds."""
    var approve_until_unix: UInt64
    """The end of the record's approval window, in unix seconds; 0 for a record with no window."""
    var used: Optional[RecordUse]
    """The approval that used the record, once the coordinator approved a request by it."""
    var platform: Optional[Platform]
    """The platform to install it as by network boot; never in the JSON (`#[serde(skip)]`)."""

    def __init__(
        out self,
        var host_id: String,
        var role: String,
        var host_group: String,
        var data_macs: List[String],
        var bmc_mac: String,
        var serial: String,
        var notes: String,
        var by: String,
        at_unix: UInt64,
        approve_until_unix: UInt64,
        var used: Optional[RecordUse],
        var platform: Optional[Platform],
    ):
        self.host_id = host_id^
        self.role = role^
        self.host_group = host_group^
        self.data_macs = data_macs^
        self.bmc_mac = bmc_mac^
        self.serial = serial^
        self.notes = notes^
        self.by = by^
        self.at_unix = at_unix
        self.approve_until_unix = approve_until_unix
        self.used = used^
        self.platform = platform^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The record `value` spells: `host_id`, `by` and `at_unix` required, the rest optional, an unknown member
        refused (`platform` among them: it is never in the JSON)."""
        var fields = String(
            "host_id role? host_group? data_macs? bmc_mac? serial? notes? by at_unix approve_until_unix? used?"
        )
        var obj = struct_object(value, "struct InventoryRecord", fields, strict)
        deny_unknown(obj, field_names(fields.replace("?", "")))
        var host_id = req_string(obj, "host_id", strict)
        var role = string_or(obj, "role", String(), strict)
        var host_group = string_or(obj, "host_group", String(), strict)
        var macs = List[String]()
        var listed = member(obj, "data_macs", strict)
        if listed:
            macs = read_string_list(listed.take())
        var bmc_mac = string_or(obj, "bmc_mac", String(), strict)
        var serial = string_or(obj, "serial", String(), strict)
        var notes = string_or(obj, "notes", String(), strict)
        var by = req_string(obj, "by", strict)
        var at_unix = req_u64(obj, "at_unix", strict)
        var approve_until = u64_or(obj, "approve_until_unix", 0, strict)
        var used = Optional[RecordUse]()
        var found = present(obj, "used", strict)
        if found:
            used = Optional[RecordUse](RecordUse.from_json(found.take(), strict))
        return Self(
            host_id^, role^, host_group^, macs^, bmc_mac^, serial^, notes^, by^, at_unix, approve_until, used^,
            Optional[Platform](),
        )

    def to_json(self) -> JsonValue:
        """The record as serde writes it: each field in declaration order, the optional ones left out when empty, zero or
        none; the platform never."""
        var w = ObjectWriter(False)
        w.put_string("host_id", self.host_id)
        if self.role != "":
            w.put_string("role", self.role)
        if self.host_group != "":
            w.put_string("host_group", self.host_group)
        w.put_unless_empty("data_macs", json_strings(self.data_macs))
        if self.bmc_mac != "":
            w.put_string("bmc_mac", self.bmc_mac)
        if self.serial != "":
            w.put_string("serial", self.serial)
        if self.notes != "":
            w.put_string("notes", self.notes)
        w.put_string("by", self.by)
        w.put_u64("at_unix", self.at_unix)
        if self.approve_until_unix != 0:
            w.put_u64("approve_until_unix", self.approve_until_unix)
        if self.used:
            w.put("used", self.used.value().to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.role == other.role
            and self.host_group == other.host_group
            and self.data_macs == other.data_macs
            and self.bmc_mac == other.bmc_mac
            and self.serial == other.serial
            and self.notes == other.notes
            and self.by == other.by
            and self.at_unix == other.at_unix
            and self.approve_until_unix == other.approve_until_unix
            and self.used == other.used
            and self.platform == other.platform
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "InventoryRecord { host_id: ", debug_str(self.host_id), ", role: ", debug_str(self.role),
            ", host_group: ", debug_str(self.host_group), ", data_macs: ", debug_list(self.data_macs),
            ", bmc_mac: ", debug_str(self.bmc_mac), ", serial: ", debug_str(self.serial), ", notes: ",
            debug_str(self.notes), ", by: ", debug_str(self.by), ", at_unix: ", self.at_unix,
            ", approve_until_unix: ", self.approve_until_unix, " }",
        )
