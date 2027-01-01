# =============================================================================
# test_desired_store.mojo -- the desired state: its reader, the request of a `POST /v1/desired`, and the store that keeps it.
# =============================================================================
#
# Ports the cases of crates/hostkeeper-coordinator/src/desired_tests.rs and desired_dropped_tests.rs that need no file and no
# coordinator: `a_desired_state_reads_every_limit_and_defaults_the_rest`, `a_desired_state_that_is_not_one_is_refused`,
# `the_desired_state_survives_a_restart`, `a_state_that_cannot_be_written_is_not_set`,
# `a_request_names_its_service_and_only_defined_services_are_known`, `a_request_without_service_needs_a_legacy_service`,
# `the_map_form_keeps_each_service_apart_across_a_restart`, `the_format_role_names_are_the_ones_of_the_file_format`,
# `every_earlier_desired_body_reads_to_the_same_limits`, `an_unknown_role_key_from_deploy_farm_is_dropped`,
# `a_limits_key_no_service_names_is_refused_with_the_key_named`,
# `a_body_with_min_up_missing_or_short_is_accepted_and_written_with_both_keys`, `a_malformed_role_name_in_a_body_is_refused`,
# `the_dropped_roles_are_named_sorted_and_once` and `a_dropped_limit_is_a_warning_naming_the_roles`.
#
# Differences from the Rust tests. (1) Mojo has no byte slice: a body is a `String`. (2) A store is opened on the fake backend,
# which holds what was committed (a store "opened again" is the `open` of `DesiredStore` on a copy of the fake); the state file's
# text is `desired_file`'s, tested in test_types_desired_file.mojo. (3) The frozen readers of the build before (`Frozen`,
# `FrozenMaxUpdating`) are the texts they give for each body, written out below as the old structs print them. (4) `a_dropped_limit_is_a_warning_naming_the_roles`
# asserts the roles and the service the warning is built from (`Requested.dropped`, `Requested.service`): Mojo has no seam to read
# the log line. (5) `a_request_names_its_service_and_only_defined_services_are_known` and the others that name the services use
# `hostkeeper_decide.testing.kbf_services` (the recorded kbf definition: the roles frontend, storage, daemon and mac-daemon) as
# the Rust `testutil::kbf_services` is.
# Added, because desired.rs and desired_edit.rs have no Rust unit test of the store's own methods outside the crate's service tests:
# `a_record_that_names_a_release_is_kept_in_the_registry_and_the_same_record_again_writes_nothing`,
# `a_store_that_keeps_write_records_raises_the_generation_of_every_set`, `a_write_that_asks_for_a_generation_is_refused_when_it_is_not_the_services`,
# `a_write_that_asks_for_a_record_is_refused_by_a_store_that_keeps_none`, `a_staged_desired_state_commits_whole_or_not_at_all`.
# Not ported, with the reason: `the_state_file_is_replaced_whole_and_leaves_nothing_behind`, `a_symlink_at_the_temporary_name_is_not_followed`,
# `a_temporary_name_that_cannot_be_cleared_fails_the_set`, `a_state_file_that_cannot_be_read_back_refuses_to_start`,
# `the_directory_of_a_bare_file_name_is_the_working_directory`, `a_state_file_of_an_earlier_build_is_kbfs_state`,
# `while_kbf_is_the_only_service_the_file_is_the_old_format`, `a_lone_service_other_than_kbf_is_written_in_the_map_form`,
# `a_map_file_that_is_not_a_map_of_states_refuses_to_start`, `a_single_state_file_needs_a_legacy_service_and_a_map_file_does_not`,
# `the_single_form_is_the_legacy_services_alone`, `a_kbf_only_write_is_byte_identical_and_read_by_the_frozen_reader` (the file's single
# or map form, its temporary file and its directory sync: the files backend, Decision D5; the text of the file is `desired_file`'s) and
# `deploy_farms_body_is_accepted_for_a_service_without_a_storage_role`, `a_body_needs_no_min_up_for_any_service`,
# `a_no_min_up_body_is_written_with_the_legacy_minimums`, `the_answer_names_the_dropped_roles_and_is_unchanged_without_any` (they
# drive the coordinator's `set_desired`, the fleet package's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import write_text
from hostkeeper_coordinator_store.desired import Desired, Held as DesiredHeld
from hostkeeper_coordinator_store.desired_store import DesiredStore, KeepAll, Recorded
from hostkeeper_coordinator_store.errors import DesiredError, StoreError
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.registry import Release
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.role_limits import FORMAT_MIN_UP, FORMAT_ROLES, MAX_COUNT
from hostkeeper_coordinator_store.write_record import WriteAsk, WriteError, WriteId
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.testing import LEGACY, kbf_services

