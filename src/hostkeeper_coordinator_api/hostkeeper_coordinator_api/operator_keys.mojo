# =============================================================================
# operator_keys.mojo -- the SSH public keys of the operators, read from a file and announced to the hosts.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/operator_keys.rs, in the shape of hostkeeper_coordinator_groups.prerequisites (feature
# `operator-keys-v1`): the TOML file `--operator-keys-file` (one table `[host-groups.<name>]` with `keys = [...]` for each host group
# that has keys), the sets it holds, the reports of the daemons, and the set a heartbeat's answer carries. The file holds no secret
# (a public key is not one): it is read as a plain file of at most 256 KiB, with no rule of owner or mode. A refusal names the flag,
# the group and the key's place in its array, never a key's text and never the path.
#
# The coordinator reads the file at start and again on the tick that looks at the TLS files (`reload`): a group's keys changed in the
# file are sent from the next heartbeat of each host of the group, a group taken out of the file is sent the empty set, and a file that
# cannot be read again, or is refused, leaves the sets in use. The reports of the daemons are kept in memory only.
#
# Differences from the Rust:
#   * a copy of `OperatorKeys` shares the keys and the reports (the Rust `Arc`); the foundation's field `lines` holds the key lines of
#     every set in the file's order and is kept only so that the constructor of the shell keeps its shape;
#   * the text of a file that is not TOML is komira's parser's, a file that is not UTF-8 is refused as "stream did not contain valid
#     UTF-8" and one that is missing as "No such file or directory (os error 2)", as the Rust says them;
#   * the keys of a table are visited in the order of their names, as the Rust's table (a `BTreeMap`) does;
#   * the log lines of a reload are written but no test reads them: the logger has no capture here;
#   * `show_operator_keys` (the operator's view of a host) is the hosts group's.
# =============================================================================

from log import ArgStr, ArgU64, Field, info, warn
from std.memory import ArcPointer
from std.os import stat
from std.os.path import exists, isfile

from sync import SpinMutex
from toml import TomlError, TomlKind, TomlRefusal, TomlValue, parse_toml

from hostkeeper_coordinator_fleet.consts import OPERATOR_KEYS_FEATURE as FEATURE
from hostkeeper_coordinator_fleet.seams import Seams
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.facts import approved_group
from hostkeeper_coordinator_groups.prerequisites import Reload
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_decide.ordered import SMap
from hostkeeper_proto.agent import HeartbeatRequest, OperatorKeysRefusal, OperatorKeysReport
from hostkeeper_proto.agent import OperatorKeys as ProtoOperatorKeys
from hostkeeper_wire import HostId, Identity
from hostkeeper_wire.operator_keys import check_set, digest, is_digest, public_key
from hostkeeper_wire.wire_report import cut_text

comptime FACT = "operator_keys"
"""The name an operator keys report that breaks a rule is counted under."""

comptime MAX_FILE_BYTES: Int = 256 * 1024
"""The most bytes of the operator keys file."""

comptime MAX_REASON: Int = 256
"""The most bytes of a reason a report holds."""

comptime _GROUPS = "host-groups"
comptime _KEYS = "keys"
comptime _FLAG = "--operator-keys-file: "


