# =============================================================================
# health_state_io.mojo -- the state file health-state.json: its bytes, read and written.
# =============================================================================
#
# The port of `read`, `write`, `Read` and the serde of the types of crates/hostkeeper-daemon/src/health_state.rs, and of
# `write_atomic` of crates/hostkeeper-daemon/src/files.rs (docs/design/host-health-alerts.md sections 4.1 and 4.4). The file is
# JSON, written whole (a temporary file, fsync, rename, directory fsync) after every change; both builds of the daemon read and
# write it (docs/design/mojo-hostkeeper.md section 5.1), so `render` writes the bytes `serde_json::to_vec` writes for the same
# file: the fields in the order of the structs, no white space, each string escaped as serde_json escapes it, the `BTreeMap`s by
# key, a number as its decimal digits.
#
# **Read.** A file that is not there is a host the daemon has not run on, or whose state directory was wiped: nothing held, no
# marker (`Read.ABSENT`). A file that does not parse is moved aside, to `HEALTH_FILE_ASIDE` (one moved aside before is
# replaced), and read as one that is not there (`Read.ASIDE`); so is a file written on another machine (both machine ids known,
# and different), whose records and marks are not this host's. A field this release does not know is passed over, and one it
# knows that the file lacks takes its default, so a file of a release before or after this one reads (B8: the format only
# grows). A marker this release does not know reads as `Marker.UNKNOWN`.
#
# Deviations from the Rust:
#   * The closure `&dyn Fn(WriteStep) -> bool` that stops a write at a step is `WriteGate`, a value that names the one step it
#     stops at (or none), as in `hostkeeper_daemon.files`; this package cannot import the daemon, so the gate and the gated
#     write are here, over `hostkeeper_steps._sys`'s own file calls.
#   * The text of "it does not parse" is komira's parser's or this file's (`invalid type: ..., expected ...`, as serde writes
#     them), not serde_json's with its line and column; a member that is `null` reads as absent (a default), where serde
#     refuses a `null` for a field that is not an `Option`; a member named twice reads its first, where serde refuses the
#     file. Both only accept more than the Rust does.
#   * A file that is not UTF-8 does not parse, as for serde_json.
#   * `Read` is a struct of a kind and its parts (`ABSENT`, `READ`, `ASIDE`), with `moved` as an optional error text.
# =============================================================================

from json import JSON_ARRAY, JsonValue
from libc.at_calls import OpenFlags

from hostkeeper_steps._json import (
    JsonShape,
    expect_object,
    opt_array,
    opt_bool,
    opt_i32,
    opt_object,
    opt_string,
    opt_u32,
    opt_u64,
    parse,
)
from hostkeeper_steps._sys import (
    IoError,
    _fchmod,
    _fsync,
    _open,
    _write_all,
    fsync_dir,
    join,
    read_file,
    rename,
)
from hostkeeper_steps._text import is_utf8

from hostkeeper_daemon_health.health_state import (
    HEALTH_FILE,
    HEALTH_FILE_ASIDE,
    Held,
    HealthFile,
    Marker,
    Queue,
    RunJob,
    RunSample,
    RunService,
    RunsRing,
    SourceMark,
    byte_less,
)