def _full() -> String:
    return String(
        '{"version":"0.1.9+gabcdefabcdef-2",'
        '"max_updating":{"frontend":1,"storage":2,"daemon":3,"mac-daemon":4},'
        '"min_up":{"storage":3,"frontend":2}}'
    )


def _small() -> String:
    return String('{"version":"1.0","min_up":{"storage":1,"frontend":1}}')


def _partial() -> String:
    return String('{"version":"1.0","max_updating":{"daemon":7},"min_up":{"storage":1,"frontend":1}}')


def _with_builder() -> String:
    return String(
        '{"version":"1.0","max_updating":{"builder":3,"daemon":1},"min_up":{"storage":1,"frontend":1,"builder":2}}'
    )


def _without_builder() -> String:
    return String('{"version":"1.0","max_updating":{"daemon":1},"min_up":{"storage":1,"frontend":1}}')


def _legacy() -> Optional[String]:
    return Optional[String](String(LEGACY))


def _parse(body: String) raises DesiredError -> Desired:
    return Desired.parse(body)


def _compact(desired: Desired) -> String:
    """The state as serde writes it: what the build before's structs print for the same body."""
    return write_text(desired.to_json())


def _limits(desired: Desired, role_names: List[String]) -> String:
    """The `max_updating` of each of `role_names`, joined with a comma."""
    var out: List[String] = []
    for role in role_names:
        out.append(String(desired.max_updating.max_updating_of(role)))
    return String(",").join(out)


def _kind_of(body: String) -> UInt8:
    """The kind of the error a body is refused with; 255 when it is read."""
    try:
        _ = Desired.parse(body)
    except why:
        return why.kind
    return 255


def _request_kind(body: String, services: Services, legacy: Optional[String]) -> UInt8:
    try:
        _ = Desired.parse_request_for(body, services, legacy)
    except why:
        return why.kind
    return 255


def _with_pool() raises -> Services:
    """The kbf definition and a `pool` service with the one role `builder`."""
    var services = kbf_services()
    var roles: List[String] = []
    roles.append(String("builder"))
    services.put(ServiceDef(String("pool"), roles^))
    return services^


def _hex() -> String:
    var out = String()
    for _ in range(32):
        out += "ab"
    return out^


def _released(version: String) raises -> Desired:
    """A state of `version` that names the package digest of its release."""
    return _parse(
        String('{"version":"')
        + version
        + '","min_up":{"storage":1,"frontend":1},"release_digest":"'
        + _hex()
        + '"}'
    )


# Catches: a desired state read with other values than it was written with (each limit is per role and `mac-daemon` is spelled
# with the hyphen), and limits left out not falling back to the defaults (1, 1, 2, 2).
def test_a_desired_state_reads_every_limit_and_defaults_the_rest() raises:
    var roles = FORMAT_ROLES()
    var d = _parse(_full())
    assert_equal(_limits(d, roles), "1,2,3,4")
    assert_equal(d.min_up.min_up_of("storage"), 3)
    assert_equal(d.min_up.min_up_of("frontend"), 2)
    assert_equal(d.version.as_str(), "0.1.9+gabcdefabcdef-2")
    assert_equal(_limits(_parse(_small()), roles), "1,1,2,2")
    assert_equal(_limits(_parse(_partial()), roles), "1,1,7,2")


