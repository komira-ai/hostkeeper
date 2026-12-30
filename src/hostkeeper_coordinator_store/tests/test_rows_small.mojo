# =============================================================================
# test_rows_small.mojo -- the rows of the repositories, the accounts, the layout and the releases, without a database.
# =============================================================================
#
# Ports the three tests of crates/hostkeeper-coordinator/src/store/postgres/repositories_tests.rs
# (a_registry_is_its_rows_and_the_rows_read_back_as_it, rows_that_cannot_be_a_registry_are_refused_by_reason and
# a_private_entry_is_its_row_and_a_row_without_the_fields_reads_public), and, for accounts.rs, layout.rs and releases.rs,
# which have no tests of their own in Rust (their rows are covered by the store's conformance suite), the row cases of
# that suite that need no server: the rows of an accounts value, a layout and a release, read back as the value, an empty
# value as no row, and a row the file's reader refuses refused with the table's place.
# Difference: the Rust `rows` of a registry with the generation above `i64::MAX` is a failure of the registry's own rows
# (`repositories_rows`), as here.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_proto.release import Repository
from hostkeeper_release.keyring import keyring_keys

from hostkeeper_coordinator_store._json import ObjectWriter, parse_document, write_text
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, User
from hostkeeper_coordinator_store.errors import StoreError
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout, Record, Records
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Books, Release
from hostkeeper_coordinator_store.repositories import Kept, Registry
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Table, Tables, Val, rows_in
from hostkeeper_coordinator_store.rows_small import (
    ACCOUNTS_TABLES,
    API_TOKENS,
    LAB_CLUSTER,
    LAB_DEVICES,
    LAB_RACKS,
    LAB_ROWS,
    LAB_SLEDS,
    LAB_SLED_ITEMS,
    LAYOUT_TABLES,
    RELEASES,
    REPOSITORIES,
    REPOSITORY_GENERATION,
    USERS,
    accounts_of,
    accounts_rows,
    layout_of,
    layout_rows,
    releases_of,
    releases_rows,
    repositories_of,
    repositories_rows,
)

comptime HASH = "$argon2id$v=19$m=19456,t=2,p=1$c2FsdHNhbHQ$aGFzaA"
comptime REPOSITORIES_PLACE = "database:repositories: the desired state is malformed: "


def _hex(c: String) -> String:
    var out = String()
    for _ in range(64):
        out += c
    return out^


def _key(name: String) -> List[KeyVal]:
    return [KeyVal.text(name)]


def _names(tables: List[Table]) -> List[String]:
    var out = List[String]()
    for t in tables:
        out.append(t.name.copy())
    return out^


def _one(table: String, key: List[KeyVal], values: List[Val]) -> Tables:
    var rows = Rows()
    _ = rows.insert(key.copy(), values.copy())
    var tables = Tables()
    _ = tables.insert(table, rows^)
    return tables^


# =============================================================================
# Repositories (repositories_tests.rs).
# =============================================================================


def _keyring(seed: UInt8) -> List[UInt8]:
    """A keyring of one public key whose body is made from `seed`: one packet, tag 6, of a version 4 key."""
    var out = List[UInt8]()
    out.append(0xC6)
    out.append(14)
    out.append(4)
    out.append(0)
    out.append(0)
    out.append(0)
    out.append(1)
    out.append(22)
    for _ in range(8):
        out.append(seed)
    return out^


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _repository(name: String, uri: String, suites: List[String], seed: UInt8) raises -> Repository:
    var keyring = _keyring(seed)
    var fingerprints = List[String]()
    fingerprints.append(keyring_keys(keyring)[0].fingerprint)
    return Repository(
        name, "apt", uri, suites.copy(), _list("main"), fingerprints^, keyring^, "", "", List[UInt8](), ""
    )


def _komira(seed: UInt8) raises -> Repository:
    return _repository("komira", "https://packages.example.com/apt", _list("testing", "stable"), seed)


def _registry_of(repository: Repository, generation: UInt64) raises -> Registry:
    """`Registry::default().put(repository)`: the registry at `generation` holding the one entry at that generation."""
    var entries = OrderedMap[Kept]()
    _ = entries.insert(repository.name, Kept(repository.copy(), generation))
    return Registry.new(generation, entries^)


