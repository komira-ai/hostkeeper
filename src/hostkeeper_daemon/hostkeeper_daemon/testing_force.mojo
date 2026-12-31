# =============================================================================
# testing_force.mojo -- what the tests of `force`, `activate`, `pin` and the prune share: replies, the links and calls a force
# leaves, and a picture of the host after it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support/force.rs, as far as the Mojo tests use it. It is library code because a
# Mojo test cannot share a helper file with another test; no production module imports it.
#
# Deviations from the Rust:
#   * The helpers take any `NativeHost[H]` (the Rust `Rig`), whatever hook its launcher runs.
#   * `failed` and `token_of` are the Rust ones; the success reply is `succeeded()` of testing_assert.
#   * `HostState` holds the links as `<path relative to the scratch root> -> <target>` lines, in the order of one walk of the
#     directories (the Rust sorts pairs; two states of one host come out of the same walk), and the text of the placed record
#     where the Rust holds it as a JSON value (one writer made both texts, so equal values are equal texts).
#   * `Rig`'s `web`, `forced`, `set`, `daemon_on` and `writes_of_step_12` are not ported here: the tests use the host's own
#     `pin`, `forced`, `daemon_on_fs` and a set built by hand.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_hook import Class, Phase, Verdict, VerdictKind
from hostkeeper_placed.fakes import Event, FsWrite, UnitCall
from hostkeeper_placed.placer import is_temporary
from hostkeeper_steps._sys import join, list_names, lstat, read_text, readlink, write_private
from hostkeeper_steps.record import RECORD_FILE

from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_host import NativeHost
from hostkeeper_daemon.testing_launcher import LauncherHook

comptime WEB = "web"
"""The service the force tests switch."""
comptime UNIT = "web.service"
"""Its unit, which every version of the simple layout runs."""


def failed(phase: Phase, class_: Class, reason: String) -> Reply:
    """The reply of an order that ran to `Failed` in `phase`, blamed on `class_`, with `reason`, now."""
    return Reply.finished(Verdict.failed(phase, class_), Optional[String](reason.copy()))


def token_of(reply: Reply) -> Optional[String]:
    """The token of a refusal, or the reason of a failure."""
    var refusal = reply.refusal()
    if refusal:
        return Optional[String](refusal.value().token())
    if reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.FAILED:
        return reply.reason.copy()
    return Optional[String]()


def link_of[H: LauncherHook](host: NativeHost[H], service: String, link: String) -> Optional[String]:
    """The version the link `link` (`current`, `previous`) of `service` names; none when there is no such link."""
    try:
        return Optional[String](readlink(join(join(host.packages_dir, service), link)))
    except:
        return Optional[String]()


def _is_current(path: String) -> Bool:
    """Whether the last component of `path` is `current`."""
    return path == "current" or path.endswith("/current")


def _base(path: String) -> String:
    """The last component of `path`."""
    var parts = path.split("/")
    return String(parts[len(parts) - 1])


def calls[H: LauncherHook](host: NativeHost[H]) -> List[String]:
    """The calls and writes of a force in the host's log, coarsely: `stop`, `start` and `reload` of the service manager, `unlink`
    and `link` of a link, and `switch` for the rename of `current`. Writes of the placed record, syncs, temporary links and unit
    queries are left out."""
    var out = List[String]()
    var events = host.placed_log.log().events()
    for i in range(len(events)):
        ref event = events[i]
        if event.kind == Event.UNIT:
            if event.call.kind == UnitCall.STOP:
                out.append("stop " + event.call.unit)
            elif event.call.kind == UnitCall.START:
                out.append("start " + event.call.unit)
            elif event.call.kind == UnitCall.DAEMON_RELOAD:
                out.append("reload")
        elif event.kind == Event.FS:
            if event.write.kind == FsWrite.REMOVE:
                out.append("unlink " + event.write.first)
            elif event.write.kind == FsWrite.RENAME and _is_current(event.write.second):
                out.append("switch")
            elif event.write.kind == FsWrite.SYMLINK and not is_temporary(_base(event.write.second)):
                out.append("link " + event.write.second)
    return out^