@fieldwise_init
struct WriteStep(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where a durable write is, for a test that stops the daemon there."""

    var kind: Int
    """Which: `BEFORE_RENAME` or `AFTER_RENAME`."""

    comptime BEFORE_RENAME = WriteStep(0)
    """The temporary file is written and fsynced; the rename has not happened."""
    comptime AFTER_RENAME = WriteStep(1)
    """The rename and the directory's fsync have happened."""

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `BeforeRename` or `AfterRename`."""
        if self.kind == 0:
            writer.write("BeforeRename")
        else:
            writer.write("AfterRename")


struct WriteGate(Copyable, Movable):
    """Which step of a durable write, if any, a test stops at: the data form of the Rust `&dyn Fn(WriteStep) -> bool`."""

    var _stops: Optional[WriteStep]

    def __init__(out self, stops: Optional[WriteStep]):
        self._stops = stops

    @staticmethod
    def never() -> Self:
        """The gate nothing stops at: the daemon's own."""
        return Self(Optional[WriteStep]())

    @staticmethod
    def at(step: WriteStep) -> Self:
        """The gate that stops at `step`."""
        return Self(Optional[WriteStep](step))

    def stops(self, step: WriteStep) -> Bool:
        """Whether a write stops at `step`."""
        if not self._stops:
            return False
        return self._stops.value() == step


def crossed(gate: WriteGate, step: WriteStep) raises IoError:
    """Raises `stopped at <step>` when `gate` stops there, as a crash at that step would."""
    if gate.stops(step):
        raise IoError.other("stopped at " + String(step))


def write_atomic(dir: String, name: String, bytes: Span[UInt8, _], gate: WriteGate) raises IoError:
    """Writes `bytes` to `dir/name`, mode 0600: a temporary file, fsync, rename, directory fsync. `gate` stops the write at a
    `WriteStep` with an error, as a crash would."""
    var tmp = join(dir, name + ".tmp")
    var fd = _open(tmp, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o600)
    _fchmod(fd, 0o600)
    _write_all(fd, bytes, tmp)
    _fsync(fd)
    _ = fd^
    crossed(gate, WriteStep.BEFORE_RENAME)
    rename(tmp, join(dir, name))
    fsync_dir(dir)
    crossed(gate, WriteStep.AFTER_RENAME)


comptime _HEX = "0123456789abcdef"


def _put(mut out: List[UInt8], text: String):
    """Appends the bytes of `text` to `out`."""
    var b = text.as_bytes()
    for i in range(len(b)):
        out.append(b[i])


def _put_json(mut out: List[UInt8], text: String):
    """Appends `text` as a JSON string, escaped as `serde_json` escapes it: `"` and `\\`, the control characters below 0x20 as
    `\\b`, `\\f`, `\\n`, `\\r`, `\\t` or `\\u00xx` in lower-case hex; `/`, DEL and every non-ASCII byte as they are."""
    var hex = _HEX.as_bytes()
    var b = text.as_bytes()
    out.append(UInt8(ord('"')))
    for i in range(len(b)):
        var c = b[i]
        if c == UInt8(ord('"')):
            _put(out, '\\"')
        elif c == UInt8(ord("\\")):
            _put(out, "\\\\")
        elif c == 0x08:
            _put(out, "\\b")
        elif c == 0x0C:
            _put(out, "\\f")
        elif c == 0x0A:
            _put(out, "\\n")
        elif c == 0x0D:
            _put(out, "\\r")
        elif c == 0x09:
            _put(out, "\\t")
        elif c < 0x20:
            _put(out, "\\u00")
            out.append(hex[Int(c) // 16])
            out.append(hex[Int(c) % 16])
        else:
            out.append(c)
    out.append(UInt8(ord('"')))


def _put_bool(mut out: List[UInt8], value: Bool):
    _put(out, "true" if value else "false")


def _put_held(mut out: List[UInt8], held: Held):
    _put(out, '{"event_id":')
    _put_json(out, held.event_id)
    _put(out, ',"time_unix":' + String(held.time_unix) + ',"of_previous_boot":')
    _put_bool(out, held.of_previous_boot)
    _put(out, ',"component":' + String(held.component) + ',"subject":')
    _put_json(out, held.subject)
    _put(out, ',"severity":' + String(held.severity) + ',"state":' + String(held.state) + ',"source":')
    _put_json(out, held.source)
    _put(out, ',"code":')
    _put_json(out, held.code)
    _put(out, ',"message":')
    _put_json(out, held.message)
    _put(out, ',"raw":')
    _put_json(out, held.raw)
    _put(out, ',"about":')
    _put_json(out, held.about)
    _put(out, ',"count":' + String(held.count) + ',"seq":' + String(held.seq) + "}")


def _put_runs(mut out: List[UInt8], runs: RunsRing):
    _put(out, '{"services":{')
    for s in range(len(runs.services)):
        if s > 0:
            _put(out, ",")
        _put_json(out, runs.services[s].name)
        _put(out, ":{")
        for j in range(len(runs.services[s].jobs)):
            if j > 0:
                _put(out, ",")
            _put_json(out, runs.services[s].jobs[j].name)
            _put(out, ":[")
            for k in range(len(runs.services[s].jobs[j].samples)):
                if k > 0:
                    _put(out, ",")
                ref sample = runs.services[s].jobs[j].samples[k]
                _put(out, '{"at":' + String(sample.at) + ',"count":' + String(sample.count) + "}")
            _put(out, "]")
        _put(out, "}")
    _put(out, "}}")


def render(file: HealthFile) -> List[UInt8]:
    """The bytes of the state file that holds `file`: what `serde_json::to_vec` writes for the same `HealthFile`."""
    var out = List[UInt8]()
    _put(out, '{"machine_id":')
    _put_json(out, file.machine_id)
    _put(out, ',"boot_id":')
    _put_json(out, file.boot_id)
    _put(out, ',"boot_unix":' + String(file.boot_unix) + ',"marker":')
    _put_json(out, file.marker.text())
    _put(out, ',"previous_clean":')
    _put_bool(out, file.previous_clean)
    _put(out, ',"previous_boot_id":')
    _put_json(out, file.previous_boot_id)
    _put(out, ',"previous_boot_unix":' + String(file.previous_boot_unix) + ',"held":{"records":[')
    for i in range(len(file.held.records)):
        if i > 0:
            _put(out, ",")
        _put_held(out, file.held.records[i])
    _put(out, '],"next_seq":' + String(file.held.next_seq) + '},"sources":{')
    for i in range(len(file.sources.names)):
        if i > 0:
            _put(out, ",")
        _put_json(out, file.sources.names[i])
        _put(out, ':{"first_read_unix":' + String(file.sources.marks[i].first_read_unix) + ',"mark":')
        _put_json(out, file.sources.marks[i].mark)
        _put(out, "}")
    _put(out, '},"runs":')
    _put_runs(out, file.runs)
    _put(out, "}")
    return out^


def _text(obj: JsonValue, key: String) raises JsonShape -> String:
    """The string member `key`; none (absent or `null`) reads as empty."""
    var member = opt_string(obj, key)
    if member:
        return member.take()
    return String()


def _u64(obj: JsonValue, key: String) raises JsonShape -> UInt64:
    """The `u64` member `key`; none reads as 0."""
    var member = opt_u64(obj, key)
    if member:
        return member.value()
    return 0


def _flag(obj: JsonValue, key: String) raises JsonShape -> Bool:
    """The boolean member `key`; none reads as false."""
    var member = opt_bool(obj, key)
    if member:
        return member.value()
    return False


def _held_of(obj: JsonValue) raises JsonShape -> Held:
    """The record of a JSON object, each field it lacks its default."""
    expect_object(obj, "struct Held")
    var component = opt_i32(obj, "component")
    var severity = opt_i32(obj, "severity")
    var state = opt_i32(obj, "state")
    return Held(
        _text(obj, "event_id"),
        _u64(obj, "time_unix"),
        _flag(obj, "of_previous_boot"),
        Int(component.value()) if component else 0,
        _text(obj, "subject"),
        Int(severity.value()) if severity else 0,
        Int(state.value()) if state else 0,
        _text(obj, "source"),
        _text(obj, "code"),
        _text(obj, "message"),
        _text(obj, "raw"),
        _text(obj, "about"),
        _u64(obj, "count"),
        _u64(obj, "seq"),
    )


def _queue_of(obj: JsonValue) raises JsonShape -> Queue:
    expect_object(obj, "struct Queue")
    var queue = Queue()
    var records = opt_array(obj, "records")
    if records:
        for i in range(len(records.value().children)):
            queue.records.append(_held_of(records.value().children[i]))
    queue.next_seq = _u64(obj, "next_seq")
    return queue^


def _put_job(mut jobs: List[RunJob], var job: RunJob):
    """Keeps `job` among `jobs` in the byte order of the names, in place of a job of its name."""
    var at = 0
    while at < len(jobs) and byte_less(jobs[at].name, job.name):
        at += 1
    if at < len(jobs) and jobs[at].name == job.name:
        jobs[at] = job^
    else:
        jobs.insert(at, job^)


def _put_service(mut services: List[RunService], var service: RunService):
    """Keeps `service` among `services` in the byte order of the names, in place of a service of its name."""
    var at = 0
    while at < len(services) and byte_less(services[at].name, service.name):
        at += 1
    if at < len(services) and services[at].name == service.name:
        services[at] = service^
    else:
        services.insert(at, service^)


def _sample_of(obj: JsonValue) raises JsonShape -> RunSample:
    expect_object(obj, "struct RunSample")
    var count = opt_u32(obj, "count")
    return RunSample(_u64(obj, "at"), count.value() if count else UInt32(0))


def _runs_of(obj: JsonValue) raises JsonShape -> RunsRing:
    expect_object(obj, "struct RunsRing")
    var ring = RunsRing()
    var services = opt_object(obj, "services", "a map")
    if not services:
        return ring^
    ref members = services.value()
    for s in range(len(members.obj_keys)):
        expect_object(members.children[s], "a map")
        var jobs = List[RunJob]()
        ref by_job = members.children[s]
        for j in range(len(by_job.obj_keys)):
            if by_job.children[j].kind != JSON_ARRAY:
                raise JsonShape.invalid_type(by_job.children[j], "a sequence")
            var samples = List[RunSample]()
            for k in range(len(by_job.children[j].children)):
                samples.append(_sample_of(by_job.children[j].children[k]))
            _put_job(jobs, RunJob(by_job.obj_keys[j], samples^))
        _put_service(ring.services, RunService(members.obj_keys[s], jobs^))
    return ring^


def parse_health(text: String) raises JsonShape -> HealthFile:
    """The state file `text` holds, as the Rust `HealthFile` derives its reading: a field it lacks takes its default, one it does
    not know is passed over."""
    var obj = parse(text)
    expect_object(obj, "struct HealthFile")
    var file = HealthFile()
    file.machine_id = _text(obj, "machine_id")
    file.boot_id = _text(obj, "boot_id")
    file.boot_unix = _u64(obj, "boot_unix")
    var marker = opt_string(obj, "marker")
    if marker:
        if marker.value() == "running":
            file.marker = Marker.RUNNING
        elif marker.value() == "clean":
            file.marker = Marker.CLEAN
        else:
            file.marker = Marker.UNKNOWN
    file.previous_clean = _flag(obj, "previous_clean")
    file.previous_boot_id = _text(obj, "previous_boot_id")
    file.previous_boot_unix = _u64(obj, "previous_boot_unix")
    var held = opt_object(obj, "held", "struct Queue")
    if held:
        file.held = _queue_of(held.value())
    var sources = opt_object(obj, "sources", "a map")
    if sources:
        ref members = sources.value()
        for i in range(len(members.obj_keys)):
            expect_object(members.children[i], "struct SourceMark")
            file.sources.put(
                members.obj_keys[i], SourceMark(_u64(members.children[i], "first_read_unix"), _text(members.children[i], "mark"))
            )
    var runs = opt_object(obj, "runs", "struct RunsRing")
    if runs:
        file.runs = _runs_of(runs.value())
    return file^


struct Read(Movable):
    """What reading the state file came to."""

    comptime ABSENT: Int = 0
    """There is no state file."""
    comptime READ: Int = 1
    """The state file, read: `file`."""
    comptime ASIDE: Int = 2
    """The state file could not be read, did not parse, or another machine wrote it: it was moved aside to `HEALTH_FILE_ASIDE`
    (`moved`, or why it could not be) and is read as absent. `why` says what was wrong with it."""

    var kind: Int
    """Which of the three this is."""
    var file: HealthFile
    """The file, for `READ`; a file holding nothing otherwise."""
    var why: String
    """What was wrong with the file, for `ASIDE`."""
    var move_error: Optional[String]
    """Why the file could not be moved aside, for `ASIDE`; none when it was."""

    def __init__(out self, kind: Int, var file: HealthFile, why: String, var move_error: Optional[String]):
        self.kind = kind
        self.file = file^
        self.why = why.copy()
        self.move_error = move_error^


def _aside(state_dir: String, why: String) -> Read:
    """Moves the state file aside to `HEALTH_FILE_ASIDE` and says what was wrong with it."""
    var move_error = Optional[String]()
    try:
        rename(join(state_dir, HEALTH_FILE), join(state_dir, HEALTH_FILE_ASIDE))
    except e:
        move_error = Optional[String](String(e))
    return Read(Read.ASIDE, HealthFile(), why, move_error^)


def read(state_dir: String, machine_id: String) -> Read:
    """Reads the state file of `state_dir`, written on the machine `machine_id` (empty when the host has none to read, which any
    file matches)."""
    var bytes: List[UInt8]
    try:
        bytes = read_file(join(state_dir, HEALTH_FILE))
    except e:
        if e.kind == IoError.NOT_FOUND:
            return Read(Read.ABSENT, HealthFile(), String(), Optional[String]())
        return _aside(state_dir, "it cannot be read: " + String(e))
    var file: HealthFile
    try:
        if not is_utf8(Span(bytes)):
            raise JsonShape.syntax("stream did not contain valid UTF-8")
        file = parse_health(String(unsafe_from_utf8=Span(bytes)))
    except e:
        return _aside(state_dir, "it does not parse: " + String(e))
    if file.machine_id.byte_length() > 0 and machine_id.byte_length() > 0 and file.machine_id != machine_id:
        return _aside(state_dir, "machine " + file.machine_id + " wrote it, not this one")
    return Read(Read.READ, file^, String(), Optional[String]())


def write(state_dir: String, file: HealthFile, gate: WriteGate) raises IoError:
    """Writes `file` whole to the state file of `state_dir`; `gate` is asked at each `WriteStep` (`write_atomic`). Raises the
    write's own error."""
    var bytes = render(file)
    write_atomic(state_dir, HEALTH_FILE, Span(bytes), gate)