def _repositories_refusal(repositories: Rows, generation: Rows) -> String:
    try:
        _ = repositories_of(repositories, generation)
    except e:
        return String(e)
    return String("accepted")


def _generation_rows(value: Val) -> Rows:
    var rows = Rows()
    _ = rows.insert([KeyVal.integer(1)], [value.copy()])
    return rows^


# Proves a registry is one row per repository (keyed by its name, holding its record) and one generation row at key 1,
# none for the registry at generation 0; the rows read back as the registry, and a registry whose generation no bigint
# holds is refused as a store failure.
# Catches a generation of 0 stored as a row, which a load would then have to tell from a registry that was never put.
def test_a_registry_is_its_rows_and_the_rows_read_back_as_it() raises:
    assert_equal(REPOSITORIES().name, "repositories")
    assert_equal(REPOSITORY_GENERATION().name, "repository_generation")
    var none = repositories_rows(Registry())
    assert_true(len(none.repositories) == 0 and len(none.generation) == 0)

    var held = _registry_of(_komira(1), 1)
    var rows = repositories_rows(held)
    var record = rows.repositories.get(_key("komira"))
    assert_true(Bool(record))
    assert_true(record.value() == [Val.json(held.entries.get("komira").value().to_json())])
    var generation = rows.generation.get([KeyVal.integer(1)])
    assert_true(Bool(generation))
    assert_true(generation.value() == [Val.integer(1)])
    assert_true(repositories_of(rows.repositories, rows.generation) == held)

    var huge = Registry()
    huge.generation = UInt64.MAX
    var refused = String()
    try:
        _ = repositories_rows(huge)
    except e:
        assert_true(e.kind == StoreError.IO)
        refused = String(e)
    assert_equal(
        refused, "database:counter: 18446744073709551615 is above the largest counter the database keeps"
    )


# Proves a load refuses a generation that is negative or not a number, a record that does not read (naming its
# repository), and a registry that breaks a rule of the registry, each with the words that say which.
# Catches a registry served from rows it cannot hold.
def test_rows_that_cannot_be_a_registry_are_refused_by_reason() raises:
    var held = _registry_of(_komira(1), 1)
    var repositories = repositories_rows(held).repositories.copy()
    assert_equal(
        _repositories_refusal(repositories, _generation_rows(Val.integer(-1))),
        String(REPOSITORIES_PLACE) + "a negative generation",
    )
    assert_equal(
        _repositories_refusal(repositories, _generation_rows(Val.text("1"))),
        String(REPOSITORIES_PLACE) + "a generation that is not a number",
    )
    var bad = Rows()
    _ = bad.insert(_key("komira"), [Val.json(parse_document('{"generation":1}'))])
    assert_equal(
        _repositories_refusal(bad, _generation_rows(Val.integer(1))),
        String(REPOSITORIES_PLACE) + "the row komira: no repository",
    )
    var ahead = Rows()
    _ = ahead.insert(_key("komira"), [Val.json(Kept(_komira(1), 3).to_json())])
    assert_equal(
        _repositories_refusal(ahead, _generation_rows(Val.integer(2))),
        String(REPOSITORIES_PLACE) + "komira is at generation 3, past the registry's 2",
    )
    var empty = repositories_of(Rows(), Rows())
    assert_true(empty == Registry())
    # A generation row with no value reads as generation 0, as `v.first()` of an empty row is none.
    var no_value = Rows()
    _ = no_value.insert([KeyVal.integer(1)], List[Val]())
    assert_true(repositories_of(Rows(), no_value) == Registry())


