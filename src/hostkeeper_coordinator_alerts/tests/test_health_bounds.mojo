# =============================================================================
# test_health_bounds.mojo -- the bounds of a host's health and of a service's health facts, and the checks that refuse a message that
# breaks one (health_bounds.mojo).
# =============================================================================
#
# Ports the tests of crates/hostkeeper-proto/tests/additions_host_health_bounds.rs that the size of the whole does not decide:
# `the_incident_and_the_fullest_health_keep_every_bound`, `each_list_one_over_its_bound_is_refused_by_name`,
# `each_text_one_byte_over_its_bound_is_refused_by_name`, `a_record_with_no_event_id_is_refused`,
# `the_first_bound_broken_is_named`, `the_errors_say_which_bound`, `the_fullest_health_is_six_records_at_every_bound` and
# `a_services_health_facts_keep_their_bounds`, and `the_filesystems_keep_their_bounds` of additions_filesystem_use.rs.
# Not ported here: `the_whole_is_held_to_4096_bytes_encoded` (test_health_size.mojo). Not ported at all: the other tests of
# additions_filesystem_use.rs and of additions_host_health.rs, which hold prost's wire form of the messages (hostkeeper_proto's own
# tests hold the Mojo messages to the Rust bytes).
#
# New: `the_probe_bounds_and_the_expected_sources_are_the_protos` (the constants of crates/hostkeeper-proto/src/lib.rs and health.rs
# that the coordinator's reports keep to).
#
# Differences: the encoded length is proto_codec's (health_bounds.mojo), so a size asserted is measured with `encode_proto`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto

from hostkeeper_proto.agent import ServiceBeat
from hostkeeper_proto.host_health import (
    Baseline,
    BaselineDisk,
    BaselineNic,
    FilesystemUse,
    HardwareEvent,
    HostHealth,
    MemoryDevice,
    ServiceRestarts,
    SourceState,
    SourceStatus,
)

from hostkeeper_coordinator_fleet.testing import service_beat

from hostkeeper_coordinator_alerts.health_bounds import (
    HealthError,
    MAX_BOOT_ID,
    MAX_CODE,
    MAX_DISK_NAME,
    MAX_DISKS,
    MAX_EVENT_ID,
    MAX_EVENTS,
    MAX_FILESYSTEMS,
    MAX_HEALTH_BODY,
    MAX_HEALTH_BYTES,
    MAX_HEALTH_REASON,
    MAX_LAST_RESULT,
    MAX_LOCATOR,
    MAX_MEMORY_DEVICES,
    MAX_MESSAGE,
    MAX_MOUNT,
    MAX_NIC_NAME,
    MAX_NICS,
    MAX_PROBE_ARGS,
    MAX_PROBE_STEPS,
    MAX_PROBE_TEXT,
    MAX_RAW,
    MAX_SMT,
    MAX_SOURCE,
    MAX_SOURCE_REASON,
    MAX_SOURCES,
    MAX_SUBJECT,
    check_health,
    check_service,
    expected_linux_sources,
    expected_mac_sources,
)
from hostkeeper_coordinator_alerts.testing_health import fullest, incident, record_at_bound, repeat


def _kept(health: HostHealth) raises:
    """Asserts `health` keeps every bound."""
    try:
        check_health(health)
    except e:
        raise Error("refused: " + String(e))


def _refusal(health: HostHealth) raises -> HealthError:
    """The bound `health` breaks; fails when it breaks none."""
    try:
        check_health(health)
    except e:
        return e^
    raise Error("a health that keeps every bound")


def _baseline(mut health: HostHealth) -> Baseline:
    """The baseline of `health`, made empty when it has none."""
    if not health.baseline:
        health.baseline = Optional[Baseline](Baseline(0, List[MemoryDevice](), 0, 0, String(), List[BaselineDisk](), List[BaselineNic]()))
    return health.baseline.value().copy()


def _device(size: Int) -> MemoryDevice:
    """A memory device whose locator is `size` bytes, of an empty slot."""
    return MemoryDevice(repeat("l", size), 0)


def _source_at_bound() -> SourceState:
    """A source state with every text at its bound."""
    return SourceState(
        repeat("s", MAX_SOURCE), SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE), repeat("r", MAX_SOURCE_REASON)
    )


