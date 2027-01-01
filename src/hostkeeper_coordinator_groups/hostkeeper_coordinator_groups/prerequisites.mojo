# =============================================================================
# prerequisites.mojo -- the host prerequisites: what the coordinator names, for each host group, that its hosts must have.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/prerequisites.rs (feature `prerequisites-v1`): the TOML file `--host-prerequisites-file`
# (one table `[host-groups.<name>]` with `prerequisites = [...]` for each host group that needs a prerequisite), the sets it
# holds, the reports of the daemons, and the set a heartbeat's answer carries. The file holds no secret. It is read as a plain file:
# a regular file of at most 64 KiB, with no rule of owner or mode. A refusal names the flag, the group and the name's place in its
# array, and for an unknown name the names this release knows; never the path.
#
# The coordinator reads the file at start and again on the tick that looks at the TLS files (`reload`): a group's names changed in
# the file are sent from the next heartbeat of each host of the group, a group taken out of the file is sent the empty set, and a
# file that cannot be read again, or is refused, leaves the sets in use. A daemon that announces the feature reports, in every
# heartbeat over gRPC, the digest of the set it holds, the last set it refused and the state of each prerequisite; the reports are
# kept in memory only.
#
# Differences from the Rust:
# - `HostPrerequisites` is a value the caller holds and passes to `hear_prerequisites` and `prerequisites_for` (the Rust shares it
#   by a pointer between the coordinator and the tick); it is no part of `Coordinator`;
# - the text of a file that is not TOML is the text of komira's TOML parser, and a file that is not UTF-8 is refused as
#   "stream did not contain valid UTF-8", as the Rust says it; a file that is missing is "No such file or directory (os error 2)";
# - the keys of a table are visited in the order of their names, as the Rust's table (a `BTreeMap`) does;
# - the log lines of a reload (the number of groups of a changed file, the rule a refused file breaks) are written but no test
#   reads them: the logger has no capture here;
# - `show_prerequisites` (the operator's view of a host, which needs the report of `Hosts.List`) is H11's.
# =============================================================================

from log import ArgStr, ArgU64, Field, info, warn
from std.os import stat
from std.os.path import exists, isfile

from toml import TomlError, TomlKind, TomlRefusal, TomlValue, parse_toml

from hostkeeper_proto.agent import HeartbeatRequest, PrerequisiteState, PrerequisitesRefusal, PrerequisitesReport
from hostkeeper_proto.agent import HostPrerequisites as ProtoPrerequisites
from hostkeeper_wire import HostId, Identity
from hostkeeper_wire.operator_keys import is_digest
from hostkeeper_wire.prerequisites import MAX_PREREQUISITES, KNOWN, Prerequisite, check_set, digest, is_name
from hostkeeper_wire.wire_report import cut_text

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName

from hostkeeper_coordinator_fleet.consts import PREREQUISITES_FEATURE as FEATURE
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.facts import approved_group
from hostkeeper_coordinator_groups.seams import EnrolledHosts

comptime FACT = "prerequisites"
"""The name a prerequisites report that breaks a rule is counted under."""

comptime MAX_FILE_BYTES: Int = 64 * 1024
"""The most bytes of the host prerequisites file."""

comptime MAX_VERSION: Int = 64
"""The most bytes of a state's version."""

comptime MAX_REASON: Int = 256
"""The most bytes of a reason a report holds."""

comptime _GROUPS = "host-groups"
comptime _PREREQUISITES = "prerequisites"
comptime _FLAG = "--host-prerequisites-file: "


struct PrerequisitesError(Copyable, Equatable, Movable, Writable):
    """Why the host prerequisites file is refused. The text names the flag, never the path; a name is named by its place in its
    group's array, counting from 1."""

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
    """A group's entry holds a key other than `prerequisites`."""
    comptime NO_PREREQUISITES = 9
    """A group's entry has no `prerequisites`."""
    comptime NOT_ARRAY = 10
    """A group's `prerequisites` is not an array."""
    comptime NOT_TEXT = 11
    """An element of a group's `prerequisites` is not a string."""
    comptime UNKNOWN = 12
    """An element of a group's `prerequisites` is a name this release does not know."""
    comptime SET = 13
    """A group's set breaks a rule of a set: too many names, one twice."""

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
    """The prerequisites of one host group, as they are sent: in the file's order, with their digest."""

    var names: List[String]
    var digest: String

    def __init__(out self, var names: List[String]):
        self.digest = digest(names)
        self.names = names^

    def __eq__(self, other: Self) -> Bool:
        return self.names == other.names and self.digest == other.digest

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_proto(self) -> ProtoPrerequisites:
        """The set as the answer to a heartbeat carries it."""
        return ProtoPrerequisites(self.digest.copy(), self.names.copy())