# Catches: a desired state accepted that the host-side rule or the schema refuses: a version with a shell word or an option, a
# missing minimum, an unknown field (a URL for the release, say), a count over the cap, a negative count, and text that is no
# JSON. A limit key that is no role name is refused in `a_malformed_role_name_in_a_body_is_refused`.
def test_a_desired_state_that_is_not_one_is_refused() raises:
    var over = String('{"version":"1.0","min_up":{"storage":') + String(MAX_COUNT + 1) + ',"frontend":1}}'
    var at_cap = String('{"version":"1.0","min_up":{"storage":') + String(MAX_COUNT) + ',"frontend":1}}'
    assert_equal(_kind_of(at_cap), 255)
    assert_equal(_kind_of(over), DesiredError.COUNT)
    var max_over = (
        String('{"version":"1.0","max_updating":{"mac-daemon":')
        + String(MAX_COUNT + 1)
        + '},"min_up":{"storage":1,"frontend":1}}'
    )
    assert_equal(_kind_of(max_over), DesiredError.COUNT)
    var bad: List[String] = [
        '{"version":"-1","min_up":{"storage":1,"frontend":1}}',
        '{"version":"1.0;id","min_up":{"storage":1,"frontend":1}}',
        '{"version":"1.0"}',
        '{"min_up":{"storage":1,"frontend":1}}',
        '{"version":"1.0","min_up":{"storage":1,"frontend":1},"url":"https://x.example"}',
        '{"version":"1.0","min_up":{"storage":-1,"frontend":1}}',
        "not json",
        "",
    ]
    for body in bad:
        assert_equal(_kind_of(body), DesiredError.MALFORMED, body)
    assert_true(String(DesiredError.count()).find("10000").or_else(-1) >= 0)


# Catches: the desired state lost by a restart: a state set is read back, equal, by a store opened on what the backend holds,
# and a second set replaces the first; a store on a backend that holds nothing has none.
def test_the_desired_state_survives_a_restart() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    assert_false(store.get(String(LEGACY)))
    var first = _parse(_full())
    store.set(String(LEGACY), first.copy())
    assert_true(store.get(String(LEGACY)).value() == first)
    var again = DesiredStore[Fake].open(fake.copy())
    assert_true(again.get(String(LEGACY)).value() == first)
    var second = _parse(String('{"version":"1.0","min_up":{"storage":1,"frontend":1}}'))
    again.set(String(LEGACY), second.copy())
    assert_true(DesiredStore[Fake].open(fake.copy()).get(String(LEGACY)).value() == second)


# Catches: a state that cannot be written changing the state in memory (the answer to CI would say the state was set while a
# restart would lose it), and the failure not being an error.
def test_a_state_that_cannot_be_written_is_not_set() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    fake.fail()
    var refused = False
    var full = _parse(_full())
    try:
        store.set(String(LEGACY), full^)
    except why:
        refused = why.kind == StoreError.IO
    assert_true(refused)
    assert_false(store.get(String(LEGACY)))
    assert_equal(fake.commits(), 0)
    assert_true(fake.desired() == DesiredHeld())


# Catches: the optional `service` of a `POST /v1/desired` body mishandled: absent and an explicit `kbf` must give the same service
# and state, any other name is refused as an unknown service, a `service` that is not text or a body that is not an object is
# malformed, and a count over the cap is still refused with a service named.
def test_a_request_names_its_service_and_only_defined_services_are_known() raises:
    var plain = Desired.parse_request_for(_small(), kbf_services(), _legacy())
    var named = Desired.parse_request_for(
        '{"service":"kbf","version":"1.0","min_up":{"storage":1,"frontend":1}}', kbf_services(), _legacy()
    )
    assert_equal(plain.service, named.service)
    assert_true(plain.desired == named.desired)
    assert_equal(plain.service, String(LEGACY))
    assert_true(plain.desired == _parse(_small()))
    var other = String('{"service":"other","version":"1.0","min_up":{"storage":1,"frontend":1}}')
    assert_equal(_request_kind(other, kbf_services(), _legacy()), DesiredError.UNKNOWN_SERVICE)
    assert_true(String(DesiredError.unknown_service()).find("service").or_else(-1) >= 0)
    var bad: List[String] = [
        '{"service":7,"version":"1.0","min_up":{"storage":1,"frontend":1}}',
        '{"service":"kbf","min_up":{"storage":1,"frontend":1}}',
        '{"service":"kbf","version":"1.0","min_up":{"storage":1,"frontend":1},"x":1}',
        "[]",
        "",
    ]
    for body in bad:
        assert_equal(_request_kind(body, kbf_services(), _legacy()), DesiredError.MALFORMED, body)
    assert_equal(_request_kind('{"version":"1.0","min_up":{"storage":1}}', kbf_services(), _legacy()), 255)
    var over = (
        String('{"service":"kbf","version":"1.0","min_up":{"storage":')
        + String(MAX_COUNT + 1)
        + ',"frontend":1}}'
    )
    assert_equal(_request_kind(over, kbf_services(), _legacy()), DesiredError.COUNT)
    # A state file's own shape does not take a `service`.
    assert_equal(_kind_of(other), DesiredError.MALFORMED)