def _event(id: String) -> HardwareEvent:
    var out = record_at_bound(0)
    out.event_id = id.copy()
    out.raw = String()
    out.message = String()
    return out^


def _grown(list: String, n: Int) -> HostHealth:
    """A health whose list `list` holds `n` entries, each small."""
    var health = HostHealth(List[HardwareEvent](), None, String(), 0, False, List[SourceState](), List[FilesystemUse]())
    if list == "events":
        for i in range(n):
            health.events.append(_event("e" + String(i)))
        return health^
    var baseline = Baseline(0, List[MemoryDevice](), 0, 0, String(), List[BaselineDisk](), List[BaselineNic]())
    if list == "baseline.memory_devices":
        for _ in range(n):
            baseline.memory_devices.append(_device(1))
    elif list == "baseline.disks":
        for _ in range(n):
            baseline.disks.append(BaselineDisk(String(), 0, 0))
    elif list == "baseline.nics":
        for _ in range(n):
            baseline.nics.append(BaselineNic(String(), 0))
    elif list == "sources":
        for _ in range(n):
            health.sources.append(SourceState(String(), SourceStatus(0), String()))
    else:
        for _ in range(n):
            health.filesystems.append(FilesystemUse(String(), 0, 0))
    health.baseline = Optional[Baseline](baseline^)
    return health^


# Proves: the incident's health and the fullest health the daemon sends keep every bound, and the fullest, 6 records with every text at
# its bound, is within 4096 bytes encoded; a health of nothing keeps them too.
# Catches: a bound set below what the daemon sends, which would drop every heartbeat's health, and a size bound the fullest exceeds.
def test_the_incident_and_the_fullest_health_keep_every_bound() raises:
    _kept(incident())
    var full = fullest()
    _kept(full)
    assert_true(len(encode_proto(full)) <= MAX_HEALTH_BYTES)
    _kept(HostHealth(List[HardwareEvent](), None, String(), 0, False, List[SourceState](), List[FilesystemUse]()))


# Proves: each list at its bound is taken, and one entry over is refused naming the list, its count and its bound; the lists are small
# enough, entry by entry, that the encoded length is not what refuses them.
# Catches: a list bound off by one, a list named by another list's name, and a count read from the wrong list.
def test_each_list_one_over_its_bound_is_refused_by_name() raises:
    var names: List[String] = [
        "events",
        "baseline.memory_devices",
        "baseline.disks",
        "baseline.nics",
        "sources",
        "filesystems",
    ]
    var bounds = [MAX_EVENTS, MAX_MEMORY_DEVICES, MAX_DISKS, MAX_NICS, MAX_SOURCES, MAX_FILESYSTEMS]
    for i in range(len(names)):
        _kept(_grown(names[i], bounds[i]))
        var refused = _refusal(_grown(names[i], bounds[i] + 1))
        assert_equal(refused, HealthError.too_many(names[i], bounds[i] + 1, bounds[i]))


def _stretched(field: String, n: Int) -> HostHealth:
    """The incident's health with the text `field` made `n` bytes."""
    var health = incident()
    if field == "events.event_id":
        health.events[0].event_id = repeat("i", n)
    elif field == "events.subject":
        health.events[0].subject = repeat("s", n)
    elif field == "events.source":
        health.events[0].source = repeat("e", n)
    elif field == "events.code":
        health.events[0].code = repeat("c", n)
    elif field == "events.message":
        health.events[0].message = repeat("m", n)
    elif field == "events.raw":
        health.events[0].raw = repeat("r", n)
    elif field == "events.about":
        health.events[0].about = repeat("a", n)
    elif field == "baseline.memory_devices.locator":
        var baseline = _baseline(health)
        baseline.memory_devices = List[MemoryDevice]()
        baseline.memory_devices.append(_device(n))
        health.baseline = Optional[Baseline](baseline^)
    elif field == "baseline.smt":
        var baseline = _baseline(health)
        baseline.smt = repeat("t", n)
        health.baseline = Optional[Baseline](baseline^)
    elif field == "baseline.disks.name":
        var baseline = _baseline(health)
        baseline.disks[0].name = repeat("d", n)
        health.baseline = Optional[Baseline](baseline^)
    elif field == "baseline.nics.name":
        var baseline = _baseline(health)
        baseline.nics[0].name = repeat("n", n)
        health.baseline = Optional[Baseline](baseline^)
    elif field == "boot_id":
        health.boot_id = repeat("0", n)
    elif field == "sources.reason":
        health.sources = List[SourceState]()
        health.sources.append(SourceState(String(), SourceStatus(0), repeat("r", n)))
    else:
        health.filesystems = List[FilesystemUse]()
        health.filesystems.append(FilesystemUse(repeat("/", n), 0, 0))
    return health^


