# =============================================================================
# conformance_data.mojo -- the states the conformance suite commits, and what a clause found.
# =============================================================================
#
# The builders of crates/hostkeeper-coordinator/src/store/conformance_tests.rs: `normal`, `rich_ops`, `desired_at`,
# `desired_with_release`, `rich_verdicts`, `rich_accounts`, `rich_layout`, `lines`, `ring` and `with_host_groups`, and the
# komira repository of repositories_support.rs, with `Found`, the failure of a clause.
#
# Differences from the Rust. The Rust builds some states through the changes of their stores (`Layout::with_rack`,
# `Accounts::with_user`, `Registry::put`); those changes are not ported (only what the store reads and writes is), so each
# state is made as the store reads it: `Layout.of_records` over the records the changes would have left (a row, two racks,
# the three placements as the one-slot sleds the changes make of them, a device, a sled of two servers), `Accounts`'s `new`
# over the users and the tokens, `Registry`'s `new` over the one repository of generation 2 that two puts leave. The operations
# state is read from its JSON (the file's form) and then given the plan positions and the platform that form does not
# hold. A builder that cannot make its state raises `Found`, which a clause reports.
# =============================================================================

from hostkeeper_config.platform import Platform
from hostkeeper_proto.release import Repository
from hostkeeper_release.keyring import keyring_keys
from hostkeeper_wire.version import Version

from json import JsonValue

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.accounts import Accounts, ApiToken, User
from hostkeeper_coordinator_store.audit import AuditEntry, AuditLine
from hostkeeper_coordinator_store.desired import Desired, Held as DesiredHeld
from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.layout import Layout, Record, Records
from hostkeeper_coordinator_store.maintenance_runs import sample_runs
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.registry import Digest, Registry as DigestRegistry
from hostkeeper_coordinator_store.releases import Release
from hostkeeper_coordinator_store.repositories import Kept, Registry as RepositoryRegistry
from hostkeeper_coordinator_store.rollouts import Rollout
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld


@fieldwise_init
struct Found(Copyable, Equatable, Movable, Writable):
    """What a clause found wrong, in words: the error a subject, a builder or a clause raises."""

    var text: String

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def repeated(text: String, times: Int) -> String:
    """`text` written `times` times (the Rust `str::repeat`)."""
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _doc(what: String, text: String) raises Found -> JsonValue:
    try:
        return parse_document(text)
    except e:
        raise Found(String("the ") + what + " could not be made: " + String(e))


def _version(text: String) raises Found -> Version:
    try:
        return Version.parse(text)
    except e:
        raise Found(String("the version ") + text + " could not be made: " + String(e))


def _digest(fill: String) raises Found -> Digest:
    try:
        return Digest.parse(repeated(fill, 64))
    except e:
        raise Found(String("a digest could not be made: ") + String(e))


# =============================================================================
# The operations state.
# =============================================================================


def normal(state: OpsState) -> OpsState:
    """The state with every entry at its default removed: what a backend that does not store such an entry gives back, and
    what the code reads the same (`an_entry_at_its_default_reads_as_absent`)."""
    return state.without_defaults()


def _report(target: String, reason: String) -> String:
    """The report of a halted update to `target`."""
    return String('{"target":"') + target + '","outcome":"failed","phase":"halt","reason":"' + reason + '"}'


