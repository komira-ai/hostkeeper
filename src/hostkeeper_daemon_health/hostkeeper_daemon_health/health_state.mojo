# =============================================================================
# health_state.mojo -- the daemon's state file of its host's hardware health: what it holds, and the queue of held records.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/health_state.rs, less its reading and writing (`health_state_io`): the types of
# the file (docs/design/host-health-alerts.md sections 4.1 and 4.4) and the queue of records not yet written to the host's log.
# The file holds the machine it was written on, the boot it was last written in, the clean-shutdown marker of that boot,
# whether the boot before it ended with one, which boot that was, the held records (`Queue`), each source's high-water mark
# (`SourceMark`) and, on a Mac, the `runs` ring of its services' launchd jobs (`RunsRing`).
#
# **Held records.** `Queue.hold` keeps a record by its `event_id`, once: a record held again is passed over. Each text is cut to
# its bound (`health_bounds`, at a character boundary); a record whose `event_id` is empty or longer than its bound is refused.
# Past `MAX_HELD` records, the `info` records of one source, the source of the oldest `info` record that has two or more, are
# folded into one `info` record that counts them (code `FOLDED_CODE`); no `warning` or `critical` record is ever folded or
# dropped, so a queue of more than `MAX_HELD` holds those alone past its bound. `Queue.to_send` gives the records of the next
# heartbeat, at most `MAX_EVENTS`: the most severe first, then the oldest, then the first held. `Queue.written` drops the
# records the coordinator wrote.
#
# Deviations from the Rust:
#   * `Result<bool, Refused>` of `hold` is `raises Refused`. `Held.component`, `severity` and `state` are `Int` (the `i32` of the
#     file; the generated enums are wrappers of an `Int`).
#   * The `BTreeMap`s of the file (`sources`, and the three levels of `runs`) are lists kept in the byte order of their keys,
#     which is the order serde writes a `BTreeMap` in; `SourceMarks.put` and the readers of `health_state_io` keep them so.
#   * The `runs` ring is data here: the rules over it (`record`, with its windows, `RECENT_SECS` and `MAX_RUN_SAMPLES`) are the
#     function `mac_runs.record`, which `HealthKeeper.runs` calls. The ring is read and written back as the Rust writes it, so a
#     file a Mac's Rust daemon wrote survives a Mojo read and write.
#   * `cut` is `health_bounds.cut`, the one cut of the package.
#   * `Marker` is not `Default`: `Marker.RUNNING` is what a file without a marker reads as (`HealthFile.__init__`).
# =============================================================================

from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
)

from hostkeeper_daemon_health.health_bounds import (
    MAX_CODE,
    MAX_EVENT_ID,
    MAX_EVENTS,
    MAX_MESSAGE,
    MAX_RAW,
    MAX_SOURCE,
    MAX_SUBJECT,
    cut,
)

comptime HEALTH_FILE = "health-state.json"
"""The state file, in the state directory."""

comptime HEALTH_FILE_ASIDE = "health-state.json.corrupt"
"""Where a state file that does not parse, or that another machine wrote, is moved."""

comptime MAX_HELD: Int = 256
"""The most records the queue holds before it folds `info` records."""

comptime FOLDED_CODE = "folded"
"""The `code` of a record that stands for `info` records folded into it."""