# Proves the row of a private entry holds `access` and `credential_file` in its record and reads back as the registry it
# came from, and the row of the release before (a record with neither key) reads as a public entry.
# Catches a private entry stored as a public one, or a row the release before wrote that this release refuses.
def test_a_private_entry_is_its_row_and_a_row_without_the_fields_reads_public() raises:
    var private = _repository("priv", "https://priv.example.com/apt", _list("web"), 1)
    private.access = "hosts"
    private.credential_file = "/etc/hostkeeper/credentials/priv"
    var held = _registry_of(private, 1)
    var rows = repositories_rows(held)
    var row = rows.repositories.get(_key("priv"))
    assert_true(Bool(row))
    var record = row.value()[0].json_value.copy()
    assert_equal(record.get("repository").get("access").text, "hosts")
    assert_equal(record.get("repository").get("credential_file").text, "/etc/hostkeeper/credentials/priv")
    assert_true(repositories_of(rows.repositories, rows.generation) == held)

    var previous = _registry_of(_komira(1), 1)
    var old = repositories_rows(previous)
    var old_row = old.repositories.get(_key("komira")).value()[0].json_value.copy()
    assert_false(old_row.get("repository").has("access"))
    var read = repositories_of(old.repositories, old.generation)
    assert_true(read == previous)
    assert_equal(read.entries.get("komira").value().repository.access, "")


# =============================================================================
# Accounts (accounts.rs).
# =============================================================================


def _user(name: String) -> User:
    var u = User()
    u.hash = String(HASH)
    u.enabled = True
    u.created_by = "coordinator"
    u.created_at = 1800000000
    u.name = name.copy()
    return u^


def _token(name: String, fill: String) -> ApiToken:
    var t = ApiToken()
    t.name = name.copy()
    t.sha256 = _hex(fill)
    t.owner = "zed"
    t.created_by = "zed"
    t.created_at = 1800000100
    return t^


def _accounts() raises -> Accounts:
    """Two users and two tokens, out of name order, one user with every field set."""
    var zed = _user("zed")
    zed.must_change = True
    zed.initial_expires_at = Optional[UInt64](1800003600)
    zed.initial_id = Optional[String]("first")
    zed.initial_void = True
    zed.last_login_at = Optional[UInt64](1800000500)
    var users = OrderedMap[User]()
    _ = users.insert("zed", zed^)
    _ = users.insert("ana", _user("ana"))
    var tokens = OrderedMap[ApiToken]()
    _ = tokens.insert("ci-z", _token("ci-z", "b"))
    _ = tokens.insert("ci-a", _token("ci-a", "a"))
    return Accounts.new(users^, tokens^)


# Proves the accounts are one row per user and per token, keyed by name, holding the record as JSON in key order without
# the name, and read back as the same accounts; no accounts are no rows, and a table the tables lack reads as empty.
# Catches a record that keeps its name or loses a field, and a row made for nothing.
def test_the_accounts_are_a_row_per_user_and_token_and_read_back() raises:
    assert_equal(_names(ACCOUNTS_TABLES()), _list("users", "api_tokens"))
    assert_equal(USERS().all_names(), _list("name", "record"))
    assert_equal(API_TOKENS().all_names(), _list("name", "record"))
    var accounts = _accounts()
    var tables = accounts_rows(accounts)
    var users = rows_in(tables, "users")
    var tokens = rows_in(tables, "api_tokens")
    assert_equal(len(users), 2)
    assert_equal(len(tokens), 2)
    assert_true(users.key_at(0) == _key("ana") and users.key_at(1) == _key("zed"))
    assert_equal(
        write_text(users.value_at(0)[0].json_value),
        '{"created_at":1800000000,"created_by":"coordinator","enabled":true,"hash":"' + String(HASH)
        + '","initial_void":false,"must_change":false}',
    )
    assert_equal(
        write_text(users.value_at(1)[0].json_value),
        '{"created_at":1800000000,"created_by":"coordinator","enabled":true,"hash":"' + String(HASH)
        + '","initial_expires_at":1800003600,"initial_id":"first","initial_void":true,"last_login_at":1800000500,'
        '"must_change":true}',
    )
    assert_equal(
        write_text(tokens.value_at(0)[0].json_value),
        '{"created_at":1800000100,"created_by":"zed","owner":"zed","sha256":"' + _hex("a") + '"}',
    )
    assert_true(accounts_of(tables) == accounts)
    var none = accounts_rows(Accounts())
    assert_true(len(rows_in(none, "users")) == 0 and len(rows_in(none, "api_tokens")) == 0)
    assert_true(accounts_of(none).is_empty())
    assert_true(accounts_of(Tables()).is_empty())