def rich_ops() raises Found -> OpsState:
    """An operations state with something in every list (runs too), out of order, entries at default."""
    var text = (
        String('{"schema":1,"hosts":{"s1":{"labels":{"rack":"r1","zone":"a"}},"s8":{}},')
        + '"excluded":[{"service":"kbf","node_id":"s9","reason":"last in name, first in the list"},'
        + '{"service":"kbf","node_id":"s2","reason":"bad disk"}],'
        + '"services":{"kbf":{"halt":{"node_id":"s1","check":"disk_tainted","target":"2.0","report":'
        + _report("2.0", "disk_tainted")
        + ',"origin":"updater"},"halt_acked":[{"node_id":"s3","target":"1.9","report":'
        + _report("1.9", "x")
        + '}],"halt_seen":[{"node_id":"s6","target":"2.0","report":'
        + _report("2.0", "late")
        + '},{"node_id":"s4","target":"2.0","report":'
        + _report("2.0", "early")
        + '}],"halt_generation":3,"last_good":"1.0","bad":["3.0","2.5"],"failure_acked":[{"node_id":"s5","report":'
        + _report("2.5", "boot")
        + '}],"force_generation":2,"bad_by_force":["2.5"]},"idle":{}},'
        + '"audit":[{"seq":7,"by":"operator","action":"exclude","service":"kbf","node_id":"s2","reason":"bad disk"}],'
        + '"holds":[{"service":"kbf","scope":{"host":"s3"},"reason":"b","by":"op","at_unix":5},'
        + '{"service":"kbf","scope":"fleet","reason":"a","by":"op","at_unix":4}],'
        + '"assignments":{"kbf":{"roles":{"storage":"include"},"hosts":{"s4":"exclude"},'
        + '"role_min_versions":{"storage":"1.0"},"uninstall":{"s5":2},"uninstall_generation":2},"idle":{}},'
        + '"inventory":[{"host_id":"s7","role":"storage","data_macs":["aa:bb:cc:dd:ee:01"],"serial":"SN7","by":"op",'
        + '"at_unix":9},{"host_id":"s0","by":"op","at_unix":8}]}'
    )
    var doc = _doc("operations state", text)
    var state: OpsState
    try:
        state = OpsState.from_json(doc, False)
    except e:
        raise Found(String("the operations state could not be made: ") + String(e))
    var plan = _doc("plan position", '{"version":"2.0","entered":1,"done":["s1"],"paused":{"by":"op","reason":"look first"}}')
    try:
        _ = state.rollouts.insert("kbf", Rollout.from_json(plan, False))
    except e:
        raise Found(String("the plan position could not be made: ") + String(e))
    _ = state.rollouts.insert("idle", Rollout())
    state.inventory[0].platform = Optional[Platform](Platform.LINUX_ARM64)
    state.maintenance_runs = sample_runs()
    return state^


def lines(first: UInt64, last: UInt64) -> List[AuditLine]:
    """The audit lines numbered `first` to `last`, varied in who, what, service and host."""
    var by = List[String]()
    by.append("alice")
    by.append("coordinator")
    by.append("ci")
    var action = List[String]()
    action.append("exclude")
    action.append("halt")
    var service = List[String]()
    service.append("kbf")
    service.append("web")
    var out = List[AuditLine]()
    var seq = first
    while seq <= last:
        var entry = AuditEntry.new(by[Int(seq % 3)], action[Int(seq % 2)])
        entry.seq = seq
        if seq % 4 != 0:
            entry.service = Optional[String](service[1 if seq > 6 else 0])
        if seq % 5 != 0:
            entry.node_id = Optional[String](String("s") + String(seq % 3))
        entry.reason = Optional[String](String("change ") + String(seq))
        out.append(AuditLine.of(entry^, 1_800_000_000 + seq))
        seq += 1
    return out^


def ring(held: List[AuditLine]) -> List[AuditEntry]:
    """The ring of a state committed with `held`: their entries, as the store keeps them."""
    var out = List[AuditEntry]()
    for line in held:
        out.append(line.copy().into_logged().entry.copy())
    return out^


# =============================================================================
# The desired state.
# =============================================================================


def desired_at(at: String, fill: String) raises Found -> DesiredHeld:
    """The desired state of `kbf` at `at`, registered with a package digest made of `fill`."""
    var held = DesiredHeld()
    var desired: Desired
    try:
        desired = Desired.parse(
            String('{"version":"') + at + '","min_up":{"storage":1,"frontend":0}}'
        )
    except e:
        raise Found(String("a desired state could not be made: ") + String(e))
    var digests = _doc("digests", String('{"') + at + '":"' + repeated(fill, 64) + '"}')
    var registry: DigestRegistry
    try:
        registry = DigestRegistry.read(digests)
    except e:
        raise Found(String("the digests could not be made: ") + String(e))
    held.insert("kbf", desired^, registry^)
    return held^


def _entry(installer: String, fill: String, at: String) -> String:
    return (
        String('{"installer":"')
        + installer
        + '","locations":[{"store":"github","locator":"example-org/kbf/releases/download/v'
        + at
        + "/kbf-"
        + installer
        + '"}],"digest":"'
        + repeated(fill, 64)
        + '","bytes":"4096"}'
    )


def desired_with_release(at: String, fill: String) raises Found -> DesiredHeld:
    """A desired state of `kbf` at `at` that also holds the release of that version: two platforms, the first with two
    entries, one with a release index digest."""
    var targets = (
        String('{"linux-x86_64":{"entries":[')
        + _entry("tarball", fill, at)
        + ","
        + _entry("deb", "d", at)
        + ']},"macos-arm64":{"entries":['
        + _entry("tarball", "e", at)
        + "]}}"
    )
    var held = desired_at(at, fill)
    var targets_doc = _doc("release", targets)
    var index = Optional[Digest](_digest("9"))
    var release: Release
    try:
        release = Release.new(targets_doc, index^)
    except e:
        raise Found(String("a release could not be made: ") + String(e))
    var book = OrderedMap[Release]()
    _ = book.insert(at, release^)
    _ = held.releases.insert("kbf", book^)
    return held^