struct Reload(Equatable, ImplicitlyCopyable, Movable, Writable):
    """What one look at the host prerequisites file did."""

    comptime APPLIED = Reload(0)
    """The file holds other sets than the ones in use: they are in use now."""
    comptime UNCHANGED = Reload(1)
    """The file holds the sets in use, or there is no file to look at."""
    comptime REJECTED = Reload(2)
    """The file could not be read or was refused: the sets in use stay."""

    var _value: Int

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        if self._value == 0:
            writer.write("applied")
        elif self._value == 1:
            writer.write("unchanged")
        else:
            writer.write("rejected")


struct _Outcome(Movable):
    """What reading the shape of a document found: the sets, or the first rule it breaks."""

    var sets: SMap[Set]
    var error: Optional[PrerequisitesError]

    def __init__(out self):
        self.sets = SMap[Set]()
        self.error = Optional[PrerequisitesError]()

    def refuse(mut self, kind: Int, var text: String):
        self.error = Optional[PrerequisitesError](PrerequisitesError(kind, text^))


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


def _known_names() -> String:
    var names = String()
    var known = KNOWN()
    for i in range(len(known)):
        if i > 0:
            names += ", "
        names += known[i].name()
    return names^


def _group_set(group: String, entry: TomlValue, mut out: _Outcome) raises TomlError:
    """The set of the group `group` whose entry is `entry`, put into `out`, or the rule it breaks."""
    var named = String("host group ", group, ": ")
    var group_ok = True
    try:
        _ = GroupName.parse(group)
    except _:
        group_ok = False
    if not group_ok:
        out.refuse(
            PrerequisitesError.GROUP_NAME,
            String(
                _quoted(group),
                " is not a host group name (1 to 32 bytes of a-z, 0-9 and -, starting with a letter, not ending with - or holding --)",
            ),
        )
        return
    if entry.kind() != TomlKind.TABLE:
        out.refuse(PrerequisitesError.GROUP_NOT_TABLE, named + "it is not a table holding prerequisites")
        return
    var keys = _sorted(entry.keys())
    for i in range(len(keys)):
        if keys[i] != String(_PREREQUISITES):
            out.refuse(
                PrerequisitesError.UNKNOWN_GROUP_KEY,
                named + String("the key ", _quoted(keys[i]), " is not known; it holds only prerequisites"),
            )
            return
    if not entry.has(String(_PREREQUISITES)):
        out.refuse(
            PrerequisitesError.NO_PREREQUISITES,
            named + "prerequisites is missing (write prerequisites = [] for none)",
        )
        return
    ref listed = entry.get(String(_PREREQUISITES))
    if listed.kind() != TomlKind.ARRAY:
        out.refuse(PrerequisitesError.NOT_ARRAY, named + "prerequisites is not an array of strings")
        return
    var names = List[String]()
    for index in range(len(listed)):
        var place = index + 1
        ref item = listed.at(index)
        if item.kind() != TomlKind.STRING:
            out.refuse(PrerequisitesError.NOT_TEXT, named + String("prerequisite ", place, " is not a string"))
            return
        var name = item.as_string()
        if not Prerequisite.parse(name):
            out.refuse(
                PrerequisitesError.UNKNOWN,
                named
                + String(
                    "prerequisite ",
                    place,
                    " is not a prerequisite this release knows (it knows ",
                    _known_names(),
                    ")",
                ),
            )
            return
        names.append(name^)
    var why = String()
    var broken = False
    try:
        check_set(names)
    except e:
        broken = True
        why = String(e)
    if broken:
        out.refuse(PrerequisitesError.SET, named + why)
        return
    out.sets.put(group, Set(names^))


def _shape(document: TomlValue, mut out: _Outcome) raises TomlError:
    """Reads the sets of a parsed document into `out`, or the first rule it breaks, visiting each table's keys in order."""
    var top = _sorted(document.keys())
    for i in range(len(top)):
        if top[i] != String(_GROUPS):
            out.refuse(
                PrerequisitesError.UNKNOWN_KEY,
                String("the key ", _quoted(top[i]), " is not known; the file holds only host-groups"),
            )
            return
        ref groups = document.get(top[i])
        if groups.kind() != TomlKind.TABLE:
            out.refuse(PrerequisitesError.GROUPS_NOT_TABLE, String("host-groups is not a table of host groups"))
            return
        var named = _sorted(groups.keys())
        for j in range(len(named)):
            _group_set(named[j], groups.get(named[j]), out)
            if out.error:
                return