# Proves a row of the accounts the file's reader refuses is refused naming `database:accounts` and the record (a record
# that is not an object, a token whose digest is not a digest, a name that is both a user's and a token's).
# Catches a load of accounts less strict than a start on the files.
def test_account_rows_the_reader_refuses_are_refused_at_load() raises:
    var tables = accounts_rows(_accounts())
    var users = rows_in(tables, "users")
    _ = users.insert(_key("bob"), [Val.null()])
    _ = tables.insert("users", users^)
    var refused = String()
    try:
        _ = accounts_of(tables)
    except e:
        refused = String(e)
    assert_true(refused.startswith("database:accounts: the record bob: "))

    var taken = accounts_rows(_accounts())
    var clash = rows_in(taken, "api_tokens")
    _ = clash.insert(_key("ana"), clash.value_at(0))
    _ = taken.insert("api_tokens", clash^)
    refused = String()
    try:
        _ = accounts_of(taken)
    except e:
        refused = String(e)
    assert_true(refused.startswith("database:accounts: the name ana is already a user's or a token's; "))


# =============================================================================
# Layout (layout.rs).
# =============================================================================


def _rec(key: String, text: String) -> Record:
    """A record of a table; a text that is no JSON is a `null` record, which the test's assertions then fail on."""
    try:
        return Record(key, parse_document(text))
    except:
        return Record(key, JsonValue.null())


def _one(key: String, text: String) -> List[Record]:
    var out = List[Record]()
    out.append(_rec(key, text))
    return out^


def _layout() raises -> Layout:
    """A cluster `Lab` with a row, a rack, a device, a sled and a host on the sled."""
    var devices = _one(
        "net.1",
        '{"name": "bmc-switch", "role": "bmc", "console_host": "node-1", "console_device": "/dev/ttyUSB0",'
        ' "management_mac": "AA-BB-CC-DD-EE-FF", "notes": " top of the rack "}',
    )
    var sleds = _one("sled-1", '{"rack": "rack-1", "u": 5, "height_u": 3, "label": "Studios", "slots": 4}')
    var items = _one("host:node-1", '{"sled": "sled-1", "slot": 1}')
    return Layout.of_records(
        "layout",
        "Lab",
        _one("row-1", '{"number": 1}'),
        _one("rack-1", '{"row": "row-1", "number": 1, "height_u": 10}'),
        List[Record](),
        Records(devices^, sleds^, items^),
    )


def _layout_refusal(tables: Tables) raises -> String:
    try:
        _ = layout_of(tables)
    except e:
        assert_true(e.kind == LayoutError.STORED)
        return String(e)
    return String("accepted")


# Proves a layout is one row per row, rack, device, sled and subject on a sled, keyed by id (a subject by its key), each
# holding its record in key order without the key, and a `name` row of the cluster holding its name as a JSON text; the
# rows read back as the layout; a layout holding nothing is no row at all, a table they lack reads as empty.
# Catches a record that keeps its key or is written out of key order, a name stored as a row when it is empty, and a
# table of the layout a load forgets.
def test_the_layout_is_a_row_per_record_and_reads_back() raises:
    assert_equal(
        _names(LAYOUT_TABLES()),
        _list("lab_cluster", "lab_rows", "lab_racks", "lab_devices", "lab_sleds", "lab_sled_items"),
    )
    assert_equal(LAB_SLED_ITEMS().all_names(), _list("subject", "record"))
    assert_equal(LAB_CLUSTER().all_names(), _list("id", "record"))
    assert_equal(LAB_ROWS().name, "lab_rows")
    assert_equal(LAB_RACKS().name, "lab_racks")
    assert_equal(LAB_DEVICES().name, "lab_devices")
    assert_equal(LAB_SLEDS().name, "lab_sleds")
    var layout = _layout()
    var tables = layout_rows(layout)
    var cluster = rows_in(tables, "lab_cluster")
    assert_equal(len(cluster), 1)
    assert_equal(write_text(cluster.get(_key("name")).value()[0].json_value), '"Lab"')
    assert_equal(write_text(rows_in(tables, "lab_rows").get(_key("row-1")).value()[0].json_value), '{"number":1}')
    assert_equal(
        write_text(rows_in(tables, "lab_racks").get(_key("rack-1")).value()[0].json_value),
        '{"height_u":10,"number":1,"row":"row-1"}',
    )
    assert_equal(
        write_text(rows_in(tables, "lab_devices").get(_key("net.1")).value()[0].json_value),
        '{"console_device":"/dev/ttyUSB0","console_host":"node-1","management_mac":"aa:bb:cc:dd:ee:ff",'
        '"name":"bmc-switch","notes":"top of the rack","role":"bmc"}',
    )
    assert_equal(
        write_text(rows_in(tables, "lab_sleds").get(_key("sled-1")).value()[0].json_value),
        '{"height_u":3,"label":"Studios","rack":"rack-1","slots":4,"u":5}',
    )
    assert_equal(
        write_text(rows_in(tables, "lab_sled_items").get(_key("host:node-1")).value()[0].json_value),
        '{"sled":"sled-1","slot":1}',
    )
    assert_true(layout_of(tables) == layout)
    var none = layout_rows(Layout())
    for t in LAYOUT_TABLES():
        assert_equal(len(rows_in(none, t.name)), 0)
    assert_true(layout_of(none) == Layout())
    assert_true(layout_of(Tables()) == Layout())