struct OperatorKeysError(Copyable, Equatable, Movable, Writable):
    """Why the operator keys file is refused. The text names the flag, never the path or a key's text; a key is named by its place in
    its group's array, counting from 1."""

    comptime READ = 0
    """The file cannot be read (what reading it said), or is not UTF-8."""
    comptime NOT_A_FILE = 1
    """The path is not a regular file."""
    comptime TOO_BIG = 2
    """The file is longer than `MAX_FILE_BYTES`."""
    comptime NOT_TOML = 3
    """The text is not TOML."""
    comptime UNKNOWN_KEY = 4
    """A top-level key other than `host-groups`."""
    comptime GROUPS_NOT_TABLE = 5
    """`host-groups` is not a table."""
    comptime GROUP_NAME = 6
    """A group's name is no host group name."""
    comptime GROUP_NOT_TABLE = 7
    """A group's entry is not a table."""
    comptime UNKNOWN_GROUP_KEY = 8
    """A group's entry holds a key other than `keys`."""
    comptime NO_KEYS = 9
    """A group's entry has no `keys`."""
    comptime KEYS_NOT_ARRAY = 10
    """A group's `keys` is not an array."""
    comptime KEY_NOT_TEXT = 11
    """An element of a group's `keys` is not a string."""
    comptime KEY = 12
    """An element of a group's `keys` is not a public key."""
    comptime SET = 13
    """A group's set breaks a rule of a set: too many keys, a key too long, one twice."""

    var kind: Int
    var text: String

    def __init__(out self, kind: Int, var text: String):
        self.kind = kind
        self.text = String(_FLAG) + text

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Set(Copyable, Equatable, Movable):
    """The keys of one host group, as they are sent: normalised, in the file's order, with their digest."""

    var keys: List[String]
    var digest: String

    def __init__(out self, var keys: List[String]):
        self.digest = digest(keys)
        self.keys = keys^

    def __eq__(self, other: Self) -> Bool:
        return self.keys == other.keys and self.digest == other.digest

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_proto(self) -> ProtoOperatorKeys:
        """The set as the answer to a heartbeat carries it."""
        return ProtoOperatorKeys(self.digest.copy(), self.keys.copy())


struct _Outcome(Movable):
    """What reading the shape of a document found: the sets, or the first rule it breaks."""

    var sets: SMap[Set]
    var error: Optional[OperatorKeysError]

    def __init__(out self):
        self.sets = SMap[Set]()
        self.error = Optional[OperatorKeysError]()

    def refuse(mut self, kind: Int, var text: String):
        self.error = Optional[OperatorKeysError](OperatorKeysError(kind, text^))


def _quoted(text: String) -> String:
    return String('"', text, '"')


def _sorted(var keys: List[String]) -> List[String]:
    """`keys` in the order of their bytes, as a `BTreeMap` visits them."""
    for i in range(1, len(keys)):
        var held = keys[i].copy()
        var j = i
        while j > 0 and keys[j - 1] > held:
            keys[j] = keys[j - 1].copy()
            j -= 1
        keys[j] = held^
    return keys^


def _group_set(group: String, entry: TomlValue, mut out: _Outcome) raises:
    """The set of the group `group` whose entry is `entry`, put into `out`, or the rule it breaks."""
    var named = String("host group ", group, ": ")
    var group_ok = True
    try:
        _ = GroupName.parse(group)
    except _:
        group_ok = False
    if not group_ok:
        out.refuse(
            OperatorKeysError.GROUP_NAME,
            String(
                _quoted(group),
                " is not a host group name (1 to 32 bytes of a-z, 0-9 and -, starting with a letter, not ending with - or holding --)",
            ),
        )
        return
    if entry.kind() != TomlKind.TABLE:
        out.refuse(OperatorKeysError.GROUP_NOT_TABLE, named + "it is not a table holding keys")
        return
    var present = _sorted(entry.keys())
    for i in range(len(present)):
        if present[i] != String(_KEYS):
            out.refuse(
                OperatorKeysError.UNKNOWN_GROUP_KEY,
                named + String("the key ", _quoted(present[i]), " is not known; it holds only keys"),
            )
            return
    if not entry.has(String(_KEYS)):
        out.refuse(OperatorKeysError.NO_KEYS, named + "keys is missing (write keys = [] for none)")
        return
    ref listed = entry.get(String(_KEYS))
    if listed.kind() != TomlKind.ARRAY:
        out.refuse(OperatorKeysError.KEYS_NOT_ARRAY, named + "keys is not an array of strings")
        return
    var keys = List[String]()
    for index in range(len(listed)):
        var place = index + 1
        ref item = listed.at(index)
        if item.kind() != TomlKind.STRING:
            out.refuse(OperatorKeysError.KEY_NOT_TEXT, named + String("key ", place, " is not a string"))
            return
        var key = String()
        var why = String()
        var broken = False
        var text = item.as_string()
        try:
            key = public_key(text)
        except e:
            broken = True
            why = String(e)
        if broken:
            out.refuse(OperatorKeysError.KEY, named + String("key ", place, ": ", why))
            return
        keys.append(key^)
    var set_why = String()
    var set_broken = False
    try:
        check_set(keys)
    except e:
        set_broken = True
        set_why = String(e)
    if set_broken:
        out.refuse(OperatorKeysError.SET, named + set_why)
        return
    out.sets.put(group, Set(keys^))