# Proves: each text one byte over its bound is refused naming the text, its length and its bound, from a health that keeps every other
# bound; a text at its bound is taken; so are a source state's texts at theirs, and the one byte over in its `source` is refused.
# Catches: a text bound off by one, a text checked against another's bound, and a text named by another's name.
def test_each_text_one_byte_over_its_bound_is_refused_by_name() raises:
    var fields: List[String] = [
        "events.event_id",
        "events.subject",
        "events.source",
        "events.code",
        "events.message",
        "events.raw",
        "events.about",
        "baseline.memory_devices.locator",
        "baseline.smt",
        "baseline.disks.name",
        "baseline.nics.name",
        "boot_id",
        "sources.reason",
        "filesystems.mount",
    ]
    var bounds = [
        MAX_EVENT_ID,
        MAX_SUBJECT,
        MAX_SOURCE,
        MAX_CODE,
        MAX_MESSAGE,
        MAX_RAW,
        MAX_EVENT_ID,
        MAX_LOCATOR,
        MAX_SMT,
        MAX_DISK_NAME,
        MAX_NIC_NAME,
        MAX_BOOT_ID,
        MAX_SOURCE_REASON,
        MAX_MOUNT,
    ]
    for i in range(len(fields)):
        _kept(_stretched(fields[i], bounds[i]))
        var refused = _refusal(_stretched(fields[i], bounds[i] + 1))
        assert_equal(refused, HealthError.too_long(fields[i], bounds[i] + 1, bounds[i]))
    var health = incident()
    health.sources = List[SourceState]()
    health.sources.append(_source_at_bound())
    _kept(health)
    health.sources[0].source += "s"
    assert_equal(_refusal(health), HealthError.too_long("sources.source", MAX_SOURCE + 1, MAX_SOURCE))


# Proves: a record with an empty `event_id` is refused, after the texts' bounds; an empty `about` is a record about nothing, and is
# taken.
# Catches: a record the coordinator could not key in its log taken, and the texts checked after the empty id.
def test_a_record_with_no_event_id_is_refused() raises:
    var health = incident()
    health.events[0].event_id = String()
    assert_equal(_refusal(health), HealthError.empty("events.event_id"))
    health.events[0].raw = repeat("r", MAX_RAW + 1)
    assert_equal(_refusal(health), HealthError.too_long("events.raw", MAX_RAW + 1, MAX_RAW))
    var quiet = incident()
    quiet.events[0].about = String()
    _kept(quiet)


# Proves: the first bound broken is the one named: a list over its count is named before any text, and the texts in the order of the
# fields.
# Catches: a check that names the last bound broken, or a text before a list.
def test_the_first_bound_broken_is_named() raises:
    var health = incident()
    health.events[0].raw = repeat("r", MAX_RAW + 1)
    health.boot_id = repeat("0", MAX_BOOT_ID + 1)
    assert_equal(_refusal(health), HealthError.too_long("events.raw", MAX_RAW + 1, MAX_RAW))
    health.sources = _grown("sources", MAX_SOURCES + 1).sources.copy()
    assert_equal(_refusal(health), HealthError.too_many("sources", MAX_SOURCES + 1, MAX_SOURCES))


# Proves: each error's text says the bound broken, word for word as the Rust's.
# Catches: an error whose text says something other than the bound broken.
def test_the_errors_say_which_bound() raises:
    assert_equal(String(HealthError.too_many("events", 7, 6)), "events holds 7 entries, more than 6")
    assert_equal(String(HealthError.too_long("events.raw", 257, 256)), "events.raw is 257 bytes, more than 256")
    assert_equal(String(HealthError.empty("events.event_id")), "events.event_id is empty")
    assert_equal(String(HealthError.too_large(4097)), "it encodes to 4097 bytes, more than 4096")