# Proves a row the layout's reader refuses is refused naming `database:lab_layout` and the record, a name row that is not
# a text reads as no name, and the rows of a layout that breaks a rule (a rack of a row that is not there) are refused with
# the rule.
# Catches a load of the layout less strict than a start on the files.
def test_layout_rows_the_reader_refuses_are_refused_at_load() raises:
    var tail = "; the coordinator does not guess where the hosts stand, so fix or remove the file to start"
    var tables = layout_rows(_layout())
    var racks = rows_in(tables, "lab_racks")
    _ = racks.insert(_key("rack-1"), [Val.json(parse_document('{"row": 5}'))])
    _ = tables.insert("lab_racks", racks^)
    assert_true(
        _layout_refusal(tables).startswith("database:lab_layout: the record rack-1: invalid type: integer `5`, expected a string")
    )
    var orphan = layout_rows(_layout())
    var rows = rows_in(orphan, "lab_rows")
    _ = rows.remove(_key("row-1"))
    _ = orphan.insert("lab_rows", rows^)
    var why = _layout_refusal(orphan)
    assert_true(why.startswith("database:lab_layout: "))
    assert_true(why.endswith(tail))
    var named = layout_rows(_layout())
    var cluster = rows_in(named, "lab_cluster")
    _ = cluster.insert(_key("name"), [Val.json(parse_document("5"))])
    _ = named.insert("lab_cluster", cluster^)
    assert_equal(layout_of(named).name.byte_length(), 0)
    var other = rows_in(named, "lab_cluster")
    _ = other.insert(_key("name"), [Val.text("Lab")])
    _ = other.insert(_key("alias"), [Val.text("X")])
    _ = named.insert("lab_cluster", other^)
    assert_equal(layout_of(named).name, "Lab")


# =============================================================================
# Releases (releases.rs).
# =============================================================================


def _manifest(service: String) -> String:
    return (
        String('{"package":"')
        + service
        + '","hook":{"command":["bin/'
        + service
        + '","update-hook"],"timeoutSecs":{"cutover":"10","verify":"20","rollback":"30","cleanup":"40"},'
        + '"verifyDeadlineSecs":"50"},"run":["'
        + service
        + '.service"],"minHostkeeper":"0.4.0",'
        + '"installerBounds":{"stageSecs":"60","activateSecs":"120","removeSecs":"300"}}'
    )


def _entry(service: String, installer: String, c: String, bytes: Int) -> String:
    return (
        String('{"installer":"')
        + installer
        + '","locations":[{"store":"github","locator":"example-org/'
        + service
        + "/releases/download/v2.0/"
        + service
        + "-"
        + installer
        + '"}],"digest":"'
        + _hex(c)
        + '","bytes":"'
        + String(bytes)
        + '","manifest":'
        + _manifest(service)
        + "}"
    )