def _komira_keyring(seed: UInt8) -> List[UInt8]:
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


def komira(seed: UInt8) raises Found -> Repository:
    """The repository `komira`, with the suites `testing` and `stable`, signed by the key of `seed`
    (`repositories_support::komira`)."""
    var keyring = _komira_keyring(seed)
    var fingerprints = List[String]()
    try:
        fingerprints.append(keyring_keys(keyring)[0].fingerprint)
    except e:
        raise Found(String("a keyring could not be read: ") + String(e))
    var suites = List[String]()
    suites.append("testing")
    suites.append("stable")
    var components = List[String]()
    components.append("main")
    return Repository(
        String("komira"),
        String("apt"),
        String("https://packages.example.com/apt"),
        suites^,
        components^,
        fingerprints^,
        keyring^,
        String(),
        String(),
        List[UInt8](),
        String(),
    )


def komira_registry_after_two_puts() raises Found -> RepositoryRegistry:
    """The registry that `put(komira(1))` and then `put(komira(2))` leave: one entry, `komira(2)`, at generation 2."""
    var entries = OrderedMap[Kept]()
    _ = entries.insert("komira", Kept(komira(2), 2))
    try:
        return RepositoryRegistry.new(2, entries^)
    except e:
        raise Found(String("the registry could not be made: ") + String(e))


def with_host_groups(mut desired: DesiredHeld, mut ops: OpsState) raises Found:
    """Puts two host groups and their desired versions into `desired`, and into `ops` the marks of two of their packages,
    one at its default, and an inventory record's group."""
    var packages = List[String]()
    packages.append("tierstore")
    packages.append("hostkeeper")
    var only = List[String]()
    only.append("hostkeeper")
    var wanted = OrderedMap[GroupDesired]()
    _ = wanted.insert(
        "tierstore",
        GroupDesired(_version("2.4.0"), 2, Optional[String]("ci-run-7"), Optional[Version](_version("2.3.0"))),
    )
    var web = HostGroup(packages^, Policy(), 3, String("alice"), 1800000000, wanted^)
    var canary = HostGroup(only^, Policy(), 1, String("alice"), 1800000000, OrderedMap[GroupDesired]())
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("web", web^)
    _ = groups.insert("web-canary", canary^)
    desired.host_groups = HostGroups(groups^)
    var every_doc = _doc(
        "marks",
        (
                    String('{"min_version":"2.0.0","last_good":"2.3.0","halt":{"node_id":"web-01","check":"health",')
                    + '"target":"2.4.0","origin":"operator"},"halt_acked":[{"node_id":"web-02","target":"2.4.0"}],'
                    + '"halt_seen":[{"node_id":"web-03","target":"2.4.0"}],"halt_generation":2,"force":{"version":'
                    + '"2.3.1","generation":1,"reason":"fix forward","by":"alice","digest":"'
                    + repeated("ab", 32)
                    + '","halt_generation":2,"targets":{"hosts":["web-01","web-02"]},"include_held":true,'
                    + '"hosts":["web-01"]},"force_generation":1,"rollout":{"version":"2.4.0","entered":2,'
                    + '"done":["web-01"],"paused":{"by":"alice","reason":"looking"}}}'
        ),
    )
    var every: GroupMarks
    try:
        every = GroupMarks.from_json(every_doc)
    except e:
        raise Found(String("the marks could not be made: ") + String(e))
    var marks = OrderedMap[GroupMarks]()
    _ = marks.insert("tierstore", every^)
    _ = marks.insert("hostkeeper", GroupMarks())
    _ = ops.host_groups.groups.insert("web", marks^)
    ops.inventory[1].host_group = String("web")


# =============================================================================
# The verdicts, the accounts, the layout.
# =============================================================================


def rich_verdicts() raises Found -> VerdictsHeld:
    """Verdicts with a standing one and two counted, out of host order."""
    var a = (
        String('{"target":"2.0","outcome":"failed","phase":"boot","reason":"a","order_id":"update-1","order_try":1}')
    )
    var b = (
        String('{"target":"2.0","outcome":"failed","phase":"boot","reason":"b","order_id":"update-1","order_try":1}')
    )
    var text = (
        String('{"services":{"kbf":{"standing":{"s1":')
        + a
        + '},"counted":[{"node_id":"s2","report":'
        + b
        + '},{"node_id":"s1","report":'
        + a
        + "}]}}}"
    )
    var doc = _doc("verdicts", text)
    try:
        return VerdictsHeld.from_json(doc, False)
    except e:
        raise Found(String("the verdicts could not be made: ") + String(e))