# Catches: a body without `service` being given a service when the coordinator has no legacy service (it would set a state no one
# asked for): it is refused as malformed with the Rust words, and the same body with `service` named is read.
def test_a_request_without_service_needs_a_legacy_service() raises:
    var none = Optional[String]()
    var refused = String()
    try:
        _ = Desired.parse_request_for(_small(), kbf_services(), none)
    except why:
        refused = String(why)
    assert_equal(refused, "the desired state is malformed: service is required")
    var named = '{"service":"kbf","version":"1.0","min_up":{"storage":1,"frontend":1}}'
    assert_equal(Desired.parse_request_for(named, kbf_services(), none).service, "kbf")
    assert_equal(Desired.parse_request_for(_small(), kbf_services(), Optional[String]("kbf")).service, "kbf")


# Catches: the map form (written once a second service exists) losing a service on a set of another one, or not surviving a
# restart: both services read back from a store opened again, and a set of one leaves the other as it was.
def test_the_map_form_keeps_each_service_apart_across_a_restart() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    var kbf = _parse(_full())
    var other = _parse(_small())
    store.set(String(LEGACY), kbf.copy())
    store.set("other", other.copy())
    var again = DesiredStore[Fake].open(fake.copy())
    assert_true(again.get(String(LEGACY)).value() == kbf)
    assert_true(again.get("other").value() == other)
    var newer = _parse(String('{"version":"3.0","min_up":{"storage":1,"frontend":1}}'))
    again.set(String(LEGACY), newer.copy())
    assert_true(again.get("other").value() == other)
    assert_equal(len(again.all()), 2)
    assert_true(again.get(String(LEGACY)).value() == newer)


# Catches: the spelling or order of the role names of the file format drifting: every list in the coordinator's output follows
# `FORMAT_ROLES`, and the written `min_up` names `FORMAT_MIN_UP` first, which the last kbf coordinator requires. (That a role no
# definition names is never ordered is `decide_tests`.)
def test_the_format_role_names_are_the_ones_of_the_file_format() raises:
    assert_equal(String(",").join(FORMAT_ROLES()), "frontend,storage,daemon,mac-daemon")
    assert_equal(String(",").join(FORMAT_MIN_UP()), "storage,frontend")


# Catches: a body of an earlier build read to other limits (a default of 1, 1, 2, 2 lost, `mac-daemon` spelled another way, the
# two minimums swapped), or echoed in another key order: each body reads to the text the old structs give it.
def test_every_earlier_desired_body_reads_to_the_same_limits() raises:
    assert_equal(
        _compact(_parse(_full())),
        '{"version":"0.1.9+gabcdefabcdef-2","max_updating":{"frontend":1,"storage":2,"daemon":3,"mac-daemon":4},'
        '"min_up":{"storage":3,"frontend":2}}',
    )
    assert_equal(
        _compact(_parse(_small())),
        '{"version":"1.0","max_updating":{"frontend":1,"storage":1,"daemon":2,"mac-daemon":2},'
        '"min_up":{"storage":1,"frontend":1}}',
    )
    assert_equal(
        _compact(_parse(_partial())),
        '{"version":"1.0","max_updating":{"frontend":1,"storage":1,"daemon":7,"mac-daemon":2},'
        '"min_up":{"storage":1,"frontend":1}}',
    )


# Catches: a limits key for a role the service does not have refused (deploy-farm sends the same body for every service), or kept
# in the stored state where an earlier build would refuse the file: with a service that has a `builder` role defined, kbf's request
# naming it is accepted, the key is dropped and the state is still the old format.
def test_an_unknown_role_key_from_deploy_farm_is_dropped() raises:
    var body = String(
        '{"version":"1.0","max_updating":{"builder":3,"daemon":1},"min_up":{"storage":1,"frontend":1,"builder":2}}'
    )
    var got = Desired.parse_request_for(body, _with_pool(), _legacy())
    assert_equal(got.service, String(LEGACY))
    var text = _compact(got.desired)
    assert_equal(text.find("builder").or_else(-1), -1)
    assert_equal(
        text,
        '{"version":"1.0","max_updating":{"frontend":1,"storage":1,"daemon":1,"mac-daemon":2},'
        '"min_up":{"storage":1,"frontend":1}}',
    )


