# =============================================================================
# replace.mojo -- the swap of the old coordinator container for the new one,
# the way back, and the removal of old downloads.
# =============================================================================
#
# The port of `replace`, `ready`, `finish`, `roll_back` and `prune` of
# crates/xtask/src/coordinator_update.rs (steps 9 of its module doc). The new
# container is created, the old one stopped, the new one started and polled
# until it is ready; then the old one is deleted (its volumes stay) and the
# new one takes its name. A new container that is not ready is stopped and
# deleted, the old one is started again, and the version is marked failed.
#
# Deviations from the Rust, none of behaviour: the functions take the values
# they read of `Flags` as a `Swap` (update.mojo imports this module, so this
# module cannot import `Flags`), they raise a `StepError` that update.mojo
# turns into its `UpdateError` of the same kind and text, and `prune` returns
# the versions it removed, from which update.mojo writes the report lines. The
# JSON helpers at the top are what the Rust gets from `serde_json::Value`'s
# indexing, where a missing member is null.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_update.contract import Version
from hostkeeper_coordinator_update.files import (
    IoError,
    is_dir,
    join,
    list_names,
    remove_tree,
    write_file,
)
from hostkeeper_coordinator_update.ports import Engine, Pause, PortError, Probe, Probed

comptime LOG_LINES: UInt32 = 50
"""How many lines of a new container's log a failed update reports."""


def json_field(value: JsonValue, key: String) -> JsonValue:
    """The member `key` of the object `value`; null when `value` is not an
    object or has no such member (Rust's `value[key]`)."""
    if value.has(key):
        try:
            return value.get(key)
        except:
            # `has` said the member is there: this cannot happen.
            pass
    return JsonValue.null()


def json_path(value: JsonValue, keys: List[String]) -> JsonValue:
    """The member reached through `keys` in turn; null as soon as one is
    missing (Rust's `value["a"]["b"]`)."""
    var found = value.copy()
    for i in range(len(keys)):
        found = json_field(found, keys[i])
    return found^


def json_index(value: JsonValue, index: Int) -> JsonValue:
    """The element `index` of the array `value`; null when `value` is not an
    array or is shorter (Rust's `value[index]`)."""
    if value.is_array() and index >= 0 and index < value.array_len():
        try:
            return value.element_at(index)
        except:
            # The index is in range: this cannot happen.
            pass
    return JsonValue.null()


def json_items(value: JsonValue) -> List[JsonValue]:
    """The elements of the array `value`; none for anything else."""
    var out = List[JsonValue]()
    for i in range(value.array_len()):
        out.append(json_index(value, i))
    return out^


def json_str(value: JsonValue) -> Optional[String]:
    """The text of a JSON string; none for anything else (Rust's
    `as_str`)."""
    if value.is_string():
        return Optional[String](value.text.copy())
    return Optional[String]()


def is_true(value: JsonValue) -> Bool:
    """Whether `value` is the boolean `true` (Rust's `value == true`)."""
    return value.is_bool() and value.bool_val


def is_zero(value: JsonValue) -> Bool:
    """Whether `value` is the integer `0` (Rust's `value == 0`)."""
    return value.is_integral_number() and value.text == "0"


struct StepError(Copyable, Movable, Writable):
    """Why the swap or the pruning did not happen or did not finish: the
    text is the whole message."""

    comptime FAILED: Int = 0
    """A change was begun and did not finish; the text says what stands."""
    comptime ENGINE: Int = 1
    """Docker could not answer."""
    comptime RELEASE: Int = 2
    """A directory could not be read or removed."""

    var kind: Int
    """`FAILED`, `ENGINE` or `RELEASE`."""
    var text: String
    """The message."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def engine(e: PortError) -> StepError:
        """The error of a docker call."""
        return StepError(StepError.ENGINE, String(e))

    @staticmethod
    def release(e: IoError) -> StepError:
        """The error of a file operation."""
        return StepError(StepError.RELEASE, String(e))

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


@fieldwise_init
struct Swap(Copyable, Movable):
    """What the swap reads of the flags."""

    var name: String
    """The coordinator's container (`--container`)."""
    var download_dir: String
    """Where the marker of a failed version goes (`--download-dir`)."""
    var ready_checks: UInt32
    """The most readiness checks (`--ready-checks`)."""
    var check_every_secs: UInt64
    """The seconds between two checks (`--check-every-secs`)."""
    var stop_timeout_secs: UInt64
    """The seconds a container gets to stop (`--stop-timeout-secs`)."""