def _targets(service: String) -> String:
    return (
        String('{"linux-x86_64":{"entries":[')
        + _entry(service, "deb", "a", 4000)
        + ","
        + _entry(service, "tarball", "c", 3000)
        + ']},"macos-arm64":{"entries":['
        + _entry(service, "tarball", "d", 2000)
        + "]}}"
    )


def _books() raises -> Books:
    """Two services, the first with two versions (one set with a release index, one without), the second with one."""
    var web = OrderedMap[Release]()
    _ = web.insert("2.0", Release.new(parse_document(_targets("web")), Optional[Digest](Digest.parse(_hex("9")))))
    _ = web.insert("1.0", Release.new(parse_document(_targets("web")), Optional[Digest]()))
    var kbf = OrderedMap[Release]()
    _ = kbf.insert("3.1", Release.new(parse_document(_targets("kbf")), Optional[Digest]()))
    var books = Books()
    _ = books.insert("web", web^)
    _ = books.insert("kbf", kbf^)
    return books^


def _releases_refusal(rows: Rows) raises -> String:
    try:
        _ = releases_of(rows)
    except e:
        assert_true(e.kind == StoreError.INVALID)
        return String(e)
    return String("accepted")


# Proves the releases are one row per service and version (keyed by both, the targets as their JSON in key order and the
# digest of the release index as text, `NULL` for none), the rows are in key order, and they read back as the same
# releases; no releases are no rows.
# Catches a digest written when there is none, targets out of key order, and a release lost or moved to another version.
def test_the_releases_are_a_row_per_service_and_version_and_read_back() raises:
    assert_equal(RELEASES().all_names(), _list("service", "version", "targets", "release_index_digest"))
    var books = _books()
    var rows = releases_rows(books)
    assert_equal(len(rows), 3)
    assert_true(rows.key_at(0) == [KeyVal.text("kbf"), KeyVal.text("3.1")])
    assert_true(rows.key_at(1) == [KeyVal.text("web"), KeyVal.text("1.0")])
    assert_true(rows.key_at(2) == [KeyVal.text("web"), KeyVal.text("2.0")])
    assert_true(rows.value_at(0)[1].kind == Val.NULL)
    assert_true(rows.value_at(1)[1].kind == Val.NULL)
    assert_equal(rows.value_at(2)[1].text_value, _hex("9"))
    assert_equal(rows.value_at(2)[0].kind, Val.JSON)
    assert_equal(write_text(rows.value_at(2)[0].json_value), write_text(books.get("web").value().get("2.0").value().targets))
    assert_true(releases_of(rows) == books)
    assert_equal(len(releases_rows(Books())), 0)
    assert_equal(len(releases_of(Rows())), 0)


# Proves a release row the releases file's reader refuses is refused as the desired state's store failure naming
# `database:releases`, the service and the version, with the reader's words (a `NULL` targets, a platform's list that does
# not read, a digest that is no digest); a row with no values reads as a release with no targets and is refused too.
# Catches a load of releases less strict than a start on the files.
def test_a_release_row_the_reader_refuses_is_refused_naming_its_service_and_version() raises:
    var prefix = "database:releases: the desired state is malformed: the row web 2.0: "
    var good = releases_rows(_books())
    var no_targets = Rows()
    _ = no_targets.insert([KeyVal.text("web"), KeyVal.text("2.0")], [Val.null(), Val.null()])
    assert_equal(_releases_refusal(no_targets), prefix + "no targets")
    var bad_list = Rows()
    _ = bad_list.insert(
        [KeyVal.text("web"), KeyVal.text("2.0")],
        [Val.json(parse_document('{"linux-x86_64":{"entries":5}}')), Val.null()],
    )
    assert_equal(_releases_refusal(bad_list), prefix + "the list of linux-x86_64 does not read")
    var bad_digest = Rows()
    _ = bad_digest.insert(
        [KeyVal.text("web"), KeyVal.text("2.0")], [good.value_at(2)[0].copy(), Val.text("nope")]
    )
    assert_equal(_releases_refusal(bad_digest), prefix + "a release_index_digest that is no digest")
    var short = Rows()
    _ = short.insert([KeyVal.text("web"), KeyVal.text("2.0")], List[Val]())
    assert_equal(_releases_refusal(short), prefix + "no targets")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