# Catches: a typo in a limits key silently losing the limit: a key that is neither a legacy name nor a role of any defined service
# is refused, naming the key, in either map; a key of a role some service has is not.
def test_a_limits_key_no_service_names_is_refused_with_the_key_named() raises:
    var in_min = String('{"version":"1.0","min_up":{"storage":1,"frontend":1,"storge":2}}')
    var in_max = String('{"version":"1.0","max_updating":{"frontned":2},"min_up":{"storage":1,"frontend":1}}')
    var bodies: List[String] = [in_min, in_max]
    var keys: List[String] = ["storge", "frontned"]
    var maps: List[String] = ["min_up", "max_updating"]
    for i in range(2):
        var why = String()
        try:
            _ = Desired.parse_request_for(bodies[i], _with_pool(), _legacy())
        except e:
            why = String(e)
        assert_equal(why, "the desired state is malformed: " + maps[i] + ": " + keys[i] + " is no role of any service")
    var builder = String('{"version":"1.0","min_up":{"storage":1,"frontend":1,"builder":2}}')
    assert_equal(_request_kind(builder, _with_pool(), _legacy()), 255)


# Catches: the minimums kbf required of its own body still required: a body without them is accepted, kept as sent and written with
# both format keys (0 when unset), which the last kbf coordinator needs.
def test_a_body_with_min_up_missing_or_short_is_accepted_and_written_with_both_keys() raises:
    var bodies: List[String] = [
        '{"version":"1.0"}',
        '{"version":"1.0","min_up":{}}',
        '{"version":"1.0","min_up":{"storage":1}}',
        '{"version":"1.0","min_up":{"frontend":1}}',
        '{"service":"kbf","version":"1.0","min_up":{"frontend":1}}',
    ]
    var storage: List[Int] = [0, 0, 1, 0, 0]
    var frontend: List[Int] = [0, 0, 0, 1, 1]
    for i in range(len(bodies)):
        var got = Desired.parse_request_for(bodies[i], kbf_services(), _legacy())
        assert_equal(got.service, String(LEGACY))
        assert_equal(got.desired.min_up.min_up_of("storage"), UInt32(storage[i]), bodies[i])
        assert_equal(got.desired.min_up.min_up_of("frontend"), UInt32(frontend[i]), bodies[i])
        var want = String('"min_up":{"storage":') + String(storage[i]) + ',"frontend":' + String(frontend[i]) + "}}"
        assert_true(_compact(got.desired).endswith(want), bodies[i])
        var fake = Fake()
        var store = DesiredStore[Fake].open(fake.copy())
        store.set(got.service, got.desired.copy())
        assert_equal(_compact(fake.desired().desired.get(got.service).value()), _compact(got.desired))


# Catches: a role name that is no role name accepted as a key: upper case, a space, a leading hyphen, nothing and 33 bytes are
# refused in either limits map.
def test_a_malformed_role_name_in_a_body_is_refused() raises:
    var long = String()
    for _ in range(33):
        long += "a"
    var names: List[String] = ["Cache", "a b", "-x", "", long]
    for name in names:
        var in_max = (
            String('{"version":"1.0","max_updating":{"')
            + name
            + '":1},"min_up":{"storage":1,"frontend":1}}'
        )
        var in_min = String('{"version":"1.0","min_up":{"storage":1,"frontend":1,"') + name + '":1}}'
        assert_equal(_request_kind(in_max, kbf_services(), _legacy()), DesiredError.MALFORMED, in_max)
        assert_equal(_request_kind(in_min, kbf_services(), _legacy()), DesiredError.MALFORMED, in_min)


# The names come back sorted and once each, for roles dropped from both maps, and none for a body that keeps every limit.
def test_the_dropped_roles_are_named_sorted_and_once() raises:
    var body = String(
        '{"version":"1.0","max_updating":{"zed":1,"builder":3},"min_up":{"storage":1,"frontend":1,"builder":2,"zed":1}}'
    )
    var services = _with_pool()
    var zed: List[String] = []
    zed.append(String("zed"))
    services.put(ServiceDef(String("other"), zed^))
    var got = Desired.parse_request_noting(body, services, _legacy())
    assert_equal(String(",").join(got.dropped), "builder,zed")
    var none = Desired.parse_request_noting(_without_builder(), services, _legacy())
    assert_equal(len(none.dropped), 0)