def replace[
    E: Engine, P: Probe, Z: Pause
](
    mut engine: E,
    mut probe: P,
    mut pause: Z,
    swap: Swap,
    old_id: String,
    body: JsonValue,
    target: Version,
    was: String,
) raises StepError:
    """Creates the new container, swaps it for the old and waits for it; on a
    failure puts the old back."""
    var name = swap.name.copy()
    var next = name + "-next"
    var new_id = String()
    try:
        new_id = engine.create(next, body)
    except e:
        raise StepError.engine(e)
    var stop_failure = Optional[PortError]()
    try:
        engine.stop(old_id, swap.stop_timeout_secs)
    except e:
        stop_failure = Optional[PortError](e.copy())
    if stop_failure:
        var undone = String()
        try:
            engine.remove(new_id)
            undone = next + " was deleted and " + name + " was left as it was"
        except e:
            undone = next + " could not be deleted either (" + String(e) + "): delete it by hand"
        raise StepError(
            StepError.FAILED,
            name + " could not be stopped: " + String(stop_failure.value()) + "; " + undone,
        )
    var start_failure = Optional[PortError]()
    try:
        engine.start(new_id)
    except e:
        start_failure = Optional[PortError](e.copy())
    var why = String()
    if start_failure:
        why = "v" + String(target) + ": starting " + next + " failed: " + String(start_failure.value())
    elif ready(engine, probe, pause, swap, new_id, target):
        finish(engine, old_id, new_id, name, target, was)
        return
    else:
        why = "v" + String(target) + " did not become ready within " + String(swap.ready_checks) + " checks"
    raise roll_back(engine, swap, old_id, new_id, target, why)


def ready[
    E: Engine, P: Probe, Z: Pause
](mut engine: E, mut probe: P, mut pause: Z, swap: Swap, id: String, target: Version) -> Bool:
    """Polls the new container, at most `ready_checks` times with a pause
    between."""
    var running: List[String] = ["State", "Running"]
    var restarting: List[String] = ["State", "Restarting"]
    for check in range(Int(swap.ready_checks)):
        if check > 0:
            pause.pause(swap.check_every_secs)
        # A docker call that fails is one check that is not ready, never an
        # end of the run: the old container is stopped by now, and only the
        # roll back starts it again.
        var state = JsonValue.null()
        try:
            var found = engine.container(id)
            if found:
                state = found.value().copy()
        except:
            pass
        var up = (
            is_true(json_path(state, running))
            and not is_true(json_path(state, restarting))
            and is_zero(json_field(state, "RestartCount"))
        )
        if up and probe.version(Optional[Version](target)).kind == Probed.RUNNING:
            return True
    return False


def finish[
    E: Engine
](mut engine: E, old_id: String, new_id: String, name: String, target: Version, was: String) raises StepError:
    """The new container is ready: the old one goes (its volumes stay) and the
    new one takes its name."""
    var next = name + "-next"
    try:
        engine.remove(old_id)
    except e:
        raise StepError(
            StepError.FAILED,
            next
            + " runs v"
            + String(target)
            + " and is ready, but the old container "
            + old_id
            + " could not be deleted: "
            + String(e)
            + "; delete it (docker rm "
            + old_id
            + ") and rename "
            + next
            + " to "
            + name,
        )
    try:
        engine.rename(new_id, name)
    except e:
        raise StepError(
            StepError.FAILED,
            next
            + " runs v"
            + String(target)
            + " (was "
            + was
            + ") and the old container is deleted, but "
            + next
            + " could not be renamed to "
            + name
            + ": "
            + String(e)
            + "; rename it (docker rename "
            + next
            + " "
            + name
            + ")",
        )