def asked_active[H: LauncherHook](host: NativeHost[H], unit: String) -> Int:
    """How often the service manager was asked whether `unit` is active."""
    var count = 0
    var events = host.placed_log.log().events()
    for i in range(len(events)):
        ref event = events[i]
        if event.kind == Event.UNIT and event.call.kind == UnitCall.IS_ACTIVE and event.call.unit == unit:
            count += 1
    return count


def started[H: LauncherHook](host: NativeHost[H]) -> List[String]:
    """The units the service manager was asked to start, in order."""
    var out = List[String]()
    var events = host.placed_log.log().events()
    for i in range(len(events)):
        ref event = events[i]
        if event.kind == Event.UNIT and event.call.kind == UnitCall.START:
            out.append(event.call.unit.copy())
    return out^


def placed_count[H: LauncherHook](host: NativeHost[H]) -> Int:
    """How many calls and writes the host's log holds: nothing is asked, placed or written while it is zero."""
    return len(host.placed_log.log().events())


def _links_below(root: String, dir: String, mut out: List[String]) raises:
    """Appends `<path relative to root> -> <target>` for each link below `dir`, descending into directories; a directory that is not
    there adds nothing."""
    if not lstat(dir):
        return
    var names = list_names(dir)
    for i in range(len(names)):
        var path = join(dir, names[i])
        var found = lstat(path)
        if found and found.value().kind == FileKind.DIRECTORY:
            _links_below(root, path, out)
        elif found and found.value().kind == FileKind.SYMLINK:
            out.append(String(path[byte = root.byte_length() + 1 :]) + " -> " + readlink(path))


def _shown(value: Optional[String]) -> String:
    """`value` as text: the string, or `none`."""
    if value:
        return "Some(" + value.value() + ")"
    return "None"


struct HostState(Copyable, Equatable, Movable, Writable):
    """What a force leaves on the host: `current` and `previous`, every link under the scratch root's `units` and `etc` with its
    target, the placed record, and the active units."""

    var current: Optional[String]
    var previous: Optional[String]
    var links: List[String]
    var placed: String
    var active: List[String]

    def __init__(
        out self,
        var current: Optional[String],
        var previous: Optional[String],
        var links: List[String],
        var placed: String,
        var active: List[String],
    ):
        self.current = current^
        self.previous = previous^
        self.links = links^
        self.placed = placed^
        self.active = active^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.current == other.current
            and self.previous == other.previous
            and self.links == other.links
            and self.placed == other.placed
            and self.active == other.active
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("HostState { current: ", _shown(self.current), ", previous: ", _shown(self.previous))
        writer.write(", links: ", len(self.links), ", placed: ", self.placed, ", active: ", len(self.active), " }")
        for i in range(len(self.links)):
            writer.write("\n  link ", self.links[i])
        for i in range(len(self.active)):
            writer.write("\n  active ", self.active[i])


def host_state[H: LauncherHook](host: NativeHost[H]) raises -> HostState:
    """The state `HostState` describes, read from the host now."""
    var root = host.rig.dir.path
    var links = List[String]()
    _links_below(root, join(root, "units"), links)
    _links_below(root, join(root, "etc"), links)
    var placed = read_text(host.placed_record_path())
    return HostState(
        link_of(host, WEB, "current"),
        link_of(host, WEB, "previous"),
        links^,
        placed^,
        host.units.active(),
    )


def corrupt_force_target[H: LauncherHook](host: NativeHost[H], service: String, target: String) raises:
    """Sets the target version of the force journal in the step record of `service` to `target`, and nothing else."""
    var path = join(join(host.state, service), RECORD_FILE)
    var text = read_text(path)
    var force_at = text.find('"force"').or_else(-1)
    if force_at < 0:
        raise Error("the record of " + service + " has no force journal")
    var key = '"target_version"'
    var key_at = text.find(key, force_at).or_else(-1)
    if key_at < 0:
        raise Error("the force journal of " + service + " has no target_version")
    var open_at = text.find('"', text.find(":", key_at + key.byte_length()).or_else(-1) + 1).or_else(-1)
    var close_at = text.find('"', open_at + 1).or_else(-1)
    if open_at < 0 or close_at < 0:
        raise Error("the target_version of the force journal of " + service + " is no string")
    var edited = String(text[byte=:open_at + 1]) + target + String(text[byte=close_at:])
    write_private(path, edited.as_bytes())