def _shape(document: TomlValue, mut out: _Outcome) raises:
    """Reads the sets of a parsed document into `out`, or the first rule it breaks, visiting each table's keys in order."""
    var top = _sorted(document.keys())
    for i in range(len(top)):
        if top[i] != String(_GROUPS):
            out.refuse(
                OperatorKeysError.UNKNOWN_KEY,
                String("the key ", _quoted(top[i]), " is not known; the file holds only host-groups"),
            )
            return
        ref groups = document.get(top[i])
        if groups.kind() != TomlKind.TABLE:
            out.refuse(OperatorKeysError.GROUPS_NOT_TABLE, String("host-groups is not a table of host groups"))
            return
        var named = _sorted(groups.keys())
        for j in range(len(named)):
            _group_set(named[j], groups.get(named[j]), out)
            if out.error:
                return


def parse_bytes(text: Span[UInt8, _]) raises OperatorKeysError -> SMap[Set]:
    """The groups' sets of the keys the bytes `text` hold."""
    var document: TomlValue
    try:
        document = parse_toml(text)
    except e:
        if e.refusal == TomlRefusal.NOT_UTF8:
            raise OperatorKeysError(OperatorKeysError.READ, String("stream did not contain valid UTF-8"))
        raise OperatorKeysError(OperatorKeysError.NOT_TOML, String("not TOML: ", e.message))
    var out = _Outcome()
    try:
        _shape(document, out)
    except e:
        out.refuse(OperatorKeysError.NOT_TOML, String("not TOML: ", String(e)))
    if out.error:
        raise out.error.take()
    return out.sets.copy()


def parse(text: String) raises OperatorKeysError -> SMap[Set]:
    """The groups' sets of the keys `text` holds."""
    return parse_bytes(text.as_bytes())


def read_file(path: String) raises OperatorKeysError -> SMap[Set]:
    """The sets of the file at `path`: a regular file of at most `MAX_FILE_BYTES`."""
    if not exists(path):
        raise OperatorKeysError(OperatorKeysError.READ, String("No such file or directory (os error 2)"))
    if not isfile(path):
        raise OperatorKeysError(OperatorKeysError.NOT_A_FILE, String("not a regular file"))
    var size = 0
    var bytes = List[UInt8]()
    var failed = Optional[String]()
    try:
        size = Int(stat(path).st_size)
        if size <= MAX_FILE_BYTES:
            with open(path, "r") as file:
                bytes = file.read_bytes()
    except e:
        failed = Optional[String](String(e))
    if failed:
        raise OperatorKeysError(OperatorKeysError.READ, failed.take())
    if size > MAX_FILE_BYTES:
        raise OperatorKeysError(
            OperatorKeysError.TOO_BIG,
            String(size, " bytes, more than the ", MAX_FILE_BYTES, " the file may hold"),
        )
    return parse_bytes(Span(bytes))