struct Marker(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The clean-shutdown marker of the boot the file was last written in."""

    comptime RUNNING = Marker(0)
    """The daemon runs, or ran and did not stop with the system: what it writes at its start."""
    comptime CLEAN = Marker(1)
    """The daemon stopped because the system was going down (an orderly shutdown or reboot)."""
    comptime UNKNOWN = Marker(2)
    """A marker this release does not know, which a later release wrote: read as not clean, so the rest of the file still reads."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def text(self) -> String:
        """The word the file holds: `running`, `clean` or `unknown`."""
        if self.kind == 0:
            return "running"
        if self.kind == 1:
            return "clean"
        return "unknown"

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Running`, `Clean` or `Unknown`."""
        if self.kind == 0:
            writer.write("Running")
        elif self.kind == 1:
            writer.write("Clean")
        else:
            writer.write("Unknown")


def byte_less(a: String, b: String) -> Bool:
    """Whether `a` sorts before `b` by bytes, as Rust orders two `String`s (the order of a `BTreeMap`'s keys)."""
    var x = a.as_bytes()
    var y = b.as_bytes()
    var n = min(len(x), len(y))
    for i in range(n):
        if x[i] != y[i]:
            return x[i] < y[i]
    return len(x) < len(y)


struct SourceMark(Copyable, Movable):
    """What a source last read, so that it reads only what is newer (a SEL's last record id and add time, a journal's cursor):
    its own words, which only it reads."""

    var first_read_unix: UInt64
    """When the daemon first read the source on this host, Unix seconds: the records of that first read older than the history
    window are history (`host_health`)."""
    var mark: String
    """The source's high-water mark."""

    def __init__(out self, first_read_unix: UInt64, mark: String):
        self.first_read_unix = first_read_unix
        self.mark = mark.copy()


struct SourceMarks(Copyable, Movable):
    """Each source's mark, by the source's token: the file's `sources` map, its keys in byte order."""

    var names: List[String]
    """The tokens, sorted."""
    var marks: List[SourceMark]
    """The mark of `names[i]`."""

    def __init__(out self):
        self.names = List[String]()
        self.marks = List[SourceMark]()

    def find(self, name: String) -> Int:
        """The place of `name`, or -1 when no mark is kept for it."""
        for i in range(len(self.names)):
            if self.names[i] == name:
                return i
        return -1

    def put(mut self, name: String, var mark: SourceMark):
        """Keeps `mark` for `name`, in place of the one it had."""
        var at = 0
        while at < len(self.names) and byte_less(self.names[at], name):
            at += 1
        if at < len(self.names) and self.names[at] == name:
            self.marks[at] = mark^
        else:
            self.names.insert(at, name.copy())
            self.marks.insert(at, mark^)


@fieldwise_init
struct Held(Copyable, Movable):
    """One record held until the coordinator writes it: a `HardwareEvent`, with how many records it stands for and the order it
    was held in."""

    var event_id: String
    var time_unix: UInt64
    var of_previous_boot: Bool
    var component: Int
    var subject: String
    var severity: Int
    var state: Int
    var source: String
    var code: String
    var message: String
    var raw: String
    var about: String
    var count: UInt64
    """How many records it stands for: 1, or more for a fold."""
    var seq: UInt64
    """Its place in the order records were held in, the earliest lowest."""

    @staticmethod
    def blank() -> Self:
        """The record of a file that holds none of its fields: every field its default."""
        return Self(
            String(), 0, False, 0, String(), 0, 0, String(), String(), String(), String(), String(), 0, 0
        )

    def event(self) -> HardwareEvent:
        """The record as the heartbeat carries it."""
        return HardwareEvent(
            self.event_id.copy(),
            self.time_unix,
            self.of_previous_boot,
            HardwareComponent(self.component),
            self.subject.copy(),
            HardwareSeverity(self.severity),
            HardwareEventState(self.state),
            self.source.copy(),
            self.code.copy(),
            self.message.copy(),
            self.raw.copy(),
            self.about.copy(),
        )

    def is_info(self) -> Bool:
        """Whether its severity is `info`."""
        return self.severity == HardwareSeverity.HARDWARE_SEVERITY_INFO


@fieldwise_init
struct Refused(Copyable, Equatable, Movable, Writable):
    """Why a record was not held: its `event_id` is empty, or longer than its bound."""

    var size: Int
    """The bytes of its `event_id`."""

    def __eq__(self, other: Self) -> Bool:
        return self.size == other.size

    def __ne__(self, other: Self) -> Bool:
        return self.size != other.size

    def write_to(self, mut writer: Some[Writer]):
        writer.write("its event_id is ", self.size, " bytes, not 1 to ", MAX_EVENT_ID)


def _before(a: Held, b: Held) -> Bool:
    """Whether `a` is sent before `b`: the more severe, then the older by the source's time, then the first held."""
    if a.severity != b.severity:
        return a.severity > b.severity
    if a.time_unix != b.time_unix:
        return a.time_unix < b.time_unix
    return a.seq < b.seq


def _older(a: Held, b: Held) -> Bool:
    """Whether `a` is older than `b` by (time, seq): the key a fold picks the oldest and the newest by."""
    if a.time_unix != b.time_unix:
        return a.time_unix < b.time_unix
    return a.seq < b.seq


struct Queue(Copyable, Movable):
    """The records held until the coordinator writes them."""

    var records: List[Held]
    var next_seq: UInt64
    """The `seq` the next record held takes."""

    def __init__(out self):
        self.records = List[Held]()
        self.next_seq = 0

    def hold(mut self, event: HardwareEvent) raises Refused -> Bool:
        """Holds `event`, its texts cut to their bounds: True when it is held now, False when a record of its `event_id` was held
        already. Past `MAX_HELD` it folds `info` records (the module's doc). Raises `Refused` when its `event_id` is empty or past
        its bound."""
        var size = event.event_id.byte_length()
        if size == 0 or size > MAX_EVENT_ID:
            raise Refused(size)
        for i in range(len(self.records)):
            if self.records[i].event_id == event.event_id:
                return False
        var seq = self._take_seq()
        self.records.append(
            Held(
                event.event_id.copy(),
                event.time_unix,
                event.of_previous_boot,
                event.component.value,
                cut(event.subject, MAX_SUBJECT),
                event.severity.value,
                event.state.value,
                cut(event.source, MAX_SOURCE),
                cut(event.code, MAX_CODE),
                cut(event.message, MAX_MESSAGE),
                cut(event.raw, MAX_RAW),
                cut(event.about, MAX_EVENT_ID),
                1,
                seq,
            )
        )
        while len(self.records) > MAX_HELD and self._fold():
            pass
        return True

    def to_send(self) -> List[HardwareEvent]:
        """The records of the next heartbeat: at most `MAX_EVENTS`, the most severe first, then the oldest by the source's time,
        then the first held."""
        var order = List[Int]()
        for i in range(len(self.records)):
            var at = len(order)
            while at > 0 and _before(self.records[i], self.records[order[at - 1]]):
                at -= 1
            order.insert(at, i)
        var out = List[HardwareEvent]()
        for k in range(min(len(order), MAX_EVENTS)):
            out.append(self.records[order[k]].event())
        return out^

    def written(mut self, event_ids: List[String]) -> Int:
        """Drops the records named in `event_ids`; how many it dropped."""
        var kept = List[Held]()
        var dropped = 0
        for i in range(len(self.records)):
            var named = False
            for k in range(len(event_ids)):
                if event_ids[k] == self.records[i].event_id:
                    named = True
            if named:
                dropped += 1
            else:
                kept.append(self.records[i].copy())
        self.records = kept^
        return dropped

    def _take_seq(mut self) -> UInt64:
        """The `seq` the next record takes; the counter stops at the largest number."""
        var seq = self.next_seq
        if self.next_seq < UInt64(18446744073709551615):
            self.next_seq += 1
        return seq

    def _fold(mut self) -> Bool:
        """Folds the `info` records of the source of the oldest `info` record whose source holds two or more into one record, held
        where the oldest of them was; False when no source holds two."""
        var sources = List[String]()
        var counts = List[Int]()
        for i in range(len(self.records)):
            if not self.records[i].is_info():
                continue
            var at = -1
            for k in range(len(sources)):
                if sources[k] == self.records[i].source:
                    at = k
            if at < 0:
                sources.append(self.records[i].source.copy())
                counts.append(1)
            else:
                counts[at] += 1
        var best = -1
        for i in range(len(self.records)):
            if not self.records[i].is_info():
                continue
            var n = 0
            for k in range(len(sources)):
                if sources[k] == self.records[i].source:
                    n = counts[k]
            if n > 1 and (best < 0 or _older(self.records[i], self.records[best])):
                best = i
        if best < 0:
            return False
        var source = self.records[best].source.copy()
        var kept = List[Held]()
        var count = UInt64(0)
        var oldest = Held.blank()
        var newest = Held.blank()
        var first = True
        for i in range(len(self.records)):
            ref r = self.records[i]
            if not (r.is_info() and r.source == source):
                kept.append(r.copy())
                continue
            count += r.count
            if first or _older(r, oldest):
                oldest = r.copy()
            if first or not _older(r, newest):
                newest = r.copy()
            first = False
        self.records = kept^
        var fresh = self._take_seq()
        self.records.append(
            Held(
                cut("fold:" + source + ":" + String(oldest.time_unix) + ":" + String(fresh), MAX_EVENT_ID),
                oldest.time_unix,
                oldest.of_previous_boot,
                oldest.component,
                oldest.subject.copy(),
                oldest.severity,
                HardwareEventState.HARDWARE_EVENT_STATE_EVENT,
                oldest.source.copy(),
                String(FOLDED_CODE),
                cut(String(count) + " info records of " + source + " folded into one while held", MAX_MESSAGE),
                newest.raw.copy(),
                String(),
                count,
                oldest.seq,
            )
        )
        return True


struct RunSample(Copyable, Movable):
    """One count of a launchd job and when it was seen: a sample of a Mac's `runs` ring, held as data."""

    var at: UInt64
    """When, Unix seconds."""
    var count: UInt32
    """The job's count then."""

    def __init__(out self, at: UInt64, count: UInt32):
        self.at = at
        self.count = count


struct RunJob(Copyable, Movable):
    """The samples of one launchd job of a service."""

    var name: String
    var samples: List[RunSample]

    def __init__(out self, name: String, var samples: List[RunSample]):
        self.name = name.copy()
        self.samples = samples^


struct RunService(Copyable, Movable):
    """The jobs of one service, in the byte order of their names."""

    var name: String
    var jobs: List[RunJob]

    def __init__(out self, name: String, var jobs: List[RunJob]):
        self.name = name.copy()
        self.jobs = jobs^


struct RunsRing(Copyable, Movable):
    """On a Mac, the recent counts of its services' launchd jobs, kept in the state file; empty elsewhere, and in a file of a
    release before it. Its rules are `mac_runs.record`'s."""

    var services: List[RunService]
    """The services, in the byte order of their names."""

    def __init__(out self):
        self.services = List[RunService]()


struct HealthFile(Copyable, Movable):
    """The state file's contents."""

    var machine_id: String
    """The machine it was written on (`/etc/machine-id`); empty where the host has none to read."""
    var boot_id: String
    """The boot it was last written in; empty when the daemon could not read it."""
    var boot_unix: UInt64
    """When that boot began, Unix seconds; 0 when not read."""
    var marker: Marker
    """The clean-shutdown marker of that boot."""
    var previous_clean: Bool
    """Whether the boot before that one ended with its clean-shutdown marker, as the daemon found at the first start of that boot."""
    var previous_boot_id: String
    """The boot before that one, as the daemon found it at the first start of that boot; empty when it found none (no file, a
    file moved aside, a file with no boot id)."""
    var previous_boot_unix: UInt64
    """When that boot before began, Unix seconds; 0 when not read."""
    var held: Queue
    """The records not yet written to the host's log."""
    var sources: SourceMarks
    """Each source's mark, by the source's token."""
    var runs: RunsRing
    """On a Mac, the recent counts of its services' launchd jobs; empty elsewhere."""

    def __init__(out self):
        """A file that holds nothing: what a host the daemon has not run on reads as."""
        self.machine_id = String()
        self.boot_id = String()
        self.boot_unix = 0
        self.marker = Marker.RUNNING
        self.previous_clean = False
        self.previous_boot_id = String()
        self.previous_boot_unix = 0
        self.held = Queue()
        self.sources = SourceMarks()
        self.runs = RunsRing()