def _hash(salt: String) -> String:
    return String("$argon2id$v=19$m=19456,t=2,p=1$") + salt + "$hash"


def _user(name: String, hash: String) -> User:
    var user = User()
    user.name = name.copy()
    user.hash = hash.copy()
    user.enabled = True
    user.created_by = String("coordinator")
    user.created_at = 1_800_000_000
    return user^


def _token(name: String, fill: String) -> ApiToken:
    var token = ApiToken()
    token.name = name.copy()
    token.sha256 = repeated(fill, 64)
    token.owner = String("zed")
    token.created_by = String("zed")
    token.created_at = 1_800_000_100
    return token^


def rich_accounts() raises Found -> Accounts:
    """Accounts with two users and two tokens, out of name order: one user with every field set, one with none of the
    optional ones, one of them disabled."""
    var zed = _user("zed", _hash("b"))
    zed.must_change = True
    zed.initial_expires_at = Optional[UInt64](1_800_003_600)
    zed.initial_id = Optional[String]("first")
    zed.initial_void = True
    zed.last_login_at = Optional[UInt64](1_800_000_500)
    var alice = _user("alice", _hash("a"))
    alice.enabled = False
    var users = OrderedMap[User]()
    _ = users.insert("zed", zed^)
    _ = users.insert("alice", alice^)
    var tokens = OrderedMap[ApiToken]()
    _ = tokens.insert("ci-ops", _token("ci-ops", "c"))
    _ = tokens.insert("backup", _token("backup", "a"))
    try:
        return Accounts.new(users^, tokens^)
    except e:
        raise Found(String("the accounts could not be made: ") + String(e))


def _record(key: String, text: String) raises Found -> Record:
    return Record(key, _doc("layout record " + key, text))


def rich_layout() raises Found -> Layout:
    """A layout named `Lab`, with a row, two racks, three subjects placed by rack and U (a host, an inventory entry and a
    switch: each on a one-slot sled of its own, `sled-1` to `sled-3`), and in the second rack a sled (`sled-4`) of two
    slots with two servers on it."""
    var rows = List[Record]()
    rows.append(_record("row-1", '{"number":0}'))
    var racks = List[Record]()
    racks.append(_record("rack-1", '{"row":"row-1","number":0,"height_u":42}'))
    racks.append(_record("rack-2", '{"row":"row-1","number":1,"height_u":24}'))
    var devices = List[Record]()
    devices.append(
        _record(
            "net.1",
            (
                '{"name":"bmc-switch","role":"bmc","console_host":"node-1","console_device":"/dev/ttyUSB0",'
                '"management_mac":"aa:bb:cc:dd:ee:ff","notes":"top of the rack"}'
            ),
        )
    )
    var sleds = List[Record]()
    sleds.append(_record("sled-1", '{"rack":"rack-1","u":39,"height_u":2,"implicit":true}'))
    sleds.append(_record("sled-2", '{"rack":"rack-1","u":1,"height_u":1,"implicit":true}'))
    sleds.append(_record("sled-3", '{"rack":"rack-1","u":3,"height_u":1,"implicit":true}'))
    sleds.append(_record("sled-4", '{"rack":"rack-2","u":5,"height_u":3,"label":"Studios","slots":4}'))
    var items = List[Record]()
    items.append(_record("host:node-1", '{"sled":"sled-1","slot":0}'))
    items.append(_record("inventory:rec-7", '{"sled":"sled-2","slot":0}'))
    items.append(_record("inventory:net.1", '{"sled":"sled-3","slot":0}'))
    items.append(_record("inventory:rec-8", '{"sled":"sled-4","slot":0}'))
    items.append(_record("host:node-2", '{"sled":"sled-4","slot":1}'))
    try:
        return Layout.of_records(
            String("layout"), String("Lab"), rows^, racks^, List[Record](), Records(devices^, sleds^, items^)
        )
    except e:
        raise Found(String("the layout could not be made: ") + String(e))


def users_only(accounts: Accounts) raises Found -> Accounts:
    """`accounts` with every API token removed (`without_token` of each: the change is not ported)."""
    var users = OrderedMap[User]()
    for user in accounts.users():
        _ = users.insert(user.name, user.copy())
    try:
        return Accounts.new(users^, OrderedMap[ApiToken]())
    except e:
        raise Found(String("the accounts could not be made: ") + String(e))