# A drop is a warning naming the service and the roles: here the data the warning is built from, which a body that drops nothing
# leaves empty.
def test_a_dropped_limit_is_a_warning_naming_the_roles() raises:
    var kept = Desired.parse_request_noting(_without_builder(), _with_pool(), _legacy())
    assert_equal(len(kept.dropped), 0)
    var dropped = Desired.parse_request_noting(_with_builder(), _with_pool(), _legacy())
    assert_equal(String(",").join(dropped.dropped), "builder")
    assert_equal(dropped.service, "kbf")


# Proves: a record that names a release (a package digest) keeps the version and its digest in the service's registry in the same
# commit as the state, and the same record again, with nothing new in the state or the registry, writes nothing.
# Catches: a registry that is not written with the state (a crash would keep a version no digest names), and a set that commits
# when nothing changed.
def test_a_record_that_names_a_release_is_kept_in_the_registry_and_the_same_record_again_writes_nothing() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    var done = store.record(String(LEGACY), _released("1.0"), KeepAll())
    assert_true(done == Recorded.WRITTEN)
    assert_equal(fake.commits(), 1)
    var digests = store.digests(String(LEGACY))
    assert_equal(len(digests), 1)
    assert_true(digests.get(Version.parse("1.0")).value().kind == Release.PACKAGE)
    assert_true(fake.desired().digests.get(String(LEGACY)).value() == digests)

    var again = store.record(String(LEGACY), _released("1.0"), KeepAll())
    assert_true(again == Recorded.UNCHANGED)
    assert_equal(fake.commits(), 1)

    var newer = store.record(String(LEGACY), _released("2.0"), KeepAll())
    assert_true(newer == Recorded.WRITTEN)
    assert_equal(len(store.digests(String(LEGACY))), 2)
    assert_equal(len(store.digests("other")), 0)


# Proves: over a backend that keeps write records, every set is written, even one that changes nothing, and raises the service's
# generation by one in the same commit; the record of a change of version names what it replaced.
# Catches: a set that does not count (a writer's `if_generation` would then conflict with itself), and a replaced version lost.
def test_a_store_that_keeps_write_records_raises_the_generation_of_every_set() raises:
    var fake = Fake.keeping_records()
    var store = DesiredStore[Fake].open(fake.copy())
    assert_true(store.keeps_write_records())
    assert_equal(store.write_record(String(LEGACY)).value().generation, 0)
    _ = store.record(String(LEGACY), _parse(_small()), KeepAll())
    _ = store.record(String(LEGACY), _parse(_small()), KeepAll())
    assert_equal(fake.commits(), 2)
    var record = store.write_record(String(LEGACY)).value().copy()
    assert_equal(record.generation, 2)
    assert_false(record.replaced)
    _ = store.record(String(LEGACY), _released("2.0"), KeepAll())
    record = store.write_record(String(LEGACY)).value().copy()
    assert_equal(record.generation, 3)
    assert_equal(record.replaced.value().version.as_str(), "1.0")
    assert_equal(store.write_record("other").value().generation, 0)
    assert_false(DesiredStore[Fake].open(Fake()).write_record(String(LEGACY)))


def _ask(if_generation: Optional[UInt64], id: Optional[String]) raises -> WriteAsk:
    var write_id = Optional[WriteId]()
    if id:
        write_id = Optional[WriteId](WriteId.parse(id.value()))
    return WriteAsk(if_generation, write_id^)