def _same_sets(a: SMap[Set], b: SMap[Set]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a.key_at(i) != b.key_at(i) or a.value_at(i) != b.value_at(i):
            return False
    return True


def _lines_of(sets: SMap[Set]) -> List[String]:
    var out = List[String]()
    for i in range(len(sets)):
        var set = sets.value_at(i)
        for j in range(len(set.keys)):
            out.append(set.keys[j].copy())
    return out^


struct KeysCell(Movable):
    """What the copies of an `OperatorKeys` share."""

    var mutex: SpinMutex
    var lines: List[String]
    """The key lines of the file in use, in file order."""
    var source: Optional[String]
    """The path read again by `reload`; none for no file."""
    var sets: Optional[SMap[Set]]
    """The set of each group the file lists; none without the file."""
    var reports: SMap[OperatorKeysReport]
    """The last report of each host that announced the feature, by host id."""

    def __init__(out self, var lines: List[String], var source: Optional[String]):
        self.mutex = SpinMutex()
        self.lines = lines^
        self.source = source^
        self.sets = Optional[SMap[Set]]()
        self.reports = SMap[OperatorKeysReport]()


struct OperatorKeys(Copyable, Movable):
    """The operator keys in use and the reports of the hosts that announced the feature."""

    var _cell: ArcPointer[KeysCell]

    def __init__(out self):
        """No keys and no file: a coordinator that does not announce the feature."""
        self._cell = ArcPointer[KeysCell](KeysCell(List[String](), Optional[String]()))

    def __init__(out self, var lines: List[String], var source: Optional[String]):
        self._cell = ArcPointer[KeysCell](KeysCell(lines^, source^))

    @staticmethod
    def from_file(path: String) raises OperatorKeysError -> Self:
        """The sets of the file at `path`, which `reload` reads again. Raises the rule the file breaks."""
        var sets = read_file(path)
        var held = Self(_lines_of(sets), Optional[String](path.copy()))
        held._cell[].sets = Optional[SMap[Set]](sets^)
        return held^

    def is_given(self) -> Bool:
        """Whether a file was given: only then is any host sent a set."""
        self._cell[].mutex.lock()
        var given = Bool(self._cell[].source)
        self._cell[].mutex.unlock()
        return given

    def set_of(self, group: String) -> Optional[Set]:
        """The set the file lists for `group`; none when there is no file or it does not list the group."""
        var out = Optional[Set]()
        self._cell[].mutex.lock()
        if self._cell[].sets:
            out = self._cell[].sets.value().get(group)
        self._cell[].mutex.unlock()
        return out^

    def to_send(self, group: String) -> Set:
        """The set a host of `group` is sent: the group's, or the empty set when the file does not list it."""
        var found = self.set_of(group)
        if found:
            return found.take()
        return Set(List[String]())

    def reload(self) -> Reload:
        """Reads the file again. Sets that changed are in use from now on; a file that cannot be read or is refused leaves the sets
        in use and is logged as a warning."""
        var source = Optional[String]()
        self._cell[].mutex.lock()
        source = self._cell[].source.copy()
        self._cell[].mutex.unlock()
        if not source:
            return Reload.UNCHANGED
        var failure = Optional[OperatorKeysError]()
        var fresh = SMap[Set]()
        try:
            fresh = read_file(source.value())
        except e:
            failure = Optional[OperatorKeysError](e^)
        if failure:
            warn["the operator keys file was not read again: the keys in use stay", "hostkeeper_coordinator_api.operator_keys"](
                Field("why", ArgStr(String(failure.value())))
            )
            return Reload.REJECTED
        var groups = len(fresh)
        self._cell[].mutex.lock()
        var same = Bool(self._cell[].sets) and _same_sets(self._cell[].sets.value(), fresh)
        if not same:
            self._cell[].lines = _lines_of(fresh)
            self._cell[].sets = Optional[SMap[Set]](fresh^)
        self._cell[].mutex.unlock()
        if same:
            return Reload.UNCHANGED
        info["the operator keys file changed: its keys are in use", "hostkeeper_coordinator_api.operator_keys"](
            Field("groups", ArgU64(UInt64(groups)))
        )
        return Reload.APPLIED

    def report_of(self, id: HostId) -> Optional[OperatorKeysReport]:
        """The last report of the host `id`; none for a host that never announced the feature."""
        self._cell[].mutex.lock()
        var out = self._cell[].reports.get(id.as_str())
        self._cell[].mutex.unlock()
        return out^

    def note(self, id: HostId, var report: OperatorKeysReport):
        """Notes `report` as the host `id`'s last."""
        self._cell[].mutex.lock()
        self._cell[].reports.put(id.as_str(), report^)
        self._cell[].mutex.unlock()

    def forget(self, id: HostId):
        """Forgets the host `id`'s report, when the host is retired."""
        self._cell[].mutex.lock()
        _ = self._cell[].reports.remove(id.as_str())
        self._cell[].mutex.unlock()


def kept(said: OperatorKeysReport) -> Optional[OperatorKeysReport]:
    """The report `said` holds, or none when it breaks a rule: a digest that is neither empty nor 64 lower-case hex characters, or a
    refusal whose digest is no digest or whose reason is empty. The texts are cut to `MAX_REASON` bytes at a character boundary."""
    if said.digest.byte_length() > 0 and not is_digest(said.digest):
        return Optional[OperatorKeysReport]()
    var refused = Optional[OperatorKeysRefusal]()
    if said.refused:
        ref refusal = said.refused.value()
        if not is_digest(refusal.digest) or refusal.reason.byte_length() == 0:
            return Optional[OperatorKeysReport]()
        refused = Optional[OperatorKeysRefusal](OperatorKeysRefusal(refusal.digest.copy(), cut_text(refusal.reason, MAX_REASON)))
    return Optional[OperatorKeysReport](OperatorKeysReport(said.digest.copy(), refused^, cut_text(said.failed, MAX_REASON)))


def holds(report: OperatorKeysReport, digest: String) -> Bool:
    """Whether `report` holds the set of `digest`, or refused it: it is not sent again."""
    if report.digest == digest:
        return True
    return Bool(report.refused) and report.refused.value().digest == digest


def announces(request: HeartbeatRequest) -> Bool:
    """Whether a heartbeat over gRPC announces the feature."""
    for i in range(len(request.features)):
        if request.features[i] == String(FEATURE):
            return True
    return False


def hear_operator_keys[B: Backend](c: Coordinator[B], held: OperatorKeys, who: Identity, request: HeartbeatRequest):
    """Notes what a heartbeat over gRPC from `who` said of the operator keys, when its daemon announced the feature: the report, or
    the empty one when it sent none; a report that breaks a rule is counted and logged as a dropped fact, and the one read before
    is kept."""
    if not announces(request):
        return
    var report = Optional[OperatorKeysReport]()
    if request.operator_keys:
        report = kept(request.operator_keys.value())
    else:
        report = Optional[OperatorKeysReport](OperatorKeysReport(String(), Optional[OperatorKeysRefusal](), String()))
    if report:
        held.note(who.host_id.copy(), report.take())
        return
    var facts = List[String]()
    facts.append(String(FACT))
    _ = c.core.note_extras_dropped(who, "the operator keys report breaks a rule", facts)


def operator_keys_for[
    B: Backend, S: Seams, E: EnrolledHosts
](
    c: Coordinator[B], mut seams: S, held: OperatorKeys, enrolled: E, who: Identity, request: HeartbeatRequest
) -> Optional[ProtoOperatorKeys]:
    """The operator keys the answer to a heartbeat over gRPC from `who` carries, if it carries them: when the daemon announced the
    feature, this coordinator advertises it and was given a file, and the host's report holds neither the digest of the set nor
    refused it. The set is that of the host's group, read under the fleet's lock so that a move refused after it wrote the host's new
    group is never seen. A group that cannot be read gives none: the next heartbeat tries again."""
    if not announces(request) or not held.is_given():
        return Optional[ProtoOperatorKeys]()
    var advertised = False
    for i in range(len(c.core.features)):
        if c.core.features[i] == String(FEATURE):
            advertised = True
    if not advertised:
        return Optional[ProtoOperatorKeys]()
    c.core.lock_fleet(seams)
    var group = approved_group(enrolled, who)
    c.core.unlock_fleet()
    if not group:
        return Optional[ProtoOperatorKeys]()
    var set = held.to_send(group.value())
    var said = held.report_of(who.host_id).or_else(OperatorKeysReport(String(), Optional[OperatorKeysRefusal](), String()))
    if holds(said, set.digest):
        return Optional[ProtoOperatorKeys]()
    return Optional[ProtoOperatorKeys](set.to_proto())