# Proves: a record at every bound is one of the fullest health's, and the fullest is what the design counts: 6 such records and a
# baseline with no memory devices.
# Catches: a fullest health that does not hold the most the bounds allow, which would make the size bound prove nothing.
def test_the_fullest_health_is_six_records_at_every_bound() raises:
    var full = fullest()
    assert_equal(len(full.events), MAX_EVENTS)
    assert_equal(full.events[5].event_id, record_at_bound(5).event_id)
    assert_equal(full.events[5].raw, record_at_bound(5).raw)
    assert_equal(len(full.baseline.value().memory_devices), 0)


def _service_at_bound() -> ServiceBeat:
    var beat = service_beat("js-agent", Optional[String]())
    beat.health_reason = Optional[String](repeat("r", MAX_HEALTH_REASON))
    beat.health_body = Optional[String](repeat("b", MAX_HEALTH_BODY))
    beat.restarts = Optional[ServiceRestarts](ServiceRestarts(0, 0, repeat("l", MAX_LAST_RESULT), None))
    return beat^


def _service_refusal(beat: ServiceBeat) raises -> HealthError:
    try:
        check_service(beat)
    except e:
        return e^
    raise Error("a service that keeps every bound")


# Proves: a service with its health reason, body and restarts' last result at their bounds, or with none of them, is taken; each one byte
# over is refused by name, the reason before the body before the last result.
# Catches: a service text checked against another's bound, and the order of the checks.
def test_a_services_health_facts_keep_their_bounds() raises:
    check_service(_service_at_bound())
    check_service(service_beat("js-agent", Optional[String]()))
    var over = _service_at_bound()
    over.restarts = Optional[ServiceRestarts](ServiceRestarts(0, 0, repeat("l", MAX_LAST_RESULT + 1), None))
    assert_equal(
        _service_refusal(over), HealthError.too_long("restarts.last_result", MAX_LAST_RESULT + 1, MAX_LAST_RESULT)
    )
    over.health_body = Optional[String](repeat("b", MAX_HEALTH_BODY + 1))
    assert_equal(_service_refusal(over), HealthError.too_long("health_body", MAX_HEALTH_BODY + 1, MAX_HEALTH_BODY))
    over.health_reason = Optional[String](repeat("r", MAX_HEALTH_REASON + 1))
    assert_equal(
        _service_refusal(over), HealthError.too_long("health_reason", MAX_HEALTH_REASON + 1, MAX_HEALTH_REASON)
    )


# Proves: 8 filesystems and a 32-byte mount are taken, a ninth entry and a 33rd byte refused by name, and 8 filesystems at their bound
# with the incident's health are well within the 4096 bytes.
# Catches: a filesystem bound off by one, and a field whose size takes the room of the records.
def test_the_filesystems_keep_their_bounds() raises:
    var health = incident()
    health.filesystems = List[FilesystemUse]()
    for _ in range(MAX_FILESYSTEMS):
        health.filesystems.append(FilesystemUse(repeat("m", MAX_MOUNT), 18446744073709551615, 18446744073709551615))
    _kept(health)
    assert_true(len(encode_proto(health)) < 1024)
    health.filesystems[0].mount += "m"
    assert_equal(_refusal(health), HealthError.too_long("filesystems.mount", MAX_MOUNT + 1, MAX_MOUNT))
    health.filesystems[0].mount = repeat("m", MAX_MOUNT)
    health.filesystems.append(FilesystemUse(String(), 0, 0))
    assert_equal(_refusal(health), HealthError.too_many("filesystems", MAX_FILESYSTEMS + 1, MAX_FILESYSTEMS))


# Proves: the bounds of a remote login probe and the sources a host is expected to have are the protos' and the design's.
# Catches: a probe bound that drifted from agent.proto's (24 steps, 8 arguments, 4096 bytes), and an expected source dropped or
# renamed.
def test_the_probe_bounds_and_the_expected_sources_are_the_protos() raises:
    assert_equal(MAX_PROBE_STEPS, 24)
    assert_equal(MAX_PROBE_ARGS, 8)
    assert_equal(MAX_PROBE_TEXT, 4096)
    assert_equal(expected_linux_sources(), ["sel", "rasdaemon", "smart", "journal"])
    assert_equal(expected_mac_sources(), ["panic", "diskutil", "thermal", "system_profiler"])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