# Proves: a write that names `if_generation` is made only over that generation, under the lock the write is committed under: a
# conflict names both numbers and changes nothing; the write that is made keeps its write id as the last write's.
# Catches: a compare-and-set that lets a write between the check and the commit through, and a conflict that changes the state.
def test_a_write_that_asks_for_a_generation_is_refused_when_it_is_not_the_services() raises:
    var fake = Fake.keeping_records()
    var store = DesiredStore[Fake].open(fake.copy())
    var first = store.record_as(
        String(LEGACY),
        _parse(_small()),
        KeepAll(),
        _ask(Optional[UInt64](0), Optional[String]()),
        Optional[Kept](),
    )
    assert_equal(first.value().generation, 1)

    var text = String()
    var kind = UInt8(255)
    var full = _parse(_full())
    var ask = _ask(Optional[UInt64](0), Optional[String]())
    try:
        _ = store.record_as(String(LEGACY), full^, KeepAll(), ask, Optional[Kept]())
    except why:
        text = String(why)
        kind = why.kind
    assert_equal(kind, WriteError.CONFLICT)
    assert_equal(text, "generation_conflict: the service's generation is 1, not 0")
    assert_true(store.get(String(LEGACY)).value() == _parse(_small()))
    assert_equal(fake.commits(), 1)

    var second = store.record_as(
        String(LEGACY),
        _parse(_full()),
        KeepAll(),
        _ask(Optional[UInt64](1), Optional[String]("write-2")),
        Optional[Kept](),
    )
    assert_equal(second.value().generation, 2)
    assert_equal(second.value().write_id.value().as_str(), "write-2")
    assert_true(store.get(String(LEGACY)).value() == _parse(_full()))


# Proves: a write that asks for a generation or a write id, over a store that keeps no write records, is refused `Unrecorded`
# with nothing changed, and one that asks for nothing is made and answers no record.
# Catches: a precondition silently ignored by a store that cannot honour it.
def test_a_write_that_asks_for_a_record_is_refused_by_a_store_that_keeps_none() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    var asks = List[WriteAsk]()
    asks.append(_ask(Optional[UInt64](0), Optional[String]()))
    asks.append(_ask(Optional[UInt64](), Optional[String]("write-1")))
    for ask in asks:
        var text = String()
        var kind = UInt8(255)
        var small = _parse(_small())
        try:
            _ = store.record_as(String(LEGACY), small^, KeepAll(), ask, Optional[Kept]())
        except why:
            text = String(why)
            kind = why.kind
        assert_equal(kind, WriteError.UNRECORDED)
        assert_equal(text, "the desired-state store keeps no generation or write id")
        assert_false(store.get(String(LEGACY)))
    var made = store.record_as(
        String(LEGACY), _parse(_small()), KeepAll(), _ask(Optional[UInt64](), Optional[String]()), Optional[Kept]()
    )
    assert_false(made)
    assert_true(store.get(String(LEGACY)).value() == _parse(_small()))
    assert_equal(fake.commits(), 1)


# Proves: a desired state staged under the store's lock is committed whole and taken into memory only then; a commit the backend
# refuses leaves memory as it was; a stage that changes nothing commits nothing; and an abandoned stage changes nothing and lets
# the next one begin.
# Catches: a staged state in memory before the commit (a force that fails would leave its version ordered), a stage that commits
# when it changed nothing, and a lock held by a stage that was dropped.
def test_a_staged_desired_state_commits_whole_or_not_at_all() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    store.set(String(LEGACY), _parse(_small()))
    var commits = fake.commits()

    var staged = store.stage(String(LEGACY), _parse(_full()), KeepAll())
    assert_true(staged.part_changed())
    assert_true(store.get(String(LEGACY)).value() == _parse(_small()), "not in memory yet")
    fake.fail()
    var refused = False
    try:
        _ = store.commit_staged(staged^)
    except why:
        refused = why.kind == StoreError.IO
    assert_true(refused)
    assert_true(store.get(String(LEGACY)).value() == _parse(_small()))
    assert_equal(fake.commits(), commits)

    fake.heal()
    staged = store.stage(String(LEGACY), _parse(_full()), KeepAll())
    assert_true(store.commit_staged(staged^) == Recorded.WRITTEN)
    assert_true(store.get(String(LEGACY)).value() == _parse(_full()))
    assert_equal(fake.commits(), commits + 1)

    var same = store.stage(String(LEGACY), _parse(_full()), KeepAll())
    assert_false(same.part_changed())
    assert_true(store.commit_staged(same^) == Recorded.UNCHANGED)
    assert_equal(fake.commits(), commits + 1)

    var abandoned = store.stage(String(LEGACY), _parse(_small()), KeepAll())
    abandoned^.abandon()
    assert_true(store.get(String(LEGACY)).value() == _parse(_full()))
    store.set(String(LEGACY), _parse(_partial()))
    assert_true(store.get(String(LEGACY)).value() == _parse(_partial()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