def roll_back[
    E: Engine
](mut engine: E, swap: Swap, old_id: String, new_id: String, target: Version, why: String) -> StepError:
    """The new container did not come up: its last log lines are kept for the
    error, it is stopped and deleted, the old container is started again and
    checked, and the version is marked failed."""
    var name = swap.name.copy()
    var next = name + "-next"
    var logs = String()
    try:
        logs = engine.logs(new_id, LOG_LINES)
    except e:
        logs = "(the log could not be read: " + String(e) + ")"
    # A container that is already stopped or gone is what is wanted; a delete
    # that fails is said.
    try:
        engine.stop(new_id, swap.stop_timeout_secs)
    except:
        pass
    var deleted = Optional[PortError]()
    try:
        engine.remove(new_id)
    except e:
        deleted = Optional[PortError](e.copy())
    var restarted = Optional[PortError]()
    try:
        engine.start(old_id)
        var up = engine.container(old_id)
        var state: List[String] = ["State", "Running"]
        if not (Bool(up) and is_true(json_path(up.value(), state))):
            restarted = Optional[PortError](PortError("docker start " + old_id, "it started and is not running"))
    except e:
        restarted = Optional[PortError](e.copy())
    var outcome = String("the old container runs again")
    if restarted:
        outcome = (
            "the old container "
            + old_id
            + " could not be started again ("
            + String(restarted.value())
            + "): "
            + name
            + " IS DOWN; start it (docker start "
            + old_id
            + "), or deploy the coordinator by hand"
        )
    var headline = why + ": " + outcome
    var marker = join(swap.download_dir, "failed-v" + String(target))
    var marked = Optional[IoError]()
    try:
        write_file(marker, headline + "\n", "write " + marker)
    except e:
        marked = Optional[IoError](e.copy())
    var text = headline + "\nthe last log lines of " + next + ":\n" + String(logs.rstrip())
    if deleted:
        text += (
            "\n"
            + next
            + " could not be deleted: "
            + String(deleted.value())
            + "; delete it (docker rm -f "
            + next
            + ") before the next run"
        )
    if marked:
        # Rust prints the `io::Error` (`Is a directory (os error 21)`); the
        # reason here is the text of Mojo's standard library.
        text += "\n" + marker + " could not be written: " + marked.value().why
    return StepError(StepError.FAILED, text)


def prune(dir: String, installed: Version) raises StepError -> List[Version]:
    """Removes the `v<version>` directories of `dir` but the newest two and
    that of `installed` (the version just installed, which an older
    `--target-version` may have been); the versions it removed, oldest
    first."""
    var names = List[String]()
    try:
        names = list_names(dir, "read " + dir)
    except e:
        raise StepError.release(e)
    var versions = List[Version]()
    var paths = List[String]()
    for i in range(len(names)):
        var path = join(dir, names[i])
        var version = Version.of_tag(names[i])
        if is_dir(path) and Bool(version):
            versions.append(version.value())
            paths.append(path^)
    # Insertion sort by version, the paths moving with them.
    for i in range(1, len(versions)):
        var j = i
        while j > 0 and versions[j] < versions[j - 1]:
            var v = versions[j]
            versions[j] = versions[j - 1]
            versions[j - 1] = v
            var p = paths[j].copy()
            paths[j] = paths[j - 1].copy()
            paths[j - 1] = p^
            j -= 1
    var old = len(versions) - 2
    if old < 0:
        old = 0
    var removed = List[Version]()
    for i in range(old):
        if versions[i] == installed:
            continue
        try:
            remove_tree(paths[i], "remove " + paths[i])
        except e:
            raise StepError.release(e)
        removed.append(versions[i])
    return removed^
