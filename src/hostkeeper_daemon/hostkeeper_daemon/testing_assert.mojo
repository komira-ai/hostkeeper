# =============================================================================
# testing_assert.mojo -- what the tests of the daemon read it with: the reply of a successful order, a halt, a service name, the
# alerts of a daemon, and a picture of a directory.
# =============================================================================
#
# The port of `alerting`, `lines`, `name`, `finished`, `ok` and `snapshot` of crates/hostkeeper-daemon/tests/support/mod.rs. It is
# library code because a Mojo test cannot share a helper file with another test; no production module imports it.
#
# Deviations from the Rust:
#   * step H22's replies of a `maintain` order: `succeeded_resent()`, `deferred(reason)` and `halted_resent(reason)` are the
#     answers of a turn that ended, answered again from its run record (`resent`), or deferred.
#   * `ok()` is `succeeded()`, and it is a `Reply` (a finished order that was not resent), the form every test compares an order's
#     answer with; `finished(verdict, reason)` and `halted(reason)` are `Reply`s as well. `halt_state(reason)` is the `State` of a
#     step record that finished with a halt (`State.Finished(Verdict::Halt, reason)`), which the tests compare a record's state with.
#   * `alerting` takes the daemon by value and gives it back with the `Notes` its sink writes to: Rust unwraps the `Arc` of the daemon
#     (`Arc::into_inner`), a Mojo `Daemon` is a handle, and `with_alerts` on a handle changes the sink for every copy of it (so a test
#     that kept a copy has the same sink either way). The pair is a `Tuple`, read as `pair[0]` and `pair[1]`.
#   * `name` does not raise: a text that is no service name stops the test with a message (Rust's `expect("a service name")`), so
#     that a helper that does not itself raise can use it.
#   * `snapshot` is a list of entries, not a list of pairs: each is `<relative path>\n<contents>` for a file, and
#     `<relative path>\n-> <target>` for a link, in the order of a walk that visits the names of a directory in byte order and a
#     directory before what is below it. A directory is not an entry (Rust's snapshot lists directories too: an empty directory is
#     what a test cannot tell from none here, and the tests compare what they hold). The relative path has no leading slash.
#     `snapshot_paths` is the same walk with every path, directories and links included, and no contents.
#   * A directory that cannot be read stops the test with the error's text (Rust's `expect("list")`).
# =============================================================================

from libc.path_calls import FileKind, FileStat
from std.os import abort

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Verdict
from hostkeeper_steps._sys import join, list_names, lstat, read_file, readlink
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.record import State

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.reply import Reply


def succeeded() -> Reply:
    """The reply of an order that ran to `Succeeded`, with no promotion pending, now (Rust's `ok()`)."""
    return Reply.finished(Verdict.succeeded(False), Optional[String]())


def succeeded_resent() -> Reply:
    """The reply of an order whose turn ended well and is answered again from its record (`succeeded()` with `resent` set)."""
    return Reply.finished(Verdict.succeeded(False), Optional[String](), True)


def deferred(reason: String) -> Reply:
    """The reply of an order that ran to `Deferred` (no retry time) with `reason`, now."""
    return Reply.finished(Verdict.deferred(Optional[UInt64]()), Optional[String](reason.copy()))


def halted_resent(reason: String) -> Reply:
    """The reply of an order that ran to `Halt` with `reason` and is answered again from its record."""
    return Reply.finished(Verdict.halt(), Optional[String](reason.copy()), True)


def finished(var verdict: Verdict, reason: Optional[String]) -> Reply:
    """The reply of an order that ran to `verdict` with `reason`, now."""
    return Reply.finished(verdict^, reason.copy())


def halted(reason: String) -> Reply:
    """The reply of an order that ran to `Halt` with `reason`, now."""
    return Reply.finished(Verdict.halt(), Optional[String](reason.copy()))


def halt_state(reason: String) -> State:
    """The state of a step record that finished with a halt for `reason`."""
    return State.finished(Verdict.halt(), Optional[String](reason.copy()))


def name(text: String) -> ServiceName:
    """The service named `text`; a text that is no service name stops the test."""
    try:
        return ServiceName.parse(text)
    except e:
        abort("not a service name: " + String(e))


def alerting[P: DaemonPorts](var daemon: Daemon[P]) -> Tuple[Daemon[P], Notes]:
    """`daemon` with its alerts sent to a new log, and the log: what the daemon alerted is `lines(log)`."""
    var log = Notes()
    var armed = daemon^.with_alerts(AlertSink.into(log))
    return Tuple[Daemon[P], Notes](armed^, log^)


def lines(log: Notes) -> List[String]:
    """The lines of `log`, in the order they were written."""
    return log.lines()


def _text(bytes: List[UInt8]) -> String:
    """The text of `bytes`, which a test's files hold as UTF-8."""
    return String(unsafe_from_utf8=Span(bytes))


def _walk(root: String, dir: String, contents: Bool, mut out: List[String]):
    """Appends an entry for each path below `dir` (under `root`): the names of a directory in byte order, a directory before what is
    below it."""
    var names: List[String]
    try:
        var here = lstat(dir)
        if not here:
            return
        names = list_names(dir)
    except e:
        abort("list " + dir + ": " + String(e))
    for k in range(len(names)):
        var path = join(dir, names[k])
        var relative = String(path[byte = root.byte_length() + 1 :])
        var found: Optional[FileStat]
        try:
            found = lstat(path)
        except e:
            abort("metadata " + path + ": " + String(e))
        if not found:
            continue
        var kind = found.value().kind
        if kind == FileKind.DIRECTORY:
            if not contents:
                out.append(relative)
            _walk(root, path, contents, out)
        elif kind == FileKind.SYMLINK:
            var target: String
            try:
                target = readlink(path)
            except e:
                abort("readlink " + path + ": " + String(e))
            if contents:
                out.append(relative + "\n-> " + target)
            else:
                out.append(relative)
        elif kind == FileKind.REGULAR:
            if contents:
                var body: List[UInt8]
                try:
                    body = read_file(path)
                except e:
                    abort("read " + path + ": " + String(e))
                out.append(relative + "\n" + _text(body))
            else:
                out.append(relative)
        elif not contents:
            out.append(relative)


def snapshot(dir: String) -> List[String]:
    """Every file and link below `dir`, as `<relative path>\\n<contents>` (a link: `<relative path>\\n-> <target>`), in a walk that
    visits names in byte order and a directory before what is below it; an empty directory gives an empty list."""
    var out = List[String]()
    _walk(dir, dir, True, out)
    return out^


def snapshot_paths(dir: String) -> List[String]:
    """Every path below `dir`, files, links and directories, relative to `dir`, with no contents, in the order of `snapshot`'s walk."""
    var out = List[String]()
    _walk(dir, dir, False, out)
    return out^