def parse_bytes(text: Span[UInt8, _]) raises PrerequisitesError -> SMap[Set]:
    """The groups' sets of the prerequisites the bytes `text` hold."""
    var document: TomlValue
    try:
        document = parse_toml(text)
    except e:
        if e.refusal == TomlRefusal.NOT_UTF8:
            raise PrerequisitesError(PrerequisitesError.READ, String("stream did not contain valid UTF-8"))
        raise PrerequisitesError(PrerequisitesError.NOT_TOML, String("not TOML: ", e.message))
    var out = _Outcome()
    try:
        _shape(document, out)
    except e:
        out.refuse(PrerequisitesError.NOT_TOML, String("not TOML: ", e.message))
    if out.error:
        raise out.error.take()
    return out.sets.copy()


def parse(text: String) raises PrerequisitesError -> SMap[Set]:
    """The groups' sets of the prerequisites `text` holds."""
    return parse_bytes(text.as_bytes())


def read_file(path: String) raises PrerequisitesError -> SMap[Set]:
    """The sets of the file at `path`: a regular file of at most `MAX_FILE_BYTES`."""
    if not exists(path):
        raise PrerequisitesError(PrerequisitesError.READ, String("No such file or directory (os error 2)"))
    if not isfile(path):
        raise PrerequisitesError(PrerequisitesError.NOT_A_FILE, String("not a regular file"))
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
        raise PrerequisitesError(PrerequisitesError.READ, failed.take())
    if size > MAX_FILE_BYTES:
        raise PrerequisitesError(
            PrerequisitesError.TOO_BIG,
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


struct HostPrerequisites(Copyable, Movable):
    """The host prerequisites file's sets and the reports of the hosts that announced the feature."""

    var _source: Optional[String]
    """The file the sets came from; none without `--host-prerequisites-file`."""
    var _sets: Optional[SMap[Set]]
    """The set of each group the file lists; none without the file."""
    var _reports: SMap[PrerequisitesReport]
    """The last report of each host that announced the feature, keyed by host id."""

    def __init__(out self):
        """No file: no host is ever sent a set."""
        self._source = Optional[String]()
        self._sets = Optional[SMap[Set]]()
        self._reports = SMap[PrerequisitesReport]()

    @staticmethod
    def from_file(path: String) raises PrerequisitesError -> Self:
        """The sets of the file at `path`, which `reload` reads again. Raises the rule the file breaks."""
        var held = Self()
        held._sets = Optional[SMap[Set]](read_file(path))
        held._source = Optional[String](path.copy())
        return held^

    def is_given(self) -> Bool:
        """Whether a file was given: only then is any host sent a set."""
        return Bool(self._source)

    def set_of(self, group: String) -> Optional[Set]:
        """The set the file lists for `group`; none when there is no file or it does not list the group."""
        if not self._sets:
            return Optional[Set]()
        return self._sets.value().get(group)

    def to_send(self, group: String) -> Set:
        """The set a host of `group` is sent: the group's, or the empty set when the file does not list it."""
        var found = self.set_of(group)
        if found:
            return found.take()
        return Set(List[String]())

    def reload(mut self) -> Reload:
        """Reads the file again. Sets that changed are in use from now on; a file that cannot be read or is refused leaves the
        sets in use and is logged as a warning."""
        if not self._source:
            return Reload.UNCHANGED
        var failure = Optional[PrerequisitesError]()
        var fresh = SMap[Set]()
        try:
            fresh = read_file(self._source.value())
        except e:
            failure = Optional[PrerequisitesError](e^)
        if failure:
            warn["the host prerequisites file was not read again: the sets in use stay", "hostkeeper_coordinator_groups.prerequisites"](
                Field("why", ArgStr(String(failure.value())))
            )
            return Reload.REJECTED
        if self._sets and _same_sets(self._sets.value(), fresh):
            return Reload.UNCHANGED
        var groups = len(fresh)
        self._sets = Optional[SMap[Set]](fresh^)
        info["the host prerequisites file changed: its sets are in use", "hostkeeper_coordinator_groups.prerequisites"](
            Field("groups", ArgU64(UInt64(groups)))
        )
        return Reload.APPLIED

    def report_of(self, id: HostId) -> Optional[PrerequisitesReport]:
        """The last report of the host `id`; none for a host that never announced the feature."""
        return self._reports.get(id.as_str())

    def host_count(self) -> Int:
        """The number of hosts that have a report."""
        return len(self._reports)

    def note(mut self, id: HostId, var report: PrerequisitesReport):
        """Notes `report` as the host `id`'s last."""
        self._reports.put(id.as_str(), report^)

    def forget(mut self, id: HostId):
        """Forgets the host `id`'s report, when the host is retired."""
        _ = self._reports.remove(id.as_str())


def kept(said: PrerequisitesReport) -> Optional[PrerequisitesReport]:
    """The report `said` holds, or none when it breaks a rule: a digest that is neither empty nor 64 lower-case hex characters, a
    refusal whose digest is no digest or whose reason is empty, more than `MAX_PREREQUISITES` states, a state whose name is no
    prerequisite name or is named twice. A status value it does not know is kept as it came. The version is cut to `MAX_VERSION`
    bytes and the reasons to `MAX_REASON` bytes at a character boundary."""
    if said.digest.byte_length() > 0 and not is_digest(said.digest):
        return Optional[PrerequisitesReport]()
    var refused = Optional[PrerequisitesRefusal]()
    if said.refused:
        ref refusal = said.refused.value()
        if not is_digest(refusal.digest) or refusal.reason.byte_length() == 0:
            return Optional[PrerequisitesReport]()
        refused = Optional[PrerequisitesRefusal](PrerequisitesRefusal(refusal.digest.copy(), cut_text(refusal.reason, MAX_REASON)))
    if len(said.states) > MAX_PREREQUISITES:
        return Optional[PrerequisitesReport]()
    var names = List[String]()
    var states = List[PrerequisiteState]()
    for i in range(len(said.states)):
        ref state = said.states[i]
        if not is_name(state.name):
            return Optional[PrerequisitesReport]()
        for j in range(len(names)):
            if names[j] == state.name:
                return Optional[PrerequisitesReport]()
        names.append(state.name.copy())
        var cut = state.copy()
        cut.version = cut_text(state.version, MAX_VERSION)
        cut.reason = cut_text(state.reason, MAX_REASON)
        states.append(cut^)
    return Optional[PrerequisitesReport](PrerequisitesReport(said.digest.copy(), refused^, states^))


def holds(report: PrerequisitesReport, digest: String) -> Bool:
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


def hear_prerequisites[B: Backend](
    c: Coordinator[B], mut held: HostPrerequisites, who: Identity, request: HeartbeatRequest
):
    """Notes what a heartbeat over gRPC from `who` said of the prerequisites, when its daemon announced the feature: the report, or
    the empty one when it sent none; a report that breaks a rule is counted and logged as a dropped fact, and the one read before
    is kept."""
    if not announces(request):
        return
    var report = Optional[PrerequisitesReport]()
    if request.prerequisites:
        report = kept(request.prerequisites.value())
    else:
        report = Optional[PrerequisitesReport](PrerequisitesReport(String(), Optional[PrerequisitesRefusal](), List[PrerequisiteState]()))
    if report:
        held.note(who.host_id.copy(), report.take())
        return
    var facts = List[String]()
    facts.append(String(FACT))
    _ = c.core.note_extras_dropped(who, "the prerequisites report breaks a rule", facts)


def prerequisites_for[B: Backend, S: Seams, E: EnrolledHosts](
    c: Coordinator[B],
    mut seams: S,
    held: HostPrerequisites,
    enrolled: E,
    who: Identity,
    request: HeartbeatRequest,
) -> Optional[ProtoPrerequisites]:
    """The host prerequisites the answer to a heartbeat over gRPC from `who` carries, if it carries them: when the daemon
    announced the feature, this coordinator advertises it and was given a file, and the host's report holds neither the digest of
    the set nor refused it. The set is that of the host's group, read under the fleet's lock so that a move refused after it wrote
    the host's new group is never seen. A group that cannot be read gives none: the next heartbeat tries again."""
    if not announces(request) or not held.is_given():
        return Optional[ProtoPrerequisites]()
    var advertised = False
    for i in range(len(c.core.features)):
        if c.core.features[i] == String(FEATURE):
            advertised = True
    if not advertised:
        return Optional[ProtoPrerequisites]()
    c.core.lock_fleet(seams)
    var group = approved_group(enrolled, who)
    c.core.unlock_fleet()
    if not group:
        return Optional[ProtoPrerequisites]()
    var set = held.to_send(group.value())
    var said = held.report_of(who.host_id).or_else(
        PrerequisitesReport(String(), Optional[PrerequisitesRefusal](), List[PrerequisiteState]())
    )
    if holds(said, set.digest):
        return Optional[ProtoPrerequisites]()
    return Optional[ProtoPrerequisites](set.to_proto())
